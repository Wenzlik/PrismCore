import Foundation
import Libavformat
import Libavcodec
import Libavutil

/// libass renderers for every ASS/SSA stream of one opened source, sharing
/// one `ASS_Library` loaded with the container's font attachments. Built
/// once, when the demux context is first read (`SubtitleRenditionSet
/// .prepare`, the software pipeline's `load`), and only for a host that
/// asked for `ASSRenderingMode.libass` — fonts can be tens of MB.
///
/// Fonts come from the context's attachment streams, which exist only on a
/// first open that did not skip them (`SourceProbe.open(skipAttachments:)`
/// defaults to reading them; a re-open always skips). Without them libass
/// substitutes system faces through CoreText, which is a degraded look, not
/// a failure.
// Safety: `renderers` is immutable after init; each renderer locks itself.
final class ASSTrackSet: @unchecked Sendable {
    private let renderers: [Int32: (renderer: ASSSubtitleRenderer, timeBase: AVRational)]
    /// Attachments actually loaded — within `LibassLibrary`'s per-file cap
    /// and per-source budget.
    let fontCount: Int
    /// See `zeroDurationIsExplicit(in:)`.
    private let zeroDurationIsExplicit: Bool

    init?(input: UnsafeMutablePointer<AVFormatContext>) {
        var assStreams: [Int32] = []
        var storage: (width: Int, height: Int)?
        for index in 0..<Int(input.pointee.nb_streams) {
            guard let par = input.pointee.streams[index]?.pointee.codecpar.pointee else { continue }
            if par.codec_type == AVMEDIA_TYPE_SUBTITLE, SubtitleRenditionSet.kind(for: par.codec_id) == .ass {
                assStreams.append(Int32(index))
            } else if storage == nil, par.codec_type == AVMEDIA_TYPE_VIDEO,
                      input.pointee.streams[index]!.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC == 0,
                      par.width > 0, par.height > 0 {
                storage = (Int(par.width), Int(par.height))
            }
        }
        guard !assStreams.isEmpty, let library = try? LibassLibrary() else { return nil }

        var fonts = 0
        for index in 0..<Int(input.pointee.nb_streams) {
            guard let stream = input.pointee.streams[index], Self.isFontAttachment(stream),
                  let extradata = stream.pointee.codecpar.pointee.extradata,
                  stream.pointee.codecpar.pointee.extradata_size > 0 else { continue }
            // No copy on our side: libass copies, and the context outlives this call.
            let bytes = Data(bytesNoCopy: extradata, count: Int(stream.pointee.codecpar.pointee.extradata_size),
                             deallocator: .none)
            if library.addFont(name: avMetadataValue(stream.pointee.metadata, "filename") ?? "attachment\(index)",
                               bytes: bytes) {
                fonts += 1
            }
        }
        fontCount = fonts

        var built: [Int32: (renderer: ASSSubtitleRenderer, timeBase: AVRational)] = [:]
        for index in assStreams {
            let stream = input.pointee.streams[Int(index)]!
            let par = stream.pointee.codecpar.pointee
            let header = par.extradata.map { Data(bytes: $0, count: Int(par.extradata_size)) }
            guard let renderer = try? ASSSubtitleRenderer(header: header, library: library, storageSize: storage)
            else { continue }
            built[index] = (renderer, stream.pointee.time_base)
        }
        guard !built.isEmpty else { return nil }
        renderers = built
        zeroDurationIsExplicit = Self.zeroDurationIsExplicit(in: input)
    }

    // MARK: Event length

    /// Whether a subtitle packet duration of 0 from this demuxer is a
    /// zero-length event rather than FFmpeg's usual "unknown". True for
    /// Matroska only: there a subtitle's end lives nowhere but in its
    /// block's BlockDuration, and the demuxer reports an explicit
    /// BlockDuration 0 and a missing one alike as 0. A missing one is what
    /// FFmpeg's own muxer writes for a packet of duration 0 (it writes the
    /// element for every subtitle packet longer than that), and an ASS event
    /// always has an End — so for ASS in Matroska, 0 means it ends where it
    /// starts. Every other demuxer keeps 0 as unknown.
    static func zeroDurationIsExplicit(in input: UnsafeMutablePointer<AVFormatContext>) -> Bool {
        guard let name = input.pointee.iformat?.pointee.name else { return false }
        return String(cString: name).split(separator: ",").contains { $0 == "matroska" }
    }

    /// How long one demuxed ASS/SSA event stands, in seconds, or `nil` when
    /// it must not be shown at all. ASS has no "until the next event": an
    /// event whose End is at or before its Start is a hidden helper line
    /// (karaoke templates, timing markers) that no renderer draws. Given the
    /// fallback length instead, it covered the dialogue after it for 3 s.
    ///
    /// In order: a payload that still carries its own Start and End (a full
    /// `Dialogue:` line) decides by itself; a positive packet duration is
    /// the event's; 0 where it is explicit (`zeroDurationIsExplicit(in:)`)
    /// hides the event; anything else — 0 from another demuxer, negative,
    /// `AV_NOPTS_VALUE` — is unknown and keeps the fallback, so a real line
    /// with no known length still shows.
    static func eventDuration(
        payload: Data, packetDuration: Int64, tick: Double, zeroDurationIsExplicit: Bool
    ) -> Double? {
        if let timing = dialogueTiming(payload) {
            guard timing.end > timing.start else { return nil }
            return packetDuration > 0 ? Double(packetDuration) * tick : timing.end - timing.start
        }
        if packetDuration > 0 { return Double(packetDuration) * tick }
        return packetDuration == 0 && zeroDurationIsExplicit ? nil : WebVTTRenditionWriter.fallbackCueSeconds
    }

    /// Start and End of a full `Dialogue: Layer,Start,End,…` line (`Marked=`
    /// in SSA's first field changes nothing); `nil` for the Matroska form
    /// (`ReadOrder,Layer,Style,…`), which carries no times.
    static func dialogueTiming(_ payload: Data) -> (start: Double, end: Double)? {
        // The times sit in the first few dozen bytes; a split character at
        // the cut only touches the text field, which is never read here.
        let head = String(decoding: payload.prefix(128), as: UTF8.self).drop { $0.isWhitespace }
        guard head.hasPrefix("Dialogue:") else { return nil }
        let fields = head.dropFirst("Dialogue:".count).split(separator: ",", maxSplits: 3, omittingEmptySubsequences: false)
        guard fields.count == 4,
              let start = TextSubtitleConverter.parseTimestamp(fields[1].trimmingCharacters(in: .whitespaces)),
              let end = TextSubtitleConverter.parseTimestamp(fields[2].trimmingCharacters(in: .whitespaces))
        else { return nil }
        return (start, end)
    }

    /// Matroska tags fonts by MIME type, and real files use every spelling
    /// there is; the file extension and FFmpeg's own codec guess back it up.
    static func isFontAttachment(_ stream: UnsafeMutablePointer<AVStream>) -> Bool {
        let par = stream.pointee.codecpar.pointee
        guard par.codec_type == AVMEDIA_TYPE_ATTACHMENT else { return false }
        if par.codec_id == AV_CODEC_ID_TTF || par.codec_id == AV_CODEC_ID_OTF { return true }
        let mime = avMetadataValue(stream.pointee.metadata, "mimetype")?.lowercased() ?? ""
        if mime.hasPrefix("font/") || mime.contains("truetype") || mime.contains("opentype")
            || mime.contains("font-sfnt") || mime.contains("x-font") { return true }
        let name = avMetadataValue(stream.pointee.metadata, "filename")?.lowercased() ?? ""
        return [".ttf", ".otf", ".ttc", ".otc"].contains { name.hasSuffix($0) }
    }

    var streamIndices: [Int] { renderers.keys.map(Int.init).sorted() }

    func renderer(streamIndex: Int) -> ASSSubtitleRenderer? {
        renderers[Int32(truncatingIfNeeded: streamIndex)]?.renderer
    }

    /// One packet of an ASS stream, on the source axis. Packets of any other
    /// stream are ignored, so a caller need not filter.
    func ingest(_ packet: UnsafeMutablePointer<AVPacket>) {
        guard let entry = renderers[packet.pointee.stream_index],
              packet.pointee.pts != swift_AV_NOPTS_VALUE(),
              let data = packet.pointee.data, packet.pointee.size > 0 else { return }
        let tick = av_q2d(entry.timeBase)
        let chunk = Data(bytesNoCopy: data, count: Int(packet.pointee.size), deallocator: .none)
        // A zero-length event is never fed: with the fallback length it
        // would stand over the next line (preroll re-reads come here too).
        guard let duration = Self.eventDuration(
            payload: chunk, packetDuration: packet.pointee.duration, tick: tick,
            zeroDurationIsExplicit: zeroDurationIsExplicit
        ) else { return }
        entry.renderer.appendEvent(chunk, start: Double(packet.pointee.pts) * tick, duration: duration)
    }

    // MARK: Preroll — events already running at a seek target

    /// How far back a seek looks for an indexed ASS event, FFmpeg's own
    /// figure (matroskadec's subtitle backtrack). FFmpeg goes back only to
    /// the *latest* subtitle Cue before the target, so an earlier event that
    /// overlaps it (a 10 s sign under a 1 s line) is still lost; this walks
    /// to the earliest one in the window.
    static let indexedPrerollSeconds = 30.0
    /// Without an index, a byte-sized look-back: one 8 MB bite of the host's
    /// range proxy (AGENTS.md *Measuring*), which a seek to the target
    /// usually fetches anyway.
    static let blindPrerollBytes = 8 << 20

    /// The blind window in seconds for a source of `bitRate` bit/s: capped
    /// at `indexedPrerollSeconds`, 10 s when the rate is unknown.
    static func blindPrerollSeconds(bitRate: Int64) -> Double {
        bitRate > 0 ? min(indexedPrerollSeconds, Double(blindPrerollBytes) * 8 / Double(bitRate)) : 10
    }

    /// Where a seek to `target` (seconds, source axis) must start reading so
    /// that every ASS event still on screen at `target` reaches libass: the
    /// earliest event start any libass stream has an index entry (Matroska
    /// CueTrackPositions — FFmpeg and mkvmerge write them for subtitle
    /// tracks) for within `indexedPrerollSeconds`, else the blind window.
    /// Index-driven, so a 4K remux whose bytes buy under a second still
    /// reaches a sign that started 25 s earlier — and pays that read only
    /// when an event is actually indexed there.
    func prerollStart(in input: UnsafeMutablePointer<AVFormatContext>, before target: Double) -> Double {
        let blind = target - Self.blindPrerollSeconds(bitRate: input.pointee.bit_rate)
        return min(blind, earliestIndexedEventStart(in: input, before: target) ?? blind)
    }

    /// The index-driven half of `prerollStart`: `nil` when no libass stream
    /// has an index entry within `indexedPrerollSeconds` before `target`.
    func earliestIndexedEventStart(in input: UnsafeMutablePointer<AVFormatContext>, before target: Double) -> Double? {
        var start: Double?
        for (index, entry) in renderers {
            guard Int(index) < Int(input.pointee.nb_streams), let stream = input.pointee.streams[Int(index)],
                  let earliest = Self.earliestIndexedStart(stream, timeBase: entry.timeBase,
                                                           before: target, within: Self.indexedPrerollSeconds)
            else { continue }
            start = min(start ?? earliest, earliest)
        }
        return start
    }

    /// The earliest index entry of `stream` in `[target - window, target]`,
    /// in seconds: a binary search for the last entry at or before
    /// `target`, then a walk back through the window.
    static func earliestIndexedStart(
        _ stream: UnsafeMutablePointer<AVStream>, timeBase: AVRational, before target: Double, within window: Double
    ) -> Double? {
        let tick = av_q2d(timeBase)
        guard tick > 0, target.isFinite, abs(target / tick) < 9e18 else { return nil }
        var index = av_index_search_timestamp(stream, Int64(target / tick), AVSEEK_FLAG_BACKWARD)
        var earliest: Double?
        while index >= 0, let entry = avformat_index_get_entry(stream, index) {
            let seconds = Double(entry.pointee.timestamp) * tick
            guard target - seconds <= window else { break }
            earliest = seconds
            index -= 1
        }
        return earliest
    }

    func setTimelineOrigin(_ seconds: Double) {
        for entry in renderers.values { entry.renderer.setTimelineOrigin(seconds) }
    }
}

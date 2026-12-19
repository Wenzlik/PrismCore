import Foundation
import Libavformat
import Libavcodec
import Libavutil

/// Every WebVTT subtitle rendition of one remux session: the embedded text
/// subtitle streams the demuxer already sees (and until phase 6 dropped) plus
/// any external files the host registered, each segmented onto the video's own
/// segment boundaries by a `WebVTTRenditionWriter`.
///
/// Owned by `HLSRemuxer` (it has the demuxer and the cut points) but reachable
/// from `PrismCoreSession`, which registers externals before `start()` and
/// reads `renditions` afterwards to sign the master playlist. The two touch it
/// from different threads, hence the lock — kept to the rendition list and the
/// registration list, the only state that crosses.
///
/// Bitmap subtitles (PGS / DVB / DVD) become renditions too, through on-device
/// OCR (`BitmapSubtitleDecoder` + `SubtitleOCR`) — lossy by design, but the
/// only form that rides PiP, AirPlay and the system menu. They stay reported
/// by `SourceProbe` as host-only so a host that wants pixel-accurate rendering
/// can still draw them itself; on a platform without Vision they are host-only
/// in practice as well.
// Safety: the per-packet writers run on the producer thread; everything the host side reads or sets (tracks, cue handler, history, OCR requests) is guarded by `lock`.
final class SubtitleRenditionSet: @unchecked Sendable {

    /// Text subtitle codecs whose packets convert to WebVTT cues.
    /// `SourceProbe` classifies against the same set so the probe's verdict and
    /// the remuxer's behaviour can't drift.
    static let textCodecs: Set<AVCodecID> = [
        AV_CODEC_ID_SUBRIP, AV_CODEC_ID_TEXT, AV_CODEC_ID_ASS, AV_CODEC_ID_SSA,
        AV_CODEC_ID_WEBVTT, AV_CODEC_ID_MOV_TEXT,
    ]

    /// Bitmap subtitle codecs, surfaced by the probe for the host overlay.
    /// Teletext lives here too — it decodes through libzvbi, which this build
    /// has no reason to carry.
    static let bitmapCodecs: Set<AVCodecID> = [
        AV_CODEC_ID_HDMV_PGS_SUBTITLE, AV_CODEC_ID_DVB_SUBTITLE,
        AV_CODEC_ID_DVD_SUBTITLE, AV_CODEC_ID_XSUB, AV_CODEC_ID_DVB_TELETEXT,
    ]

    /// The bitmap codecs that additionally become OCR-fed renditions when the
    /// platform has Vision: the three with decoders in this build and real
    /// occurrence in libraries. XSUB is decodable but effectively extinct;
    /// teletext has no decoder here.
    static let ocrCodecs: Set<AVCodecID> = [
        AV_CODEC_ID_HDMV_PGS_SUBTITLE, AV_CODEC_ID_DVB_SUBTITLE,
        AV_CODEC_ID_DVD_SUBTITLE,
    ]

    /// An external subtitle file the host registered before `start()`.
    struct ExternalFile {
        let url: URL
        let language: String?
        let name: String?
        let isForced: Bool
    }

    /// One rendition being produced.
    private struct Track {
        enum Converter {
            /// Text packets → cue text, directly. The play resolution is
            /// the ASS script's (`nil` for the other kinds), for `\pos`.
            case text(TextSubtitleConverter.Kind, playResolution: TextSubtitleConverter.PlayResolution?)
            /// Bitmap packets → composition → OCR → cue text. Class-typed:
            /// the pending-cue lifecycle is mutable state.
            case bitmap(BitmapRenditionTrack)
            /// CEA-608 service riding inside the video elementary stream. Its
            /// cues arrive from `ingestVideoPacket`, not from `ingest` — there
            /// is no subtitle packet to hand over, which is exactly why closed
            /// captions were invisible to this engine until now.
            case closedCaption(channel: Int)
            /// External file, converted up front — `ingest` never sees it.
            case preloaded
        }

        /// Input stream index, or `nil` for an external file.
        let inputIndex: Int32?
        /// Source time base, for packet timestamps (`nil` for externals: their
        /// cues are already in seconds).
        let timeBase: AVRational?
        let converter: Converter
        let writer: WebVTTRenditionWriter
        /// An ASS track's script header (styles, play resolution), parsed
        /// once here rather than per packet, for the styled runs.
        var assHeader: ASSScriptHeader? = nil
        /// A tx3g track's sample description (default style, fonts), same reason.
        var movText: TextSubtitleConverter.MovTextDescription? = nil
        /// `ASSTrackSet.zeroDurationIsExplicit(in:)` of the source; read
        /// for ASS/SSA tracks only.
        var zeroDurationIsExplicit = false
    }

    /// The pending-cue lifecycle of one OCR-fed bitmap rendition.
    ///
    /// Bitmap subtitles are *event* streams: a composition appears at its own
    /// time and stays up until the stream says otherwise — an explicit end
    /// (DVD), the next composition, or a clear event (PGS's way). A cue can
    /// therefore only be written once its end is known, so exactly one sits
    /// open here between events. Segment flushes split it at the boundary
    /// (the tail re-opens into the next segment) so a long-standing
    /// composition can't outrun the playlist, and `maximumCueSeconds` caps a
    /// stream whose clear never comes.
    final class BitmapRenditionTrack {
        static let maximumCueSeconds = 10.0

        /// `nil` only in tests, which feed `process(_:)` directly.
        private let decoder: BitmapSubtitleDecoder?
        private let language: String?
        /// Injectable so the pending-cue lifecycle is testable without Vision
        /// in the loop; production is always `SubtitleOCR.recognize`.
        private let recognize: (CGImage, String?) -> String?
        private var pending: SubtitleCue?

        /// Lazy arming (below) crosses threads: `arm`/`isStale` run on the
        /// loopback server's serve, everything else on the remux read loop.
        private let stateLock = NSLock()
        private var armed = false
        /// Segment indices flushed while unarmed — written as header-only VTT
        /// with the decode and OCR skipped. A fetch of one of these must
        /// re-produce it, not serve it: empty is a *stale* answer, and
        /// AVPlayer caches segments forever.
        private var staleSegments: Set<Int> = []

        init(
            decoder: BitmapSubtitleDecoder?,
            language: String?,
            recognize: @escaping (CGImage, String?) -> String? = SubtitleOCR.recognize
        ) {
            self.decoder = decoder
            self.language = language
            self.recognize = recognize
        }

        /// Whether anyone has ever fetched a segment of this rendition.
        /// Unarmed, `ingest` is a no-op — OCR costs tens of milliseconds per
        /// event, and a Blu-ray-class remux can carry dozens of PGS tracks of
        /// which the player selects at most one. Arming is one-way: a track
        /// someone watched once keeps producing, because AVPlayer re-fetches
        /// nothing and a de-armed gap could never be served correctly.
        var isArmed: Bool { stateLock.withLock { armed } }
        func arm() { stateLock.withLock { armed = true } }

        func recordStale(_ index: Int) {
            stateLock.withLock { _ = staleSegments.insert(index) }
        }
        func clearStale(_ index: Int) {
            stateLock.withLock { _ = staleSegments.remove(index) }
        }
        func isStale(_ index: Int) -> Bool {
            stateLock.withLock { staleSegments.contains(index) }
        }

        /// Decode one packet; returns every cue whose end became known.
        /// Skips ALL work — decode included — until the track is armed.
        func ingest(_ packet: UnsafeMutablePointer<AVPacket>) -> [SubtitleCue] {
            guard isArmed, let decoder else { return [] }
            return process(decoder.decode(packet))
        }

        /// The pending-cue lifecycle itself, decoder-independent.
        func process(_ events: [BitmapSubtitleDecoder.Event]) -> [SubtitleCue] {
            var closed: [SubtitleCue] = []
            for event in events {
                if let open = pending {
                    // Whatever this event is, it ends what was showing.
                    closed.append(open.ending(at: min(event.startSeconds, open.start + Self.maximumCueSeconds)))
                    pending = nil
                }
                guard let image = event.image else { continue }
                // Recognition happens here, on the remux read loop — tens of
                // milliseconds per event, and events are sparse (a couple per
                // segment). A track whose composition defeats the recognizer
                // simply produces no cue.
                guard let text = recognize(image, language) else { continue }
                if let end = event.endSeconds {
                    closed.append(SubtitleCue(start: event.startSeconds, end: end, text: text))
                } else {
                    pending = SubtitleCue(
                        start: event.startSeconds,
                        end: event.startSeconds + Self.maximumCueSeconds,
                        text: text
                    )
                }
            }
            return closed
        }

        /// A segment boundary: the open cue is split — its first part becomes
        /// writable, its tail re-opens at the boundary so the next segment
        /// repeats it (standard segmented-VTT behaviour for spanning cues).
        func splitPending(at boundary: Double) -> SubtitleCue? {
            guard let open = pending, open.start < boundary else { return nil }
            let cappedEnd = min(boundary, open.start + Self.maximumCueSeconds)
            let head = open.ending(at: cappedEnd)
            pending = cappedEnd < boundary ? nil : SubtitleCue(start: boundary, end: open.end, text: open.text)
            return head
        }

        /// A seek. Pre-seek state must not leak: the open cue dies unwritten
        /// and the decoder forgets its epoch (until the next epoch start the
        /// stream may honestly produce nothing).
        func reanchor() {
            pending = nil
            decoder?.flush()
        }
    }

    private let outputDirectory: URL
    private let lock = NSLock()
    private var externalFiles: [ExternalFile] = []
    private var tracks: [Track] = []
    /// OCR-able bitmap streams that are NOT renditions: the source has a text
    /// track, so #86 keeps them out of the master — but a host drawing its own
    /// captions may still ask for one (`requestHostOCR`). No writer and no
    /// ordinal, so the declared renditions' `subs<N>` numbering is untouched;
    /// their cues reach the host tap only. Built unarmed for every such stream
    /// at setup, so a request made mid-film finds its track already there.
    /// Written once in `prepare`, before the read loop that reads it.
    private var hostOnlyBitmaps: [Int32: BitmapRenditionTrack] = [:]
    /// Streams the host asked to have OCR'd, kept from before `prepare` so a
    /// request made ahead of `start()` arms its track the moment it exists.
    private var hostOCRRequests: Set<Int32> = []
    private var prepared = false
    private var storedRenditions: [MasterPlaylistBuilder.SubtitleRendition] = []
    /// Set once the presentation origin is known; guards a flush that would
    /// otherwise print cues against origin 0.
    private var originSet = false
    /// Built only when the scout found captions in the video stream. `nil` —
    /// the overwhelmingly common case — is what keeps the copy loop's caption
    /// tap free for every source that has none.
    private var captionReader: ClosedCaptionReader?

    /// `.libass` once the host asked (before `prepare`); then `assTracks` is
    /// built from the source's ASS streams and fonts. Under `lock`.
    private var assRendering: ASSRenderingMode = .text
    private var assTracks: ASSTrackSet?

    /// Whether this session has any closed-caption rendition, so the copy loop
    /// can skip the tap on one boolean rather than an optional chain per packet.
    var hasClosedCaptions: Bool { captionReader != nil }

    // MARK: Host cue tap

    /// The host's `TimedTextCue` sink, when one registered. Fired for every
    /// cue an **embedded** stream produces — external files are skipped, the
    /// host handed those in and already owns their text.
    private var cueHandler: (@Sendable (TimedTextCue) -> Void)?
    /// How much of `emittedCues` survives (see `SubtitleCueHistory`). Fixed
    /// at construction: a session is single-use, and a policy changed under
    /// a history already pruned to the old one could promise a replay that
    /// no longer exists.
    private let historyPolicy: SubtitleCueHistory
    /// One retained cue and the dedup key it was admitted under. Kept as a
    /// pair because they must leave together: a key evicted without its cue
    /// lets a re-demux deliver a duplicate, and a cue evicted without its
    /// key leaves the key set growing for ever — the very memory the bound
    /// exists to cap.
    private struct HistoryEntry {
        let key: String
        let cue: TimedTextCue
        let bytes: Int
    }
    /// Everything delivered so far (under `.bounded`, the newest of it), so a
    /// handler registered after cues were already produced starts complete
    /// instead of mid-film. Slots before `emittedStart` are evicted and
    /// awaiting compaction — a FIFO without a dequeue type, so eviction does
    /// not shift the whole array once per cue. An evicted slot is `nil`, not
    /// the old entry: until compaction the dead prefix would otherwise still
    /// own every evicted text and key, past the bound the stats report.
    private var emittedCues: [HistoryEntry?] = []
    private var emittedStart = 0
    private var emittedBytes = 0
    /// Dedup for the demux revisiting a region (a demand-driven seek re-reads
    /// packets it already converted): the same source cue must not reach the
    /// host twice, or a replay would double every line. Exactly the keys of
    /// the retained entries.
    private var emittedKeys: Set<String> = []
    private var evictedCues = 0
    /// Cues converted before the presentation origin was known — they can't
    /// be rebased onto the played timeline yet, so they wait for
    /// `setTimelineOrigin`. In practice subtitle packets follow the first
    /// video keyframe, but "in practice" is not an ordering guarantee, so
    /// under `.bounded` this queue is capped by the same limits.
    private var preOriginCues: [(streamIndex: Int32, cue: SubtitleCue, bytes: Int)] = []
    private var preOriginBytes = 0
    private var droppedBeforeOrigin = 0
    private var timelineOriginSeconds: Double = 0
    /// Kept apart from the origin, and the cues it shifts are stored
    /// unshifted: the origin is a fact about the output (3.2.5 had to pin it
    /// to the plan across an early re-anchor), the delay is the viewer's
    /// correction on top of it, and a replay must apply the delay in force
    /// NOW rather than whichever one was in force when the cue was produced.
    private var storedDelaySeconds: Double = 0

    /// The subtitle offset in force, in seconds (see `setDelay`).
    var delaySeconds: Double { lock.withLock { storedDelaySeconds } }

    /// Cues reach the host from here on with the new offset; renditions take
    /// it at their next `flushSegment`. Nothing already handed out — a
    /// delivered cue, a `.vtt` on disk — is rewritten.
    func setDelay(_ seconds: Double) {
        lock.withLock { storedDelaySeconds = SubtitleDelay.normalized(seconds) }
    }

    init(outputDirectory: URL, cueHistory: SubtitleCueHistory = .complete) {
        self.outputDirectory = outputDirectory
        self.historyPolicy = cueHistory.normalized
    }

    /// The entries the history array actually still owns, evicted-but-
    /// uncompacted slots included — what `historyStats` must not undercount.
    var heldHistoryForTesting: (cues: Int, bytes: Int) {
        lock.withLock {
            let held = emittedCues.compactMap { $0 }
            return (cues: held.count, bytes: held.map(\.bytes).reduce(0, +))
        }
    }

    /// What the cue tap holds and what it let go of.
    var historyStats: SubtitleCueHistoryStats {
        lock.withLock {
            SubtitleCueHistoryStats(
                retainedCues: emittedCues.count - emittedStart, retainedBytes: emittedBytes,
                evictedCues: evictedCues, droppedBeforeOrigin: droppedBeforeOrigin
            )
        }
    }

    /// Renditions produced so far, in declaration order — what the caller feeds
    /// `MasterPlaylistBuilder`.
    var renditions: [MasterPlaylistBuilder.SubtitleRendition] {
        lock.withLock { storedRenditions }
    }

    /// Register an external `.srt` / `.vtt` file. Must happen before the remux
    /// starts; `PrismCoreSession` enforces that.
    func addExternalFile(_ file: ExternalFile) {
        lock.withLock { externalFiles.append(file) }
    }

    // MARK: - Setup

    /// Create a rendition per convertible source: embedded text streams first
    /// (in stream order), then the closed-caption services the scout found in
    /// the video, then registered external files. Returns the set of input
    /// stream indices whose packets `ingest` wants.
    @discardableResult
    func prepare(
        input: UnsafeMutablePointer<AVFormatContext>,
        preferredLanguage: String? = nil,
        preferredStreamIndex: Int32? = nil,
        closedCaptions: ClosedCaptionScout.Finding? = nil,
        closedCaptionLanguage: String? = nil
    ) throws -> Set<Int32> {
        var built: [Track] = []
        var hostOnly: [Int32: BitmapRenditionTrack] = [:]
        var descriptions: [MasterPlaylistBuilder.SubtitleRendition] = []

        // How many subtitle streams share each language — `isForcedRendition` needs to know
        // whether a forced track has a full sibling before it may be hidden as forced.
        var languageCounts: [String: Int] = [:]
        var hasTextTrack = false
        for index in 0..<Int32(input.pointee.nb_streams) {
            guard let stream = input.pointee.streams[Int(index)],
                  stream.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_SUBTITLE
            else { continue }
            languageCounts[avMetadataValue(stream.pointee.metadata, "language") ?? "", default: 0] += 1
            if Self.kind(for: stream.pointee.codecpar.pointee.codec_id) != nil { hasTextTrack = true }
        }

        for index in 0..<Int32(input.pointee.nb_streams) {
            guard let stream = input.pointee.streams[Int(index)] else { continue }
            let par = stream.pointee.codecpar.pointee
            guard par.codec_type == AVMEDIA_TYPE_SUBTITLE else { continue }
            let language = avMetadataValue(stream.pointee.metadata, "language")

            let converter: Track.Converter
            if let kind = Self.kind(for: par.codec_id) {
                converter = .text(kind, playResolution: Self.playResolution(of: stream.pointee.codecpar, kind: kind))
            } else if Self.ocrCodecs.contains(par.codec_id), SubtitleOCR.isAvailable,
                      let decoder = try? BitmapSubtitleDecoder(
                        codecpar: stream.pointee.codecpar, timeBase: stream.pointee.time_base
                      ) {
                // A bitmap track becomes a rendition through on-device OCR —
                // lossy by design (typography dies, text survives), but it is
                // the only form that rides PiP, AirPlay and the system menu.
                // Declared only when the source has no text track at all:
                // beside a real SRT, four unlabelled OCR readings of the same
                // dialogue are menu noise that hides the one worth choosing (a
                // Vision Pro menu of "English-SRT, Subtitles 2, 3, 4, 5" —
                // 2026-09-06). Beside one it is still built, host-only, for a
                // host that explicitly picked it (#119). A build without
                // Vision, or a decoder this build lacks, leaves the track
                // host-drawn exactly as before.
                let bitmap = BitmapRenditionTrack(decoder: decoder, language: language)
                guard !hasTextTrack else {
                    hostOnly[index] = bitmap
                    continue
                }
                converter = .bitmap(bitmap)
            } else {
                continue
            }

            let ordinal = built.count
            let writer = try WebVTTRenditionWriter(
                directory: outputDirectory.appendingPathComponent(Self.directoryName(ordinal), isDirectory: true)
            )
            built.append(
                Track(
                    inputIndex: index,
                    timeBase: stream.pointee.time_base,
                    converter: converter,
                    writer: writer,
                    assHeader: Self.assHeader(of: stream.pointee.codecpar),
                    movText: Self.movTextDescription(of: stream.pointee.codecpar),
                    zeroDurationIsExplicit: ASSTrackSet.zeroDurationIsExplicit(in: input)
                )
            )
            descriptions.append(
                MasterPlaylistBuilder.SubtitleRendition(
                    name: Self.renditionName(
                        language: language,
                        title: avMetadataValue(stream.pointee.metadata, "title"),
                        ordinal: ordinal
                    ),
                    language: language,
                    uri: "\(Self.directoryName(ordinal))/index.m3u8",
                    isForced: Self.isForcedRendition(
                        disposition: stream.pointee.disposition,
                        sameLanguageTracks: languageCounts[language ?? ""] ?? 1
                    )
                )
            )
        }

        if let closedCaptions {
            captionReader = ClosedCaptionReader(
                framing: closedCaptions.framing, codec: closedCaptions.codec
            )
            for channel in closedCaptions.channels {
                let ordinal = built.count
                let writer = try WebVTTRenditionWriter(
                    directory: outputDirectory.appendingPathComponent(
                        Self.directoryName(ordinal), isDirectory: true
                    )
                )
                built.append(
                    Track(
                        // No input stream index: captions have no stream of
                        // their own, which is the whole difficulty.
                        inputIndex: nil, timeBase: nil,
                        converter: .closedCaption(channel: channel), writer: writer
                    )
                )
                descriptions.append(
                    MasterPlaylistBuilder.SubtitleRendition(
                        name: ClosedCaptionReader.renditionName(
                            channel: channel, language: closedCaptionLanguage
                        ),
                        language: closedCaptionLanguage,
                        uri: "\(Self.directoryName(ordinal))/index.m3u8",
                        // A caption service is never "forced": it carries the
                        // whole programme's dialogue, and FORCED=YES would keep
                        // AVKit from ever listing it.
                        isForced: false
                    )
                )
            }
        }

        for file in lock.withLock({ externalFiles }) {
            // A file that can't be read or holds no cues gets no rendition at
            // all: an empty rendition in the menu is worse than a missing one.
            guard let cues = Self.loadExternalCues(file.url), !cues.isEmpty else { continue }
            let ordinal = built.count
            let writer = try WebVTTRenditionWriter(
                directory: outputDirectory.appendingPathComponent(Self.directoryName(ordinal), isDirectory: true)
            )
            // The whole file is converted up front; segmentation then follows
            // the video boundaries exactly like an embedded track's, so the
            // rendition playlist lines up 1:1 with the variant.
            writer.preload(cues)
            built.append(Track(inputIndex: nil, timeBase: nil, converter: .preloaded, writer: writer))
            descriptions.append(
                MasterPlaylistBuilder.SubtitleRendition(
                    name: file.name ?? file.language ?? "Subtitles \(ordinal + 1)",
                    language: file.language,
                    uri: "\(Self.directoryName(ordinal))/index.m3u8",
                    isForced: file.isForced
                )
            )
        }

        if lock.withLock({ assRendering }) == .libass, let assSet = ASSTrackSet(input: input) {
            lock.withLock { assTracks = assSet }
        }

        adopt(
            tracks: built,
            hostOnly: hostOnly,
            renditions: Self.applyingPreferredDefault(
                Self.withUniqueNames(descriptions),
                preferredLanguage: preferredLanguage,
                // `built` and `descriptions` are appended in step, so a
                // track's position is its rendition's. A bitmap track kept
                // host-only has no rendition, and names none here.
                preferredPosition: preferredStreamIndex.flatMap { index in
                    built.firstIndex { $0.inputIndex == index }
                }
            )
        )
        return Set(built.compactMap(\.inputIndex)).union(hostOnly.keys)
    }

    /// Publish what `prepare` built, then arm whatever the host asked for
    /// before it existed.
    private func adopt(
        tracks built: [Track],
        hostOnly: [Int32: BitmapRenditionTrack],
        renditions: [MasterPlaylistBuilder.SubtitleRendition]
    ) {
        let requested: [BitmapRenditionTrack] = lock.withLock {
            tracks = built
            hostOnlyBitmaps = hostOnly
            prepared = true
            storedRenditions = renditions
            return hostOCRRequests.compactMap(bitmapLocked(streamIndex:))
        }
        for bitmap in requested { bitmap.arm() }
    }

    /// `prepare`'s outcome for a source with host-only bitmap streams, which
    /// no fixture can carry: no FFmpeg build encodes PGS.
    func adoptHostOnlyBitmapsForTesting(_ hostOnly: [Int32: BitmapRenditionTrack]) {
        adopt(tracks: [], hostOnly: hostOnly, renditions: [])
    }

    // MARK: - libass

    /// Takes effect at `prepare`; the session refuses it after `start()`.
    func setASSRendering(_ mode: ASSRenderingMode) {
        lock.withLock { assRendering = mode }
    }

    /// Whether re-anchors should read subtitle packets ahead of the anchor:
    /// only when libass renderers exist (read after `prepare`).
    var prerollsSubtitlePackets: Bool { lock.withLock { assTracks != nil } }

    /// See `ASSTrackSet.earliestIndexedEventStart`; `nil` without libass.
    func earliestIndexedASSEventStart(in input: UnsafeMutablePointer<AVFormatContext>, before target: Double) -> Double? {
        lock.withLock { assTracks }?.earliestIndexedEventStart(in: input, before: target)
    }

    /// The libass renderer of one ASS/SSA stream — `nil` before `prepare`,
    /// for any other stream, or when the host never asked for `.libass`.
    func assRenderer(streamIndex: Int) -> ASSSubtitleRenderer? {
        lock.withLock { assTracks }?.renderer(streamIndex: streamIndex)
    }

    // MARK: - Host-requested OCR

    /// The host will draw this bitmap stream itself, from the cue tap: arm its
    /// OCR so the cues exist. Lazy arming alone never fires for such a host —
    /// it keeps AVPlayer's legible selection off, so no `.vtt` is fetched —
    /// and beside a text track the stream has no rendition to fetch anyway.
    ///
    /// Before `prepare` the request is kept and applied when the track is
    /// built; after it, the track is armed now and produces from the current
    /// read position on. A stream that is not OCR-able here (text, an
    /// undecodable codec, no Vision) is ignored. One-way, like arming.
    func requestHostOCR(streamIndex: Int32) {
        let bitmap: BitmapRenditionTrack? = lock.withLock {
            hostOCRRequests.insert(streamIndex)
            return prepared ? bitmapLocked(streamIndex: streamIndex) : nil
        }
        bitmap?.arm()
    }

    /// Whether `requestHostOCR` reached a real track — for tests and the
    /// session's diagnostics. `false` before `prepare`.
    func isHostOCRArmed(streamIndex: Int32) -> Bool {
        lock.withLock { bitmapLocked(streamIndex: streamIndex) }?.isArmed ?? false
    }

    /// The OCR track behind a source stream, declared or host-only. Caller
    /// holds `lock`.
    private func bitmapLocked(streamIndex: Int32) -> BitmapRenditionTrack? {
        if let hostOnly = hostOnlyBitmaps[streamIndex] { return hostOnly }
        for track in tracks where track.inputIndex == streamIndex {
            if case .bitmap(let bitmap) = track.converter { return bitmap }
        }
        return nil
    }

    /// Force every rendition's `NAME` to be unique within the group.
    ///
    /// HLS forbids two renditions in one group sharing a `NAME`
    /// (RFC 8216 §4.3.4.1), and AVFoundation enforces it the expensive way: it
    /// keeps the first and **silently discards** the rest. No error, no log —
    /// the option simply is not in the legible `AVMediaSelectionGroup`, and a
    /// host that builds its menu from that group shows one track where the
    /// source had two.
    ///
    /// Which is not an exotic shape. The name falls back to the container's
    /// title, then the language tag, and a forced track is usually untitled —
    /// so an MKV with `eng` full plus `eng` forced (the ordinary way a disc rip
    /// carries foreign-dialogue subtitles) produced two renditions both named
    /// `eng`, and the forced one lost. It was invisible from the playlist text,
    /// which listed both lines correctly, `FORCED=YES` and all.
    ///
    /// What the player's menu calls a rendition.
    ///
    /// The language, in its own name, the way Apple's playlists and the converted files do:
    /// "English", "Français". A muxer's title is usually noise ("English-SRT") and is dropped —
    /// unless it says what *kind* of track this is (SDH, forced, signs), which the language alone
    /// cannot, and then it rides along: "English (Signs & Songs)". No language, no title: an
    /// ordinal, and `withUniqueNames` keeps collisions apart.
    static func renditionName(language: String?, title: String?, ordinal: Int) -> String {
        let endonym = language.flatMap { code -> String? in
            let locale = Locale(identifier: code)
            return locale.localizedString(forLanguageCode: code)?.capitalized(with: locale)
        }
        let kindWords = ["sdh", "cc", "hearing", "forced", "signs", "songs", "commentary"]
        let describes = title.map { t in kindWords.contains { t.lowercased().contains($0) } } ?? false
        switch (endonym, title) {
        case (let name?, let t?) where describes: return "\(name) (\(t))"
        case (let name?, _): return name
        case (nil, let t?): return t
        case (nil, nil): return "Subtitles \(ordinal + 1)"
        }
    }

    /// Whether a subtitle stream should be declared `FORCED=YES`.
    ///
    /// AVKit never lists a forced rendition in its subtitle menu — it shows one only on its own
    /// initiative, for foreign dialogue. That is right for a disc rip's forced track, which sits
    /// beside a full track of the same language. It is wrong for the common release whose only
    /// text track is flagged both default and forced (YTS does this to every SRT it muxes): passed
    /// through, the film's one set of subtitles becomes unreachable from the player. So a forced
    /// flag is honoured only when the track has a same-language sibling to be the full version;
    /// alone, it is the full version, whatever the flag says.
    static func isForcedRendition(disposition: Int32, sameLanguageTracks: Int) -> Bool {
        guard disposition & AV_DISPOSITION_FORCED != 0 else { return false }
        return sameLanguageTracks > 1
    }

    /// The disambiguator is a bare ordinal rather than something descriptive
    /// like "Forced": AVFoundation already appends "Forced" to the *display*
    /// name of a `FORCED=YES` rendition, so naming one "English (Forced)"
    /// reads back as "English (Forced) Forced" in the menu.
    static func withUniqueNames(
        _ descriptions: [MasterPlaylistBuilder.SubtitleRendition]
    ) -> [MasterPlaylistBuilder.SubtitleRendition] {
        // Case-insensitive: "English" and "english" are two legal NAMEs by the
        // letter of the spec and one indistinguishable row in any menu.
        var used: Set<String> = []
        return descriptions.map { description in
            var name = description.name
            var ordinal = 2
            while !used.insert(name.lowercased()).inserted {
                name = "\(description.name) \(ordinal)"
                ordinal += 1
            }
            var unique = description
            unique.name = name
            return unique
        }
    }

    /// Mark the rendition that answers the host's `preferredSubtitleLanguage`
    /// as the group's `DEFAULT`, leaving every other flag alone.
    ///
    /// Three properties this deliberately has:
    ///
    /// - **No match is a no-op.** An unmatched preference (or none at all)
    ///   returns the descriptions untouched — `DEFAULT=NO` everywhere, the
    ///   pre-existing behaviour, never an error and never an empty group.
    /// - **Nothing is dropped.** Every rendition is still declared and still
    ///   selectable; this moves one flag, it does not filter the menu.
    /// - **Forced semantics are untouched.** `isForced` is computed from the
    ///   container's disposition (see `isForcedRendition`) and is not read or
    ///   written here. It only breaks *ties*: between a full and a forced
    ///   rendition of the same language the full one wins the DEFAULT, because
    ///   a viewer who asked for Czech subtitles and got the foreign-dialogue
    ///   track would see almost nothing and conclude the preference did not
    ///   work. A forced rendition can still take it when it is the only match.
    ///
    /// `preferredPosition` — the rendition the host named by source stream
    /// index — wins over the language outright: it is how a host picks one
    /// of two same-language tracks (a full and an SDH English, say).
    static func applyingPreferredDefault(
        _ descriptions: [MasterPlaylistBuilder.SubtitleRendition],
        preferredLanguage: String?,
        preferredPosition: Int? = nil
    ) -> [MasterPlaylistBuilder.SubtitleRendition] {
        guard let index = preferredPosition.flatMap({ descriptions.indices.contains($0) ? $0 : nil })
            ?? LanguageMatch.bestIndex(
            in: descriptions,
            preferred: preferredLanguage,
            language: \.language,
            bonus: { $0.isForced ? 0 : 1 }
        ) else { return descriptions }
        var updated = descriptions
        updated[index].isDefault = true
        return updated
    }

    // MARK: - Lazy arming

    /// What the loopback provider should do with a subtitle-segment fetch.
    enum DemandVerdict {
        /// The file on disk (or its absence) is the truth — serve normally.
        case serveAsIs
        /// The file was cut while the track was unarmed: header-only, with the
        /// OCR skipped. Re-produce it instead of serving the stale empty.
        case regenerate
    }

    /// The provider reports every `.vtt` fetch here, and this is what arms a
    /// bitmap track: OCR runs only for renditions someone actually selected.
    /// Arming on the segment fetch and not the playlist deliberately —
    /// AVPlayer may prefetch rendition playlists it never plays, but it
    /// fetches segments only for the selection.
    ///
    /// Server-thread safe; the stale file is deleted here so the provider's
    /// wait-for-file resolves on the re-produced one, never the stale empty.
    func noteSegmentDemand(path: String) -> DemandVerdict {
        guard let (ordinal, index) = Self.renditionSegment(inPath: path) else { return .serveAsIs }
        let track = lock.withLock { tracks.indices.contains(ordinal) ? tracks[ordinal] : nil }
        guard let track, case .bitmap(let bitmap) = track.converter else { return .serveAsIs }

        bitmap.arm()
        guard bitmap.isStale(index) else { return .serveAsIs }
        try? FileManager.default.removeItem(
            at: outputDirectory
                .appendingPathComponent(Self.directoryName(ordinal), isDirectory: true)
                .appendingPathComponent(String(format: "seg%05d.vtt", index))
        )
        return .regenerate
    }

    /// `subs<ordinal>/seg<index>.vtt` at the end of a request path, or `nil`
    /// for anything else (playlists included).
    static func renditionSegment(inPath path: String) -> (ordinal: Int, index: Int)? {
        let parts = path.split(separator: "/")
        guard parts.count >= 2 else { return nil }
        let directory = parts[parts.count - 2]
        let name = parts[parts.count - 1]
        guard directory.hasPrefix("subs"), let ordinal = Int(directory.dropFirst(4)),
              name.hasPrefix("seg"), name.hasSuffix(".vtt"),
              let index = Int(name.dropFirst(3).dropLast(4))
        else { return nil }
        return (ordinal, index)
    }

    /// The presentation origin (first video PTS, in seconds). Every writer needs
    /// it before the first flush; see `WebVTTRenditionWriter` for what it means
    /// for `X-TIMESTAMP-MAP`.
    func setTimelineOrigin(seconds: Double) {
        guard !originSet else { return }
        originSet = true
        for track in tracks { track.writer.setTimelineOrigin(seconds: seconds) }
        // The same rebase the cue tap applies, so a frame asked for at a
        // cue's `start` shows that cue.
        lock.withLock { assTracks }?.setTimelineOrigin(max(0, seconds))

        // The origin is what the host tap rebases against — flush whatever
        // arrived before it existed.
        var toDeliver: [TimedTextCue] = []
        var handler: (@Sendable (TimedTextCue) -> Void)?
        lock.withLock {
            timelineOriginSeconds = max(0, seconds)
            for pending in preOriginCues {
                // Retained or not, the cue reaches the handler: the history
                // bound limits the replay, never live delivery.
                if let rebased = rebasedLocked(streamIndex: pending.streamIndex, pending.cue),
                   let delayed = rebased.delayed(by: storedDelaySeconds) {
                    toDeliver.append(delayed)
                }
            }
            preOriginCues = []
            preOriginBytes = 0
            handler = cueHandler
        }
        if let handler {
            for cue in toDeliver { handler(cue) }
        }
    }

    // MARK: - Host cue tap

    /// Register (or clear) the host's cue sink. Everything already produced —
    /// under `.bounded`, everything still retained — is replayed to a new
    /// handler first, in production order: a host that attaches after
    /// `start()` returned must not miss the opening dialogue.
    func setCueHandler(_ handler: (@Sendable (TimedTextCue) -> Void)?) {
        let replay: [TimedTextCue] = lock.withLock {
            cueHandler = handler
            guard handler != nil else { return [] }
            return emittedCues[emittedStart...].compactMap { $0?.cue.delayed(by: storedDelaySeconds) }
        }
        guard let handler else { return }
        for cue in replay { handler(cue) }
    }

    /// Rebase one produced cue onto the played timeline and hand it to the
    /// host — or hold it until the origin exists. Internal, not private, so
    /// the history bound can be driven with thousands of cues no fixture holds.
    func emitHostCue(streamIndex: Int32, _ cue: SubtitleCue) {
        var toDeliver: TimedTextCue?
        var handler: (@Sendable (TimedTextCue) -> Void)?
        lock.withLock {
            guard originSet else {
                enqueuePreOriginLocked(streamIndex: streamIndex, cue)
                return
            }
            toDeliver = rebasedLocked(streamIndex: streamIndex, cue)?.delayed(by: storedDelaySeconds)
            handler = cueHandler
        }
        if let handler, let toDeliver { handler(toDeliver) }
    }

    /// Origin-rebased, deduplicated host cue — `nil` for an empty, inverted or
    /// already-emitted one. Caller holds `lock`.
    private func rebasedLocked(streamIndex: Int32, _ cue: SubtitleCue) -> TimedTextCue? {
        guard !cue.text.isEmpty else { return nil }
        let start = Swift.max(0, cue.start - timelineOriginSeconds)
        let end = cue.end - timelineOriginSeconds
        guard end > start else { return nil }
        let key = Self.historyKey(streamIndex: streamIndex, cue)
        guard !emittedKeys.contains(key) else { return nil }
        let rebased = TimedTextCue(
            streamIndex: streamIndex, start: start, end: end, text: cue.text, placement: cue.placement,
            styled: cue.styled
        )
        retainLocked(HistoryEntry(key: key, cue: rebased, bytes: Self.historyBytes(key: key, cue: cue)))
        return rebased
    }

    /// The dedup identity of a produced cue: its source, not its rebased,
    /// times — so it is known before the origin is, and the pre-origin queue
    /// can be charged the same bytes the history will be.
    ///
    /// Styling is part of the identity: two ASS events of one track at one
    /// time with the same word ("EXIT" over two doors) differ only in style
    /// and position, and keyed on text alone the second never reached the
    /// host. A re-demux of the same event styles it identically, so the
    /// fingerprint still dedups it. Unstyled cues keep the plain key.
    private static func historyKey(streamIndex: Int32, _ cue: SubtitleCue) -> String {
        let plain = "\(streamIndex)|\(cue.start)|\(cue.end)|\(cue.text)"
        guard cue.styled != nil || cue.placement != nil else { return plain }
        var hasher = Hasher()
        hasher.combine(cue.styled)
        hasher.combine(cue.placement)
        // Per-process seed is fine: the history never outlives the process.
        return plain + "|" + String(UInt(bitPattern: hasher.finalize()), radix: 36)
    }

    /// What a cue costs the history: its text plus its key, both as UTF-8 —
    /// the key holds a second copy of the text, and leaving it out would let
    /// the real footprint run to twice the bound. The styled runs are charged
    /// in full — fonts, voices, classes and per-run overhead, not only their
    /// words (`StyledSubtitleText.footprint`, review r5 P1.3).
    private static func historyBytes(key: String, cue: SubtitleCue) -> Int {
        key.utf8.count + cue.text.utf8.count + (cue.styled?.footprint ?? 0)
    }

    /// Admit one deduplicated cue to the history, evicting the oldest under
    /// `.bounded`. Caller holds `lock`.
    private func retainLocked(_ entry: HistoryEntry) {
        guard case .bounded(let maxCues, let maxBytes) = historyPolicy else {
            emittedCues.append(entry)
            emittedKeys.insert(entry.key)
            emittedBytes += entry.bytes
            return
        }
        // Delivered live by the caller, never kept: retaining it would evict
        // the whole window and still not fit.
        guard entry.bytes <= maxBytes else {
            evictedCues += 1
            return
        }
        while emittedCues.count - emittedStart >= maxCues || emittedBytes + entry.bytes > maxBytes {
            // Every slot from `emittedStart` on is live; release it now.
            guard let oldest = emittedCues[emittedStart] else { break }
            emittedCues[emittedStart] = nil
            emittedKeys.remove(oldest.key)
            emittedBytes -= oldest.bytes
            emittedStart += 1
            evictedCues += 1
        }
        // Compact once the dead prefix outweighs the live window, so the
        // array stays within twice the bound and eviction stays amortised O(1).
        if emittedStart > 0, emittedStart >= emittedCues.count - emittedStart {
            emittedCues.removeFirst(emittedStart)
            emittedStart = 0
        }
        emittedCues.append(entry)
        emittedKeys.insert(entry.key)
        emittedBytes += entry.bytes
    }

    /// Hold a cue until the origin exists, dropping the oldest held under
    /// `.bounded` — these were never delivered, so every drop is counted.
    /// Caller holds `lock`.
    private func enqueuePreOriginLocked(streamIndex: Int32, _ cue: SubtitleCue) {
        let bytes = Self.historyBytes(key: Self.historyKey(streamIndex: streamIndex, cue), cue: cue)
        if case .bounded(let maxCues, let maxBytes) = historyPolicy {
            // No origin, so it cannot be delivered live either.
            guard bytes <= maxBytes else {
                droppedBeforeOrigin += 1
                return
            }
            // removeFirst is O(n); the queue is empty in practice
            // (subtitles follow the first keyframe), a head index if not.
            while preOriginCues.count >= maxCues || preOriginBytes + bytes > maxBytes {
                preOriginBytes -= preOriginCues.removeFirst().bytes
                droppedBeforeOrigin += 1
            }
        }
        preOriginCues.append((streamIndex, cue, bytes))
        preOriginBytes += bytes
    }

    // MARK: - Production

    /// Convert one subtitle packet into cues. Packets for streams that aren't
    /// tracked (a codec we neither convert nor OCR) are ignored.
    func ingest(_ packet: UnsafeMutablePointer<AVPacket>) {
        let streamIndex = Int32(packet.pointee.stream_index)
        lock.withLock { assTracks }?.ingest(packet)
        if let bitmap = hostOnlyBitmaps[streamIndex] {
            // No rendition to write into: the host tap is the only consumer.
            for cue in bitmap.ingest(packet) { emitHostCue(streamIndex: streamIndex, cue) }
            return
        }
        guard let track = tracks.first(where: { $0.inputIndex == streamIndex }) else { return }

        switch track.converter {
        // Neither has a source packet: an external file was converted in
        // `prepare`, a caption service arrives through `ingestVideoPacket`.
        case .preloaded, .closedCaption:
            return
        case .bitmap(let bitmap):
            // Bitmap events carry their own AV_TIME_BASE-derived times; the
            // decoder needs the packet even when its pts is unset (PGS spreads
            // one composition over several packets).
            for cue in bitmap.ingest(packet) {
                track.writer.add(cue)
                emitHostCue(streamIndex: streamIndex, cue)
            }
        case .text(let kind, let playResolution):
            guard let timeBase = track.timeBase,
                  packet.pointee.pts != swift_AV_NOPTS_VALUE(),
                  let data = packet.pointee.data, packet.pointee.size > 0
            else { return }
            let payload = Data(bytes: data, count: Int(packet.pointee.size))
            let tick = av_q2d(timeBase)
            let duration: Double
            if kind == .ass {
                // A zero-length ASS event is hidden by definition; with the
                // fallback length it covered the next line for 3 s.
                guard let event = ASSTrackSet.eventDuration(
                    payload: payload, packetDuration: packet.pointee.duration, tick: tick,
                    zeroDurationIsExplicit: track.zeroDurationIsExplicit
                ) else { return }
                duration = event
            } else {
                duration = packet.pointee.duration > 0
                    ? Double(packet.pointee.duration) * tick
                    : WebVTTRenditionWriter.fallbackCueSeconds
            }
            guard let converted = TextSubtitleConverter.convert(
                payload, kind: kind, playResolution: playResolution, assHeader: track.assHeader,
                movText: track.movText
            ) else { return }

            let start = Double(packet.pointee.pts) * tick
            // A WebVTT track's own cue settings are the most faithful
            // placement there is; they outrank anything read off the payload.
            let sourceSettings = kind == .webvtt
                ? Self.webVTTSettings(on: packet).flatMap(TextCuePlacement.sanitizedWebVTTSettings)
                : nil
            let placement = sourceSettings.flatMap(TextCuePlacement.init(webVTTSettings:)) ?? converted.placement
            var styled = converted.styled
            if sourceSettings != nil { styled?.placement = placement }
            let cue = SubtitleCue(
                start: start, end: start + duration, text: converted.text,
                settings: sourceSettings ?? converted.placement?.webVTTSettings,
                placement: placement, styled: styled
            )
            track.writer.add(cue)
            emitHostCue(streamIndex: streamIndex, cue)
        }
    }

    /// One **video** packet, for the closed captions riding inside it.
    ///
    /// `presentationSeconds` is the packet's PTS on the source's own axis —
    /// the same axis `ingest` puts a text cue's start on, and the one
    /// `flushSegment` cuts against. Using DTS here instead would drift every
    /// caption on any stream with B-frames.
    ///
    /// No-op unless the scout found captions, so a source without them pays
    /// nothing but the caller's own `hasClosedCaptions` check.
    func ingestVideoPacket(_ bytes: UnsafeBufferPointer<UInt8>, presentationSeconds: Double) {
        guard let captionReader else { return }
        captionReader.ingest(bytes, presentationSeconds: presentationSeconds)
        deliver(captionReader.drainCues())
    }

    /// End of stream: release the reorder window and close whatever caption is
    /// still standing. Without this the last few frames of captions are still
    /// in the window when the producer stops, and the caption on screen at EOF
    /// never gets an end.
    func flushClosedCaptions(endSeconds: Double) {
        guard let captionReader else { return }
        deliver(captionReader.flush(at: endSeconds))
    }

    private func deliver(_ cues: [ClosedCaptionReader.ChannelCue]) {
        guard !cues.isEmpty else { return }
        for entry in cues {
            guard let track = tracks.first(where: {
                if case .closedCaption(let channel) = $0.converter { return channel == entry.channel }
                return false
            }) else { continue }
            track.writer.add(entry.cue)
            // A caption has no source stream to name, so the host tap gets a
            // synthetic negative index — CC1 is -1, CC4 is -4. Negative is the
            // point: it can never collide with a real `SubtitleTrackInfo`
            // index, so a host routing cues by index cannot mistake one for a
            // demuxed track.
            emitHostCue(streamIndex: Int32(-entry.channel), entry.cue)
        }
    }

    /// Cut every rendition on the video segment's own boundaries (source
    /// seconds), so segment N of a rendition covers segment N of the variant.
    func flushSegment(start: Double, end: Double) throws {
        // Before anything is written: a caption standing across this cut has to
        // become a cue up to the boundary, or the segment that was showing it
        // ships without it.
        if let captionReader { deliver(captionReader.advance(to: end)) }
        let delay = delaySeconds
        for track in tracks {
            // An open bitmap cue splits at the boundary: its first part is
            // written into this segment, its tail re-opens into the next —
            // a composition standing longer than a segment must not vanish
            // from the playlist while it stands on screen.
            if case .bitmap(let bitmap) = track.converter {
                // Bookkeep what this cut is: an unarmed cut is stale (the OCR
                // was skipped; a fetch must re-produce it), an armed cut is
                // the re-production that clears it.
                let index = track.writer.nextSegmentIndex
                if bitmap.isArmed {
                    bitmap.clearStale(index)
                } else {
                    bitmap.recordStale(index)
                }
                if let head = bitmap.splitPending(at: end) {
                    track.writer.add(head)
                    // The host gets the head too: a cue otherwise reaches the
                    // tap only once its end is known, and a composition that
                    // stands for seconds would arrive after its own start.
                    if let inputIndex = track.inputIndex { emitHostCue(streamIndex: inputIndex, head) }
                }
            }
            try track.writer.flushSegment(start: start, end: end, delaySeconds: delay)
        }
        // Host-only tracks split on the same boundaries, for the same reason
        // — the variant's cut is the cadence the demux keeps ahead of play.
        for (streamIndex, bitmap) in hostOnlyBitmaps {
            if let head = bitmap.splitPending(at: end) { emitHostCue(streamIndex: streamIndex, head) }
        }
    }

    /// Planned mode on every rendition (see `WebVTTRenditionWriter`).
    func writePlannedVOD(durations: [Double]) throws {
        for track in tracks {
            try track.writer.writePlannedVOD(durations: durations)
        }
    }

    /// Demand-driven jump on every rendition.
    func reanchor(segmentIndex: Int, startSeconds: Double) {
        // The reorder window holds frames from before the seek and the 608
        // terminal holds a screen that belongs to them; neither survives a jump.
        captionReader?.reanchor()
        for track in tracks {
            if case .bitmap(let bitmap) = track.converter {
                bitmap.reanchor()
            }
            track.writer.reanchor(segmentIndex: segmentIndex, startSeconds: startSeconds)
        }
        for bitmap in hostOnlyBitmaps.values { bitmap.reanchor() }
    }

    /// Every rendition's media playlist, for a sequential session's
    /// `SequentialWindow`. Producer thread only, like `flushSegment`: the
    /// track list is settled by `prepare`, before the first packet.
    var mediaPlaylists: [MediaPlaylistWriter] {
        tracks.map(\.writer.playlist)
    }

    /// `EXT-X-ENDLIST` on every rendition playlist.
    func finish() throws {
        for track in tracks {
            try track.writer.finish()
        }
    }

    // MARK: - Helpers

    static func directoryName(_ ordinal: Int) -> String { "subs\(ordinal)" }

    /// Payload shape for a subtitle codec, or `nil` if it isn't text we
    /// convert.
    static func kind(for codecID: AVCodecID) -> TextSubtitleConverter.Kind? {
        switch codecID {
        case AV_CODEC_ID_SUBRIP, AV_CODEC_ID_TEXT: return .subrip
        case AV_CODEC_ID_ASS, AV_CODEC_ID_SSA: return .ass
        case AV_CODEC_ID_WEBVTT: return .webvtt
        case AV_CODEC_ID_MOV_TEXT: return .movText
        default: return nil
        }
    }

    /// The ASS script header's play resolution for an ASS/SSA stream (its
    /// extradata is the `[Script Info]` block and styles); `nil` for the
    /// other text kinds, whose `\pos` — if an author pasted one in — has no
    /// unit to be measured in.
    static func playResolution(
        of codecpar: UnsafePointer<AVCodecParameters>, kind: TextSubtitleConverter.Kind
    ) -> TextSubtitleConverter.PlayResolution? {
        guard kind == .ass, let extradata = codecpar.pointee.extradata, codecpar.pointee.extradata_size > 0
        else { return nil }
        return TextSubtitleConverter.playResolution(
            fromASSHeader: Data(bytes: extradata, count: Int(codecpar.pointee.extradata_size))
        )
    }

    /// The parsed script header of an ASS/SSA stream (its extradata), `nil`
    /// for any other codec or an empty header.
    /// A mov_text stream's sample description (its extradata), `nil` for
    /// any other codec or a record too short to hold one.
    static func movTextDescription(
        of codecpar: UnsafePointer<AVCodecParameters>
    ) -> TextSubtitleConverter.MovTextDescription? {
        guard codecpar.pointee.codec_id == AV_CODEC_ID_MOV_TEXT, let extradata = codecpar.pointee.extradata,
              codecpar.pointee.extradata_size > 0 else { return nil }
        return .init(Data(bytes: extradata, count: Int(codecpar.pointee.extradata_size)))
    }

    static func assHeader(of codecpar: UnsafePointer<AVCodecParameters>) -> ASSScriptHeader? {
        guard kind(for: codecpar.pointee.codec_id) == .ass, let extradata = codecpar.pointee.extradata,
              codecpar.pointee.extradata_size > 0 else { return nil }
        return ASSScriptHeader(data: Data(bytes: extradata, count: Int(codecpar.pointee.extradata_size)))
    }

    /// The cue-settings string the demuxer attached to a WebVTT packet, if
    /// any — verbatim, as it followed the timing line in the source. Both the
    /// WebVTT and the Matroska demuxers attach it; the payload itself never
    /// carries it.
    static func webVTTSettings(on packet: UnsafeMutablePointer<AVPacket>) -> String? {
        var size = 0
        guard let raw = av_packet_get_side_data(packet, AV_PKT_DATA_WEBVTT_SETTINGS, &size), size > 0
        else { return nil }
        return String(bytes: UnsafeRawBufferPointer(start: raw, count: Int(size)), encoding: .utf8)
    }

    /// Read and convert a whole sidecar file. The extension picks the parser;
    /// unknown extensions are tried as WebVTT and then SRT, because a sidecar
    /// served over HTTP often has no usable path extension at all.
    static func loadExternalCues(_ url: URL) -> [SubtitleCue]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1)
        else { return nil }

        switch url.pathExtension.lowercased() {
        case "vtt":
            return TextSubtitleConverter.cues(fromWebVTT: text)
        case "srt":
            return TextSubtitleConverter.cues(fromSRT: text)
        case "ass", "ssa":
            return TextSubtitleConverter.cues(fromASS: text)
        default:
            let asVTT = TextSubtitleConverter.cues(fromWebVTT: text)
            return asVTT.isEmpty ? TextSubtitleConverter.cues(fromSRT: text) : asVTT
        }
    }
}

import Testing
import Foundation
import os
import Libavformat
import Libavcodec
import Libavutil
@testable import PrismCore

/// An ASS/SSA event whose End is at or before its Start (karaoke templates,
/// timing markers) is hidden. Before this fix both demuxed paths — the libass
/// feed and the WebVTT text rendition — gave it the 3 s fallback length, so
/// it covered the next line. A length that is merely unknown still gets the
/// fallback; other text kinds are untouched.
@Suite("ASS zero-length events")
struct ASSZeroDurationTests {

    private static let fallback = WebVTTRenditionWriter.fallbackCueSeconds
    private static let header = """
    [Script Info]
    ScriptType: v4.00+

    [Events]
    Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
    """

    /// A context with an ASS stream at 0 and an SRT stream at 1, on a
    /// millisecond time base, claiming `demuxer` (`nil` = none).
    private func context(demuxer: String?) throws -> UnsafeMutablePointer<AVFormatContext> {
        let input = try #require(avformat_alloc_context())
        if let demuxer { input.pointee.iformat = try #require(av_find_input_format(demuxer)) }
        for (codec, extradata) in [(AV_CODEC_ID_ASS, Data(Self.header.utf8)), (AV_CODEC_ID_SUBRIP, Data())] {
            let stream = try #require(avformat_new_stream(input, nil))
            stream.pointee.codecpar.pointee.codec_type = AVMEDIA_TYPE_SUBTITLE
            stream.pointee.codecpar.pointee.codec_id = codec
            stream.pointee.time_base = AVRational(num: 1, den: 1_000)
            guard !extradata.isEmpty else { continue }
            let buffer = try #require(av_mallocz(extradata.count + Int(AV_INPUT_BUFFER_PADDING_SIZE)))
                .assumingMemoryBound(to: UInt8.self)
            extradata.copyBytes(to: buffer, count: extradata.count)
            stream.pointee.codecpar.pointee.extradata = buffer
            stream.pointee.codecpar.pointee.extradata_size = Int32(extradata.count)
        }
        return input
    }

    /// Hand one packet (ms timestamps) to `consume`, then free it.
    private func withPacket(
        _ text: String, stream: Int32, pts: Int64, duration: Int64,
        _ consume: (UnsafeMutablePointer<AVPacket>) -> Void
    ) throws {
        let bytes = Array(text.utf8)
        let packet = try #require(av_packet_alloc())
        var owned: UnsafeMutablePointer<AVPacket>? = packet
        defer { av_packet_free(&owned) }
        #expect(av_new_packet(packet, Int32(bytes.count)) == 0)
        let payload = try #require(packet.pointee.data)
        bytes.withUnsafeBufferPointer { payload.update(from: $0.baseAddress!, count: bytes.count) }
        packet.pointee.pts = pts
        packet.pointee.duration = duration
        packet.pointee.stream_index = stream
        consume(packet)
    }

    @Test func eventDurationTellsZeroFromUnknown() {
        func duration(_ payload: String, _ packet: Int64, explicit: Bool) -> Double? {
            ASSTrackSet.eventDuration(payload: Data(payload.utf8), packetDuration: packet, tick: 0.001,
                                      zeroDurationIsExplicit: explicit)
        }
        let block = "0,0,Default,,0,0,0,,Ahoj"
        // Normal: the packet's own length, wherever it came from.
        #expect(duration(block, 1_500, explicit: true) == 1.5)
        #expect(duration(block, 1_500, explicit: false) == 1.5)
        // Matroska's 0 is an event that ends where it starts.
        #expect(duration(block, 0, explicit: true) == nil)
        // Elsewhere 0 is FFmpeg's "unknown"; negative and NOPTS always are.
        #expect(duration(block, 0, explicit: false) == Self.fallback)
        #expect(duration(block, -1, explicit: true) == Self.fallback)
        #expect(duration(block, Int64.min, explicit: true) == Self.fallback)

        // A full Dialogue line decides by its own Start/End — zero and
        // negative hide it even under a positive packet duration.
        #expect(duration("Dialogue: 0,0:00:05.00,0:00:05.00,Default,,0,0,0,,Kara", 1_000, explicit: false) == nil)
        #expect(duration("Dialogue: 0,0:00:05.00,0:00:04.00,Default,,0,0,0,,Back", 1_000, explicit: false) == nil)
        #expect(duration("Dialogue: Marked=0,0:00:05.00,0:00:05.00,Default,,0,0,0,,SSA", 0, explicit: false) == nil)
        // …and a positive one survives an explicit 0 packet, at its own length.
        #expect(duration("Dialogue: 0,0:00:05.00,0:00:07.50,Default,,0,0,0,,Real", 0, explicit: true) == 2.5)
        #expect(duration("Dialogue: 0,0:00:05.00,0:00:07.50,Default,,0,0,0,,Real", 1_000, explicit: false) == 1)

        #expect(ASSTrackSet.dialogueTiming(Data(block.utf8)) == nil)
        #expect(ASSTrackSet.dialogueTiming(Data("Dialogue: 0,0:00:01.00,0:00:02.50,D,,0,0,0,,x".utf8))
            .map { [$0.start, $0.end] } == [1, 2.5])
    }

    @Test func zeroIsExplicitOnlyFromMatroska() throws {
        for (demuxer, expected) in [("matroska", true), (nil, false)] as [(String?, Bool)] {
            let input = try context(demuxer: demuxer)
            defer { avformat_free_context(input) }
            #expect(ASSTrackSet.zeroDurationIsExplicit(in: input) == expected, "\(demuxer ?? "none")")
        }
    }

    /// The libass feed (embedded track, preroll re-reads included).
    @Test func libassFeedSkipsZeroLengthEvents() throws {
        let input = try context(demuxer: "matroska")
        defer { avformat_free_context(input) }
        let set = try #require(ASSTrackSet(input: input))
        let renderer = try #require(set.renderer(streamIndex: 0))
        try withPacket("0,0,Default,,0,0,0,,Karaoke template", stream: 0, pts: 1_000, duration: 0) { set.ingest($0) }
        #expect(renderer.eventCount == 0, "a zero-length event must not reach libass")
        try withPacket("1,0,Default,,0,0,0,,Dialogue", stream: 0, pts: 1_000, duration: 2_000) { set.ingest($0) }
        #expect(renderer.eventCount == 1)
        // Negative = unknown: still shown, for the fallback length.
        try withPacket("2,0,Default,,0,0,0,,Unknown length", stream: 0, pts: 4_000, duration: -1) { set.ingest($0) }
        #expect(renderer.eventCount == 2)

        // From a demuxer where 0 means unknown, the line keeps the fallback.
        let other = try context(demuxer: nil)
        defer { avformat_free_context(other) }
        let otherSet = try #require(ASSTrackSet(input: other))
        try withPacket("0,0,Default,,0,0,0,,No length", stream: 0, pts: 1_000, duration: 0) { otherSet.ingest($0) }
        let otherRenderer = try #require(otherSet.renderer(streamIndex: 0))
        #expect(otherRenderer.eventCount == 1)
    }

    /// The WebVTT rendition / host cue path, and SRT beside it untouched.
    @Test func textRenditionSkipsZeroLengthEvents() throws {
        func cues(demuxer: String?, _ feed: [(text: String, stream: Int32, pts: Int64, duration: Int64)]) throws
            -> [TimedTextCue] {
            let input = try context(demuxer: demuxer)
            defer { avformat_free_context(input) }
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ass-zero-\(UUID())")
            defer { try? FileManager.default.removeItem(at: directory) }
            let set = SubtitleRenditionSet(outputDirectory: directory)
            try set.prepare(input: input)
            let received = OSAllocatedUnfairLock<[TimedTextCue]>(initialState: [])
            set.setCueHandler { cue in received.withLock { $0.append(cue) } }
            set.setTimelineOrigin(seconds: 0)
            for packet in feed {
                try withPacket(packet.text, stream: packet.stream, pts: packet.pts, duration: packet.duration) {
                    set.ingest($0)
                }
            }
            return received.withLock { $0 }
        }

        let matroska = try cues(demuxer: "matroska", [
            ("0,0,Default,,0,0,0,,Template", 0, 1_000, 0),
            ("1,0,Default,,0,0,0,,Dialogue", 0, 1_000, 2_000),
            ("2,0,Default,,0,0,0,,Unknown", 0, 5_000, -1),
            ("Dialogue: 0,0:00:08.00,0:00:07.00,Default,,0,0,0,,Backwards", 0, 8_000, 1_000),
            ("SRT unknown", 1, 10_000, 0),
        ])
        #expect(matroska.map(\.text) == ["Dialogue", "Unknown", "SRT unknown"])
        #expect(matroska.map { $0.end - $0.start } == [2, Self.fallback, Self.fallback])

        let other = try cues(demuxer: nil, [("0,0,Default,,0,0,0,,No length", 0, 1_000, 0)])
        #expect(other.map(\.text) == ["No length"])
        #expect(other.first.map { $0.end - $0.start } == Self.fallback)
    }

    /// Sidecar `.ass`: zero and negative events never become cues.
    @Test func sidecarSkipsZeroAndNegativeEvents() throws {
        let script = """
        [Script Info]
        ScriptType: v4.00+
        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:01.00,0:00:01.00,Default,,0,0,0,,Zero
        Dialogue: 0,0:00:02.00,0:00:01.50,Default,,0,0,0,,Negative
        Dialogue: 0,0:00:03.00,0:00:04.00,Default,,0,0,0,,Shown
        """
        #expect(TextSubtitleConverter.cues(fromASS: script).map(\.text) == ["Shown"])
        #expect(SubtitleTextParser.cues(from: script, format: .ass).map(\.webVTTText) == ["Shown"])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("prismcore-\(UUID()).ass")
        try Data(script.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try #require(SubtitleRenditionSet.loadExternalCues(url)).map(\.text) == ["Shown"])
    }
}

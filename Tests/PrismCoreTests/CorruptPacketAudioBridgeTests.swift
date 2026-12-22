import Testing
import Foundation
import Libavformat
import Libavcodec
import Libavutil
@testable import PrismCore

/// Damage as a scratched rip or a truncated block delivers it, for every suite
/// that needs a decoder to answer `AVERROR_INVALIDDATA`.
enum CorruptMedia {
    static func fixture(_ name: String) throws -> URL {
        let url = Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: nil)
            ?? Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures")
        return try #require(url, "fixture \(name) missing from test bundle")
    }

    /// Turns a demuxed packet into eight bytes no decoder here accepts: no DTS
    /// sync word, an AAC element that is not allocated, an H.264 NAL length
    /// past the packet's end, a wrong VP9 frame marker.
    static func corrupt(_ packet: UnsafeMutablePointer<AVPacket>) {
        guard packet.pointee.size > 8, let data = packet.pointee.data else { return }
        data[0] = 0x7F
        for index in 1..<4 { data[index] = 0xFF }
        packet.pointee.size = 8
    }

    /// A file whose DTS frames lose their sync word from frame `first` on —
    /// same length, same index, every other track untouched.
    static func muteDTS(in media: Data, fromFrame first: Int) -> Data {
        let sync = Data([0x7F, 0xFE, 0x80, 0x01])
        var damaged = media
        var frame = 0
        var from = media.startIndex
        while let hit = media.range(of: sync, in: from..<media.endIndex) {
            if frame >= first { damaged.replaceSubrange(hit, with: Data(count: sync.count)) }
            frame += 1
            from = hit.upperBound
        }
        return damaged
    }

    /// Opens `name` and hands `body` every packet of its best stream of `type`,
    /// or of the stream asked for.
    static func forEachPacket(
        of name: String, type: AVMediaType, stream wanted: Int32 = -1,
        prepare: (UnsafeMutablePointer<AVStream>) throws -> Void,
        _ body: (Int, UnsafeMutablePointer<AVPacket>) throws -> Void
    ) throws {
        var input: UnsafeMutablePointer<AVFormatContext>?
        try FFmpegError.check(avformat_open_input(&input, try fixture(name).path, nil, nil), "avformat_open_input")
        defer { avformat_close_input(&input) }
        let context = try #require(input)
        try FFmpegError.check(avformat_find_stream_info(context, nil), "avformat_find_stream_info")
        let index = av_find_best_stream(context, type, wanted, -1, nil, 0)
        try #require(index >= 0, "\(name) has no such stream")
        try prepare(context.pointee.streams[Int(index)]!)
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        let pkt = try #require(packet)
        var ordinal = 0
        while av_read_frame(context, pkt) >= 0 {
            defer { av_packet_unref(pkt) }
            guard pkt.pointee.stream_index == index else { continue }
            try body(ordinal, pkt)
            ordinal += 1
        }
    }
}

@Suite("Corrupt packets: audio bridge", .serialized)
struct CorruptPacketAudioBridgeTests {

    private struct Outcome {
        var progress: AudioBridgeProgress
        var starts: [Double]
        var endSeconds: Double
    }

    /// Bridges the whole audio track of `name`, corrupting the packets `damaged` names.
    private func bridge(_ name: String, stream: Int32 = -1, damaged: (Int) -> Bool) throws -> Outcome {
        var bridge: AudioBridge?
        defer { bridge?.close() }
        var starts: [Double] = []
        var end = 0.0
        func collect(_ packet: UnsafeMutablePointer<AVPacket>, tick: Double) {
            starts.append(Double(packet.pointee.pts) * tick)
            end = max(end, Double(packet.pointee.pts + packet.pointee.duration) * tick)
        }
        try CorruptMedia.forEachPacket(of: name, type: AVMEDIA_TYPE_AUDIO, stream: stream, prepare: { stream in
            bridge = try AudioBridge(
                codecpar: stream.pointee.codecpar, timeBase: stream.pointee.time_base, globalHeader: true
            )
        }) { ordinal, packet in
            let live = try #require(bridge)
            if damaged(ordinal) { CorruptMedia.corrupt(packet) }
            try live.feed(packet) { collect($0, tick: av_q2d(live.timeBase)) }
        }
        let live = try #require(bridge)
        try live.flush { collect($0, tick: av_q2d(live.timeBase)) }
        return Outcome(progress: live.progress, starts: starts, endSeconds: end)
    }

    @Test("A corrupt packet is skipped and counted, and the audio after it still arrives, at its own time",
          arguments: ["h264_dts.mkv", "h264_aac.mkv"])
    func corruptPacketIsSkipped(name: String) throws {
        let clean = try bridge(name) { _ in false }
        #expect(clean.progress.corruptPackets == 0)

        // Thirty single losses, each far below the clock's 100 ms gap
        // tolerance: absorbed instead of re-anchored they would add up to
        // over 300 ms of audio playing early at the end.
        let damaged = try bridge(name) { $0 % 10 == 5 && $0 < 300 }
        #expect(damaged.progress.corruptPackets == 30)
        #expect(damaged.progress.inputPackets == clean.progress.inputPackets)
        #expect(damaged.progress.decodedFrames < clean.progress.decodedFrames)
        #expect(damaged.progress.decodedFrames >= clean.progress.decodedFrames - 60)
        #expect(damaged.starts == damaged.starts.sorted(), "monotonic")
        #expect(abs(damaged.endSeconds - clean.endSeconds) < 0.05,
                "ends at \(damaged.endSeconds) s, undamaged at \(clean.endSeconds) s")
    }

    @Test("Only an unbroken run past the limit gives the track up")
    func runIsBounded() throws {
        var run = CorruptPacketRun(label: "test", limit: 3)
        let invalid = swift_AVERROR_INVALIDDATA()
        for _ in 0..<5 {
            for _ in 0..<3 { try run.skip(invalid, "decode") }
            run.endRun()
        }
        #expect(run.total == 15)
        for _ in 0..<3 { try run.skip(invalid, "decode") }
        #expect(throws: FFmpegError.self) { try run.skip(invalid, "decode") }
        // Anything but a verdict on the bytes is not a corrupt packet at all.
        var fresh = CorruptPacketRun(label: "test", limit: 3)
        #expect(throws: FFmpegError.self) { try fresh.skip(swift_AVERROR(ENOMEM), "decode") }
        #expect(fresh.total == 0)
        // FFERRTAG('I','N','D','A'), as libavutil itself prints it.
        #expect(FFmpegError(code: invalid, operation: "").message == "Invalid data found when processing input")
    }

    @Test("A bridge fed nothing but corrupt packets throws past its limit instead of skipping for ever")
    func endlessCorruptionThrows() throws {
        var fed = 0
        #expect(throws: FFmpegError.self) {
            _ = try bridge("h264_ac3_dts_20s.mkv", stream: 2) { _ in fed += 1; return true }
        }
        #expect(fed == AudioBridge.corruptPacketLimit + 1)
    }
}

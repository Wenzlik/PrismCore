import Testing
import Foundation
import CoreMedia
import Libavcodec
import Libavformat
import Libavutil
@testable import PrismCore

@Suite("Corrupt packets: software decoders", .serialized)
struct CorruptPacketSoftwareDecoderTests {

    private struct Outcome {
        var starts: [Double] = []
        var end = 0.0
        var fed = 0
        var total = 0
        var consecutive = 0

        mutating func collect(_ buffer: CMSampleBuffer) {
            let start = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(buffer))
            let duration = CMTimeGetSeconds(CMSampleBufferGetDuration(buffer))
            starts.append(start)
            end = max(end, start + (duration.isFinite ? duration : 0))
        }
    }

    private func makeVideoDecoder(
        _ stream: UnsafeMutablePointer<AVStream>, hardware: Bool
    ) throws -> SoftwareVideoDecoder {
        try SoftwareVideoDecoder(
            codecpar: stream.pointee.codecpar, timeBase: stream.pointee.time_base,
            averageFrameRate: stream.pointee.avg_frame_rate, allowHardware: hardware
        )
    }

    private func decodeVideo(
        _ name: String, into outcome: inout Outcome, damaged: (Int) -> Bool
    ) throws {
        var made: SoftwareVideoDecoder?
        defer { made?.close() }
        try CorruptMedia.forEachPacket(of: name, type: AVMEDIA_TYPE_VIDEO, prepare: {
            made = try makeVideoDecoder($0, hardware: false)
        }) { ordinal, packet in
            let decoder = try #require(made)
            if damaged(ordinal) { CorruptMedia.corrupt(packet) }
            outcome.fed += 1
            try decoder.decode(packet) { outcome.collect($0) }
        }
        let decoder = try #require(made)
        // One at a time, the way the pipeline drains.
        while try decoder.receiveOneAtEOF(emit: { outcome.collect($0) }) {}
        outcome.total = decoder.corruption.total
        outcome.consecutive = decoder.corruption.consecutive
    }

    private func decodeAudio(
        _ name: String, stream: Int32 = -1, into outcome: inout Outcome, damaged: (Int) -> Bool
    ) throws {
        var made: SoftwareAudioDecoder?
        defer { made?.close() }
        try CorruptMedia.forEachPacket(of: name, type: AVMEDIA_TYPE_AUDIO, stream: stream, prepare: {
            made = try SoftwareAudioDecoder(codecpar: $0.pointee.codecpar, timeBase: $0.pointee.time_base)
        }) { ordinal, packet in
            let decoder = try #require(made)
            if damaged(ordinal) { CorruptMedia.corrupt(packet) }
            outcome.fed += 1
            try decoder.decode(packet) { outcome.collect($0) }
        }
        let decoder = try #require(made)
        try decoder.decode(nil) { outcome.collect($0) }
        outcome.total = decoder.corruption.total
        outcome.consecutive = decoder.corruption.consecutive
    }

    // MARK: Video

    @Test("Corrupt video packets are skipped and the picture after them still arrives")
    func corruptVideoPacketsAreSkipped() throws {
        var clean = Outcome()
        try decodeVideo("h264_aac_30s.mkv", into: &clean) { _ in false }
        #expect(clean.total == 0)

        var damaged = Outcome()
        try decodeVideo("h264_aac_30s.mkv", into: &damaged) { (20..<23).contains($0) }
        #expect(damaged.total == 3)
        #expect(damaged.consecutive == 0, "a decoded frame ends the run")
        // Keyframes every 2 s: from the next one on nothing is missing.
        #expect(damaged.starts.filter { $0 >= 2 } == clean.starts.filter { $0 >= 2 })
    }

    @Test("Video corruption is bounded in a row, not in total")
    func videoLimitCountsRuns() throws {
        let limit = SoftwareVideoDecoder.corruptPacketLimit
        // Two runs of 200, 120 good packets (two keyframes) between them.
        var runs = Outcome()
        try decodeVideo("h264_aac_30s.mkv", into: &runs) { (100..<300).contains($0) || (420..<620).contains($0) }
        #expect(runs.total > limit)

        var endless = Outcome()
        #expect(throws: FFmpegError.self) {
            try decodeVideo("h264_aac_30s.mkv", into: &endless) { _ in true }
        }
        #expect(endless.starts.isEmpty)
        #expect(endless.fed > limit && endless.fed < 720, "gave up at the limit, not at the end")
    }

    /// Judged directly, because whether VideoToolbox takes the fixture is up to
    /// the machine. Without the hardware route the same calls end in a throw.
    @Test("Corrupt packets keep the hardware route; a run past the limit, or a real failure, costs it")
    func hardwareSurvivesCorruptPackets() throws {
        struct Done: Error {}
        let invalid = swift_AVERROR_INVALIDDATA()
        do {
            try CorruptMedia.forEachPacket(of: "h264_aac.mkv", type: AVMEDIA_TYPE_VIDEO, prepare: { stream in
                let decoder = try makeVideoDecoder(stream, hardware: true)
                defer { decoder.close() }
                let onHardware = decoder.route == .videoToolboxZeroCopy
                for _ in 0..<SoftwareVideoDecoder.corruptPacketLimit {
                    #expect(try decoder.continues(after: invalid, "decode"))
                }
                #expect((decoder.route == .videoToolboxZeroCopy) == onHardware)
                if onHardware {
                    #expect(try !decoder.continues(after: invalid, "decode"), "the decoder was replaced")
                    #expect(decoder.route == .softwareCopy)
                    #expect(decoder.corruption.consecutive == 0, "the CPU decoder starts its own run")
                    #expect(try decoder.continues(after: invalid, "decode"))
                }

                let failing = try makeVideoDecoder(stream, hardware: true)
                defer { failing.close() }
                if failing.route == .videoToolboxZeroCopy {
                    #expect(try !failing.continues(after: swift_AVERROR(EIO), "decode"))
                    #expect(failing.route == .softwareCopy)
                }
                // Nothing left to fall back to.
                #expect(throws: FFmpegError.self) { try failing.continues(after: swift_AVERROR(EIO), "decode") }
                throw Done()
            }) { _, _ in }
        } catch is Done {}
    }

    // MARK: Audio

    @Test("Corrupt audio packets are skipped and the audio after them keeps its own time",
          arguments: ["h264_dts.mkv", "h264_aac.mkv"])
    func corruptAudioPacketsAreSkipped(name: String) throws {
        var clean = Outcome()
        try decodeAudio(name, into: &clean) { _ in false }
        #expect(clean.total == 0)

        // Single losses, each below the clock's 100 ms tolerance: absorbed,
        // they would add up to over 300 ms of audio playing early.
        var damaged = Outcome()
        try decodeAudio(name, into: &damaged) { $0 % 10 == 5 && $0 < 300 }
        #expect(damaged.total == 30)
        #expect(damaged.consecutive == 0)
        #expect(damaged.starts.count < clean.starts.count)
        #expect(abs(damaged.end - clean.end) < 0.05, "ends at \(damaged.end) s, undamaged at \(clean.end) s")
    }

    @Test("An audio track of nothing but corrupt packets ends at the limit")
    func endlessAudioCorruptionThrows() throws {
        var outcome = Outcome()
        #expect(throws: FFmpegError.self) {
            try decodeAudio("h264_ac3_dts_20s.mkv", stream: 2, into: &outcome) { _ in true }
        }
        #expect(outcome.fed == AudioBridge.corruptPacketLimit + 1)
    }

    @Test("A known gap re-anchors the audio clock even below its tolerance")
    func clockHonoursAnnouncedGaps() {
        var clock = AudioClock(sampleRate: 48_000)
        let first = clock.timestamp(forSourceSample: 0, sampleCount: 1_024)
        clock.commit()
        clock.expectGap()
        let afterLoss = clock.timestamp(forSourceSample: 2_048, sampleCount: 1_024)
        clock.commit()
        // Unannounced, the same distance is container rounding and absorbed.
        let absorbed = clock.timestamp(forSourceSample: 4_096, sampleCount: 1_024)
        #expect(first == 0)
        #expect(afterLoss == 2_048)
        #expect(absorbed == 3_072)
    }
}

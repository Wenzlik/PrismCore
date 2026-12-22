import Testing
import Foundation
import CoreMedia
import Libavcodec
import Libavformat
@testable import PrismCore

/// Renderers and a clock that keep up with the feed instantly: every sample is
/// taken, and the clock reads the newest frame. The film runs through as fast
/// as it decodes, so what is left to time is the recovery itself.
///
/// Safety: every member is behind `lock`; the pipeline calls from its feed
/// queue and the test reads from its own thread.
private final class Playout: @unchecked Sendable {
    private let lock = NSLock()
    private var video: [CMTime] = []
    private var audio: [CMTime] = []
    private var clock: CMTime = .zero
    private var storedRate: Float = 0
    /// How many frames had been taken at each flush.
    private var flushes: [Int] = []

    var videoStarts: [Double] { lock.withLock { video.map(CMTimeGetSeconds) } }
    var audioStarts: [Double] { lock.withLock { audio.map(CMTimeGetSeconds) } }
    var framesAtFlush: [Int] { lock.withLock { flushes } }
    var now: CMTime { lock.withLock { clock } }
    var rate: Float { lock.withLock { storedRate } }

    func takeVideo(_ start: CMTime) {
        lock.withLock {
            video.append(start)
            clock = max(clock, start)
        }
    }

    func takeAudio(_ start: CMTime) { lock.withLock { audio.append(start) } }
    func noteFlush() { lock.withLock { flushes.append(video.count) } }

    func set(rate: Float, time: CMTime) {
        lock.withLock {
            storedRate = rate
            clock = time
        }
    }
}

private final class PlayoutVideoSink: VideoSampleSink {
    let playout: Playout
    init(_ playout: Playout) { self.playout = playout }
    var isReadyForMoreSamples: Bool { true }
    func enqueue(_ sampleBuffer: CMSampleBuffer) {
        playout.takeVideo(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
    }
    func requestSamples(on queue: DispatchQueue, using block: @escaping @Sendable () -> Void) {}
    func stopRequestingSamples() {}
    func flush(removingDisplayedImage: Bool) { playout.noteFlush() }
}

private final class PlayoutAudioSink: AudioSampleSink {
    let playout: Playout
    init(_ playout: Playout) { self.playout = playout }
    var isReadyForMoreSamples: Bool { true }
    func enqueue(_ sampleBuffer: CMSampleBuffer) {
        playout.takeAudio(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
    }
    func requestSamples(on queue: DispatchQueue, using block: @escaping @Sendable () -> Void) {}
    func stopRequestingSamples() {}
    func flush() {}
}

private final class PlayoutTimeline: RenderTimeline {
    let playout: Playout
    init(_ playout: Playout) { self.playout = playout }
    var currentTime: CMTime { playout.now }
    var rate: Float { playout.rate }
    func setRate(_ rate: Float, time: CMTime) { playout.set(rate: rate, time: time) }
    func attach(_ sink: SampleBufferSink) {}
    func detach(_ sink: SampleBufferSink) {}
    func observeBoundary(_ time: CMTime, on queue: DispatchQueue, handler: @escaping @Sendable () -> Void) -> Any? {
        queue.async(execute: handler)
        return 0
    }
    func cancelBoundaryObserver(_ token: Any) {}
}

/// What the pipeline does when the demuxer, rather than a decoder, fails.
/// The 30 s fixture has a keyframe every 2 s and ~42 KB/s, so byte 900 000 is
/// about 21 s in.
@Suite("Software source recovery", .serialized)
struct SoftwareSourceRecoveryTests {

    private typealias Read = (UnsafeMutablePointer<AVFormatContext>, UnsafeMutablePointer<AVPacket>) -> Int32

    private func makePipeline(read: Read? = nil) -> (SoftwarePlaybackPipeline, Playout) {
        let playout = Playout()
        let pipeline = SoftwarePlaybackPipeline(
            videoSink: PlayoutVideoSink(playout), audioSink: PlayoutAudioSink(playout),
            timeline: PlayoutTimeline(playout), allowHardwareDecode: false,
            demuxRead: read ?? { av_read_frame($0, $1) }
        )
        return (pipeline, playout)
    }

    private func flaky(
        _ behaviours: [FlakyInputFactory.Behaviour], otherwise: FlakyInputFactory.Behaviour = .healthy
    ) throws -> FlakyInputFactory {
        FlakyInputFactory(
            media: try Data(contentsOf: try CorruptMedia.fixture("h264_aac_30s.mkv")),
            behaviours: behaviours, otherwise: otherwise
        )
    }

    private func load(_ pipeline: SoftwarePlaybackPipeline, from factory: FlakyInputFactory) throws {
        try pipeline.load(probed: SourceProbe.open(
            url: URL(string: "prismcore-test://software.mkv")!, input: factory.make
        ))
    }

    private func wait(_ what: Comment, timeout: Double = 20, until condition: () -> Bool) throws {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while !condition() {
            try #require(Date() < deadline, what)
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    private func waitForEnd(_ pipeline: SoftwarePlaybackPipeline) throws {
        try wait("playback neither ended nor failed") { pipeline.state == .ended || pipeline.state == .failed }
    }

    /// The film, undamaged.
    private func reference() throws -> Playout {
        let (pipeline, playout) = makePipeline()
        try pipeline.load(url: try CorruptMedia.fixture("h264_aac_30s.mkv"))
        defer { pipeline.stop() }
        try waitForEnd(pipeline)
        #expect(pipeline.state == .ended)
        return playout
    }

    @Test("A read that fails re-opens the source and plays on where it broke off")
    func failedReadIsRecovered() throws {
        let whole = try reference().videoStarts
        let factory = try flaky([.fail(at: 900_000)])
        let (pipeline, playout) = makePipeline()
        try load(pipeline, from: factory)
        defer { pipeline.stop() }
        pipeline.play()
        try waitForEnd(pipeline)

        #expect(pipeline.state == .ended)
        #expect(pipeline.failureError == nil)
        #expect(factory.made == 2)
        #expect(factory.liveWhenMade == [0, 0], "the failed input is released before the next is asked for")
        #expect(Set(playout.videoStarts) == Set(whole), "no frame is lost over the re-open")
        let resumed = try #require(playout.framesAtFlush.first)
        try #require(resumed > 0 && resumed < playout.videoStarts.count)
        #expect(playout.videoStarts[resumed] > 15, "resumed at the playhead, not at the head of the film")
        #expect(playout.videoStarts.count - whole.count <= 2, "and shows at most the held frame again")
    }

    @Test("Bytes that fail on every open end playback after one re-open, with the original error")
    func deterministicFailureIsGivenUp() throws {
        let factory = try flaky([], otherwise: .fail(at: 900_000))
        let (pipeline, _) = makePipeline()
        try load(pipeline, from: factory)
        defer { pipeline.stop() }
        try waitForEnd(pipeline)
        #expect(pipeline.state == .failed)
        #expect(pipeline.failureError != nil)
        #expect(factory.made == 2)
    }

    @Test("A seek made while the source is away is where playback resumes")
    func seekDuringBackoffIsHonoured() throws {
        let factory = try flaky([.fail(at: 900_000)])
        let (pipeline, playout) = makePipeline()
        try load(pipeline, from: factory)
        defer { pipeline.stop() }
        try wait("the read never failed") { factory.failures >= 1 }
        pipeline.seek(to: CMTime(value: 4, timescale: 1))
        try waitForEnd(pipeline)
        #expect(pipeline.state == .ended)
        let resumed = try #require(playout.framesAtFlush.first)
        try #require(resumed < playout.videoStarts.count)
        #expect(abs(playout.videoStarts[resumed] - 4) < 0.1)
    }

    @Test("stop() during the backoff returns at once and nothing is re-opened after it")
    func stopDuringBackoff() throws {
        let factory = try flaky([.fail(at: 900_000)])
        let (pipeline, _) = makePipeline()
        try load(pipeline, from: factory)
        try wait("the read never failed") { factory.failures >= 1 }
        let started = ContinuousClock.now
        pipeline.stop()
        #expect(ContinuousClock.now - started < .milliseconds(700), "stop() waited for the backoff")
        #expect(pipeline.state == .idle)
        #expect(pipeline.failureError == nil)
        Thread.sleep(forTimeInterval: 1.3)
        #expect(factory.made == 1)
    }

    @Test("stop() interrupts a re-open that is stuck in its first read")
    func stopDuringReopen() throws {
        let factory = try flaky([.fail(at: 900_000), .park])
        let (pipeline, _) = makePipeline()
        try load(pipeline, from: factory)
        try wait("the re-open never started") { factory.parked }
        let started = ContinuousClock.now
        pipeline.stop()
        #expect(ContinuousClock.now - started < .seconds(3), "the open budget is 10 s")
        #expect(pipeline.state == .idle)
        #expect(pipeline.failureError == nil)
        #expect(factory.made == 2)
    }

    @Test("Data the demuxer refuses is read past, without a re-open")
    func refusedReadsAreSkipped() throws {
        let whole = try reference()
        var calls = 0
        let (pipeline, playout) = makePipeline { input, packet in
            calls += 1
            return calls % 50 == 0 ? swift_AVERROR_INVALIDDATA() : av_read_frame(input, packet)
        }
        try pipeline.load(url: try CorruptMedia.fixture("h264_aac_30s.mkv"))
        defer { pipeline.stop() }
        try waitForEnd(pipeline)
        #expect(pipeline.state == .ended)
        #expect(playout.framesAtFlush.isEmpty)
        #expect(playout.videoStarts == whole.videoStarts)
        #expect(playout.audioStarts == whole.audioStarts)
    }

    @Test("A demuxer that refuses everything from some point on ends playback instead of spinning")
    func endlessRefusalEnds() throws {
        var calls = 0
        let (pipeline, _) = makePipeline { input, packet in
            calls += 1
            return calls > 300 ? swift_AVERROR_INVALIDDATA() : av_read_frame(input, packet)
        }
        try pipeline.load(url: try CorruptMedia.fixture("h264_aac_30s.mkv"))
        defer { pipeline.stop() }
        try waitForEnd(pipeline)
        #expect(pipeline.state == .failed)
        #expect((pipeline.failureError as? FFmpegError)?.code == swift_AVERROR_INVALIDDATA())
    }

    @Test("A corrupt audio tail costs the sound, not the film")
    func corruptAudioKeepsThePicture() throws {
        let media = try Data(contentsOf: try CorruptMedia.fixture("h264_dts.mkv"))
        let damaged = FileManager.default.temporaryDirectory
            .appendingPathComponent("corrupt-dts-\(UUID().uuidString).mkv")
        try CorruptMedia.muteDTS(in: media, fromFrame: 100).write(to: damaged)
        defer { try? FileManager.default.removeItem(at: damaged) }

        let (pipeline, playout) = makePipeline()
        try pipeline.load(url: damaged)
        defer { pipeline.stop() }
        try waitForEnd(pipeline)
        #expect(pipeline.state == .ended)
        #expect(playout.videoStarts.count == 192)
        #expect(!playout.audioStarts.isEmpty && playout.audioStarts.count <= 101)
    }
}

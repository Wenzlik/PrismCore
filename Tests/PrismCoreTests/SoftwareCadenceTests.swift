import Testing
import Foundation
import CoreMedia
import Libavcodec
import Libavformat
import Libavutil
@testable import PrismCore

/// The software path's timestamps: standard-rate video on its exact frame grid,
/// deinterlaced video at its real speed, and the rate measured for a source that
/// states none.
@Suite("Software frame cadence", .serialized)
struct SoftwareCadenceTests {

    private static let ntsc24 = AVRational(num: 24000, den: 1001)
    private static let ntsc30 = AVRational(num: 30000, den: 1001)

    private func fixture(_ name: String) throws -> URL {
        let url = Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: nil)
            ?? Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures")
        return try #require(url, "fixture \(name) missing from test bundle")
    }

    private func withVideoStream<T>(
        of name: String,
        _ body: (UnsafeMutablePointer<AVFormatContext>, UnsafeMutablePointer<AVStream>) throws -> T
    ) throws -> T {
        var input: UnsafeMutablePointer<AVFormatContext>?
        try FFmpegError.check(avformat_open_input(&input, try fixture(name).path, nil, nil), "avformat_open_input")
        defer { avformat_close_input(&input) }
        let context = try #require(input)
        try FFmpegError.check(avformat_find_stream_info(context, nil), "avformat_find_stream_info")
        let index = av_find_best_stream(context, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        try #require(index >= 0)
        return try body(context, try #require(context.pointee.streams[Int(index)]))
    }

    /// Decode the whole video stream on the CPU. `frameRate` relabels it, and
    /// `retime` rewrites each packet's PTS, so one fixture can stand in for a
    /// rate there is no fixture of.
    private func decode(
        _ name: String, deinterlace: Bool, frameRate: AVRational? = nil,
        retime: ((Int64) -> Int64)? = nil
    ) throws -> [CMSampleBuffer] {
        try withVideoStream(of: name) { context, stream in
            let decoder = try SoftwareVideoDecoder(
                codecpar: stream.pointee.codecpar,
                timeBase: stream.pointee.time_base,
                averageFrameRate: frameRate ?? stream.pointee.avg_frame_rate,
                startTime: stream.pointee.start_time,
                allowHardware: false,
                deinterlace: deinterlace
            )
            defer { decoder.close() }
            var packetRef = av_packet_alloc()
            defer { av_packet_free(&packetRef) }
            let packet = try #require(packetRef)
            var frames: [CMSampleBuffer] = []
            while av_read_frame(context, packet) >= 0 {
                defer { av_packet_unref(packet) }
                guard packet.pointee.stream_index == stream.pointee.index else { continue }
                if let retime {
                    packet.pointee.pts = retime(packet.pointee.pts)
                    packet.pointee.dts = swift_AV_NOPTS_VALUE()
                }
                try decoder.decode(packet) { frames.append($0) }
            }
            try decoder.decode(nil) { frames.append($0) }
            return frames
        }
    }

    private func presentationTimes(_ frames: [CMSampleBuffer]) -> [CMTime] {
        frames.map(CMSampleBufferGetPresentationTimeStamp)
    }

    @Test("23.976 fps Matroska decodes to exact 1001/24000 frames, not 41/42 ms steps")
    func progressiveIsOnTheGrid() throws {
        let frames = try decode("grid_23976_bframes.mkv", deinterlace: false)
        #expect(frames.count >= 287)
        for (n, frame) in frames.enumerated() {
            let pts = CMSampleBufferGetPresentationTimeStamp(frame)
            #expect(pts == CMTime(value: Int64(n) * 1001, timescale: 24000), "frame \(n) at \(pts.seconds)")
            #expect(CMSampleBufferGetDuration(frame) == CMTime(value: 1001, timescale: 24000))
        }
    }

    @Test("A stream of no standard rate keeps its own timestamps")
    func nonStandardRateIsUntouched() throws {
        let frames = try decode(
            "grid_23976_bframes.mkv", deinterlace: false, frameRate: AVRational(num: 2350, den: 100)
        )
        let milliseconds = presentationTimes(frames).prefix(4).map { CMTimeConvertScale($0, timescale: 1000, method: .default).value }
        #expect(milliseconds == [0, 42, 83, 125])
        #expect(frames.allSatisfy { CMSampleBufferGetPresentationTimeStamp($0).timescale == 1000 })
    }

    /// The filter stamps its output in half ticks. Read as whole ones, three
    /// seconds of picture took six.
    @Test("Deinterlaced 25i plays at its own speed, on the 50p grid")
    func deinterlaced25() throws {
        let frames = try decode("h264_interlaced.mkv", deinterlace: true)
        #expect(frames.count > 120)
        for (n, frame) in frames.enumerated() {
            let pts = CMSampleBufferGetPresentationTimeStamp(frame)
            #expect(pts == CMTime(value: Int64(n), timescale: 50), "field \(n) at \(pts.seconds)")
            #expect(CMSampleBufferGetDuration(frame) == CMTime(value: 1, timescale: 50))
        }
    }

    @Test("Deinterlaced 29.97i in milliseconds lands on the 59.94p grid")
    func deinterlaced2997() throws {
        let frames = try decode(
            "h264_interlaced.mkv", deinterlace: true, frameRate: Self.ntsc30,
            retime: { Int64((Double($0 / 40) * 1001 / 30).rounded()) }
        )
        #expect(frames.count > 120)
        // The very last field's time is the filter's extrapolation past the end.
        for (n, frame) in frames.dropLast().enumerated() {
            let pts = CMSampleBufferGetPresentationTimeStamp(frame)
            #expect(pts == CMTime(value: Int64(n) * 1001, timescale: 60000), "field \(n) at \(pts.seconds)")
        }
    }

    @Test("Progressive film in interlaced carriage gets no grid, and keeps its real time through the filter")
    func deinterlacedFilmHasNoGrid() throws {
        let source = presentationTimes(try decode(
            "h264_flagged_progressive.mkv", deinterlace: false, frameRate: AVRational(num: 0, den: 1)
        ))
        let filtered = presentationTimes(try decode("h264_flagged_progressive.mkv", deinterlace: true))
        #expect(!source.isEmpty && filtered == source)
    }

    @Test("A seek to a frame's container time lands on that frame, though the grid stamps it earlier")
    func seekToContainerTime() throws {
        let video = RecordingVideoSink()
        let timeline = RecordingTimeline()
        let pipeline = SoftwarePlaybackPipeline(
            videoSink: video, audioSink: RecordingAudioSink(), timeline: timeline, allowHardwareDecode: false
        )
        try pipeline.load(url: try fixture("grid_23976_bframes.mkv"))
        defer { pipeline.stop() }
        // Frame 97 is at 4045.7 ms, which Matroska writes as 4046.
        pipeline.seek(to: CMTime(value: 4046, timescale: 1000))
        pipeline.waitForFeedQueue()
        let first = try #require(video.enqueued.first)
        #expect(CMSampleBufferGetPresentationTimeStamp(first) == CMTime(value: 97 * 1001, timescale: 24000))
        #expect(timeline.currentTime == CMSampleBufferGetPresentationTimeStamp(first))
    }

    /// A 1/100 time base writes frame 3 (125 ms) as 130 ms. With a fixed 1 ms
    /// allowance the seek threw that frame away and showed the next one.
    @Test("A seek allows for half a source tick, however coarse the time base", arguments: [false, true])
    func seekToContainerTimeInCoarseTimeBase(startingThere: Bool) throws {
        let video = RecordingVideoSink()
        let timeline = RecordingTimeline()
        let pipeline = SoftwarePlaybackPipeline(
            videoSink: video, audioSink: RecordingAudioSink(), timeline: timeline, allowHardwareDecode: false
        )
        let target = CMTime(value: 130, timescale: 1000)
        let source = try fixture("h264_24fps_timebase100.mp4")
        try pipeline.load(url: source, startAt: startingThere ? target : nil)
        defer { pipeline.stop() }
        if !startingThere { pipeline.seek(to: target) }
        pipeline.waitForFeedQueue()
        #expect(timeline.currentTime == CMTime(value: 125, timescale: 1000))
        #expect(presentationTimes(video.enqueued).first == CMTime(value: 125, timescale: 1000))
    }

    @Test("The seek margin is half a stream tick on a grid, deinterlaced or not, and next to nothing without one")
    func seekMargin() throws {
        try withVideoStream(of: "h264_interlaced.mkv") { _, stream in
            func margin(_ den: Int32, _ rate: AVRational, deinterlace: Bool) throws -> CMTime {
                let decoder = try SoftwareVideoDecoder(
                    codecpar: stream.pointee.codecpar, timeBase: AVRational(num: 1, den: den),
                    averageFrameRate: rate, allowHardware: false, deinterlace: deinterlace
                )
                defer { decoder.close() }
                return decoder.seekMargin
            }
            let microsecond = CMTime(value: 1, timescale: 1_000_000)
            let pal = AVRational(num: 25, den: 1)
            for deinterlace in [false, true] {
                // `try` stays outside `#expect`: a closure whose only `try` is
                // inside a macro argument is not inferred as throwing.
                let coarse = try margin(100, pal, deinterlace: deinterlace)
                let fine = try margin(1000, pal, deinterlace: deinterlace)
                let gridless = try margin(100, AVRational(num: 2350, den: 100), deinterlace: deinterlace)
                #expect(coarse == CMTime(value: 5, timescale: 1000) + microsecond)
                #expect(fine == CMTime(value: 1, timescale: 2000) + microsecond)
                #expect(gridless == microsecond)
            }
        }
    }

    /// The measurement reads packets from the context a session adopts, and the
    /// session's caption scout reads from it next. On a clip shorter than the
    /// measurement that left the scout nothing, and CC1 was gone for good.
    @Test("Measuring a frame rate does not cost a short clip its captions")
    func measuringKeepsCaptions() async throws {
        let source = try fixture("hevc_captioned.mkv")
        let opened = try SourceProbe.open(url: source)
        #expect(!opened.info.needsRewindBeforeCaptionScout, "nothing was scanned")
        let context = try #require(opened.consumeContext())
        let video = try #require(opened.info.video)
        let stream = try #require(context.pointee.streams[video.streamIndex])
        stream.pointee.avg_frame_rate = AVRational(num: 0, den: 1)
        stream.pointee.r_frame_rate = AVRational(num: 0, den: 1)
        let info = SourceProbe.describe(input: context, verifyingInterlace: true)
        #expect(info.needsRewindBeforeCaptionScout)
        #expect(info.with(hdr10Plus: nil).needsRewindBeforeCaptionScout, "lost when a scan's finding is attached")

        // The worst case, a rate that never settles: read on to EOF.
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        while av_read_frame(context, packet) >= 0 { av_packet_unref(packet) }

        let probed = ProbedSource(
            info: info, url: source, httpHeaders: [:], context: context,
            interruptGuard: opened.interruptGuard, timing: opened.timing
        )
        let session = try PrismCoreSession(
            url: source, display: DisplayCapabilities(isHDRReady: true, isDolbyVisionCapable: false), probed: probed
        )
        let playlist = try await session.start()
        let master = try String(contentsOf: playlist, encoding: .utf8)
        await session.stop()
        #expect(master.contains("TYPE=SUBTITLES"), "\(master)")
    }

    @Test("The loaded pipeline names the rate it puts out")
    func pipelineDisplayCriteria() throws {
        let display = DisplayCapabilities(isHDRReady: false, isDolbyVisionCapable: false)
        for (name, rate) in [("h264_interlaced.mkv", Float(50)), ("h264_aac.mkv", 24)] {
            let pipeline = SoftwarePlaybackPipeline(
                videoSink: RecordingVideoSink(), audioSink: RecordingAudioSink(),
                timeline: RecordingTimeline(), allowHardwareDecode: false
            )
            #expect(pipeline.displayCriteria(for: display) == nil)
            try pipeline.load(url: try fixture(name))
            defer { pipeline.stop() }
            #expect(pipeline.displayCriteria(for: display) == DisplayCriteriaChoice(target: .sdr, refreshRate: rate))
        }
    }

    @Test("A stream with neither frame rate is measured by the probe, and only by the probe")
    func missingRateIsMeasured() throws {
        try withVideoStream(of: "grid_23976_bframes.mkv") { context, stream in
            stream.pointee.avg_frame_rate = AVRational(num: 0, den: 1)
            stream.pointee.r_frame_rate = AVRational(num: 0, den: 1)

            // The remuxer's describe must not read packets, so it cannot know.
            let unread = try #require(SourceProbe.describe(input: context).video)
            #expect(unread.frameRate == nil && unread.frameRateSource == .unknown)

            let probed = try #require(SourceProbe.describe(input: context, verifyingInterlace: true).video)
            #expect(probed.frameRate == 24000.0 / 1001)
            #expect(probed.frameRateSource == .averageFrameRate)
            // It travels with the context, so the grid has it too.
            #expect(av_cmp_q(stream.pointee.avg_frame_rate, Self.ntsc24) == 0)
            #expect(FrameGrid(stream: stream)?.ticksPerFrame == 1001)
        }
    }
}

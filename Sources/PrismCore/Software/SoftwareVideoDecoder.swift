import Foundation
import CoreMedia
import CoreVideo
import Libavcodec
import Libavfilter
import Libavformat
import Libavutil

/// One video elementary stream, decoded with libavcodec into `CMSampleBuffer`s
/// carrying `CVPixelBuffer`s — the input `AVSampleBufferDisplayLayer` takes.
///
/// This is phase 7's reason to exist: VP9/VP8, MPEG-2, MPEG-4 ASP, VC-1 and
/// interlaced H.264 cannot ride AVPlayer's HLS-fMP4 pipeline (AVPlayer parses
/// `vp09` in a CODECS attribute and simply stops fetching; the legacy codecs
/// aren't in Apple's HLS authoring spec at all), so PrismCore has to render
/// them itself.
///
/// **Where the pixels come from, in order of preference:**
///
/// 1. **VideoToolbox hwaccel — zero copy.** MPVKit's FFmpeg is built with the
///    `videotoolbox` hwaccel for vp9/mpeg2video/mpeg4/h264/hevc (see
///    `SoftwareDecoderAvailability`). Selecting `AV_PIX_FMT_VIDEOTOOLBOX` in
///    `get_format` makes VideoToolbox do the decode and hand back frames whose
///    `data[3]` *is* a `CVPixelBuffer` — NV12 (or P010 for 10-bit) allocated by
///    VideoToolbox, IOSurface-backed, ready for the layer. We retain it and
///    touch no pixels. Note what this means for the phase's own name: VP9 on
///    this path is hardware-decoded, it is only *routed* as "software" because
///    AVPlayer won't take the container.
/// 2. **CPU decode + `PixelBufferTransfer`.** For codecs with no hwaccel (VC-1,
///    VP8, AV1 via libdav1d) or when hardware open/decode fails, libavcodec
///    decodes to planar YUV and one conversion copy per frame lands it in a
///    pooled `CVPixelBuffer`. See that type for why the copy is unavoidable
///    there and what the zero-copy variant would cost.
///
/// The hardware attempt is *provisional*: `avcodec_open2` succeeding proves
/// nothing about a particular clip (VideoToolbox rejects unsupported profiles,
/// odd dimensions, and some 4:2:2 sources only when the first frame arrives).
/// So a hardware failure inside the decode loop reopens the codec on the CPU
/// path and replays from the next keyframe rather than failing the session —
/// falling back is the whole point of having two paths.
///
/// Timestamps are the stream's own, rescaled to `CMTime` on the stream time
/// base: the pipeline's synchronizer is the master clock and both renderers
/// must be on one timeline, so a zero-based video axis is not an option. A
/// stream of a standard rate is stamped on that rate's exact frame grid
/// (`FrameGrid`), as the remux path does: Matroska's 41/42 ms steps would
/// otherwise reach the display layer as uneven frames. The grid never moves a
/// frame by more than half a source tick, so the clock and audio are unaffected.
final class SoftwareVideoDecoder {

    enum Failure: Error, CustomStringConvertible {
        case decoderUnavailable(String)
        case allocationFailed(String)
        case formatDescriptionFailed(OSStatus)
        case sampleBufferCreationFailed(OSStatus)

        var description: String {
            switch self {
            case .decoderUnavailable(let name):
                return "FFmpeg build has no decoder for \(name)"
            case .allocationFailed(let what):
                return "\(what) allocation failed"
            case .formatDescriptionFailed(let status):
                return "CMVideoFormatDescriptionCreateForImageBuffer failed (\(status))"
            case .sampleBufferCreationFailed(let status):
                return "CMSampleBufferCreateReadyWithImageBuffer failed (\(status))"
            }
        }
    }

    /// How the frames reaching `emit` were produced. Diagnostics, and the
    /// answer to "is this clip actually costing us CPU".
    enum PixelRoute: String, Equatable {
        /// VideoToolbox allocated the `CVPixelBuffer`; no pixel was copied.
        case videoToolboxZeroCopy
        /// libavcodec decoded on the CPU; one conversion copy per frame.
        case softwareCopy
    }

    typealias Emit = (CMSampleBuffer) throws -> Void

    /// Carries the desired hardware pixel format into the C `get_format`
    /// callback (which cannot capture) and the decision back out.
    ///
    /// Reference-typed and owned by the decoder: the callback reads it through
    /// `AVCodecContext.opaque`, which FFmpeg reserves for exactly this and
    /// never touches itself.
    private final class FormatSelection {
        let hardwareFormat: AVPixelFormat

        init(hardwareFormat: AVPixelFormat) {
            self.hardwareFormat = hardwareFormat
        }
    }

    // MARK: - State

    private let codecID: AVCodecID
    private let codecName: String
    private let timeBase: AVRational
    /// Fallback frame duration for containers that don't stamp one (MPEG-2 in
    /// TS, most VC-1). The display layer tolerates an invalid duration, but the
    /// synchronizer's stall detection reads better with a real one.
    private let nominalFrameDuration: CMTime
    private let allowHardware: Bool

    private var codecContext: UnsafeMutablePointer<AVCodecContext>?
    private var hardwareDeviceContext: UnsafeMutablePointer<AVBufferRef>?
    private var formatSelection: FormatSelection?
    private var frame: UnsafeMutablePointer<AVFrame>?

    private var transfer: PixelBufferTransfer?
    private var formatDescription: CMVideoFormatDescription?

    /// Whether decoded frames pass through a deinterlacer before they become
    /// sample buffers — and, when they do, which one (see `gpuDeinterlaceName`).
    private let wantsDeinterlace: Bool

    /// The VideoToolbox deinterlacer, when this FFmpeg build carries it.
    ///
    /// It changes what deinterlacing *costs*. `bwdif` reads planar YUV, so
    /// asking for it means abandoning hardware decode entirely and paying a
    /// CPU decode plus a CPU filter — on an Apple TV, for interlaced broadcast
    /// content, that is the worst combination available. `yadif_videotoolbox`
    /// filters the VideoToolbox frames the decoder already produced, so the
    /// zero-copy route survives deinterlacing.
    ///
    /// Resolved once, at runtime, because it is a property of the *build*: a
    /// host on an FFmpeg without it (the filter needs Metal, which is a
    /// separate Xcode component and easy to build without) still gets working
    /// deinterlacing, just on the CPU route as before.
    static let gpuDeinterlaceName: String? =
        avfilter_get_by_name("yadif_videotoolbox") != nil ? "yadif_videotoolbox" : nil
    /// Built lazily from the first decoded frame — the graph needs the real
    /// pixel format, dimensions and SAR, which only a frame knows.
    private var filterGraph: UnsafeMutablePointer<AVFilterGraph>?
    private var filterSource: UnsafeMutablePointer<AVFilterContext>?
    private var filterSink: UnsafeMutablePointer<AVFilterContext>?
    private var filteredFrame: UnsafeMutablePointer<AVFrame>?
    /// The time base the filter's frames are stamped in, which is NOT the
    /// stream's: yadif and bwdif count in half ticks so a second field can sit
    /// between two frames. Read as stream ticks, deinterlaced video ran at half
    /// speed against its audio.
    private var filterTimeBase = AVRational(num: 0, den: 1)
    /// `frameGrid` for the filter's output, in `filterTimeBase`.
    private var fieldGrid: FrameGrid?

    /// The grid for frames straight from the decoder; `nil` for a stream of no
    /// standard rate.
    private let frameGrid: FrameGrid?
    /// What the field-rate deinterlacer puts out, when that is a standard rate.
    /// Progressive stretches pass through at half of it and still land on its
    /// grid, on every other frame.
    private let fieldRate: StandardFrameRate?
    /// `AVStream.start_time`: where the grid's frame 0 is.
    private let startTime: Int64?
    /// How far back from a seek target frames must be kept, so the frame whose
    /// container time the target is survives: what the grid may stamp it early
    /// by, plus a microsecond because the discard drops a frame AT its limit.
    let seekMargin: CMTime

    /// Kept so a hardware failure can rebuild the context in software mode.
    /// Optional only because `avcodec_parameters_free` takes a double pointer.
    private var codecParameters: UnsafeMutablePointer<AVCodecParameters>?

    private(set) var route: PixelRoute = .softwareCopy
    /// Latched once the hardware attempt has been abandoned, so a
    /// re-open never tries it again for this stream.
    private var hardwareAbandoned = false

    /// Human-readable route, e.g. `"vp9 → videotoolbox (zero-copy)"`.
    var routeDescription: String {
        let deinterlacer = wantsDeinterlace
            ? " + \(Self.gpuDeinterlaceName ?? "bwdif")"
            : ""
        switch route {
        case .videoToolboxZeroCopy:
            return "\(codecName) → videotoolbox (zero-copy)\(deinterlacer)"
        case .softwareCopy:
            return "\(codecName) → libavcodec (CPU, one conversion copy per frame)\(deinterlacer)"
        }
    }

    // MARK: - Lifecycle

    /// - Parameters:
    ///   - codecpar: the source stream's parameters. Copied, so the caller may
    ///     close the demuxer's stream while this decoder lives.
    ///   - timeBase: the stream time base; packet and frame timestamps arrive
    ///     in it and `CMTime`s are produced on it.
    ///   - averageFrameRate: `AVStream.avg_frame_rate`, for the frame grid and
    ///     the fallback frame duration.
    ///   - realFrameRate: `AVStream.r_frame_rate`, the grid's second opinion.
    ///   - startTime: `AVStream.start_time` in `timeBase`, `nil` when unset.
    ///   - allowHardware: false forces the CPU path (tests, and a host that
    ///     wants deterministic pixel output).
    ///   - deinterlace: run decoded frames through `bwdif` (field-rate, so an
    ///     interlaced 25 fps stream comes out as 50 progressive frames). The
    ///     filter deinterlaces only frames actually flagged interlaced, so
    ///     mixed content passes its progressive stretches through untouched.
    init(
        codecpar: UnsafePointer<AVCodecParameters>,
        timeBase: AVRational,
        averageFrameRate: AVRational = AVRational(num: 0, den: 1),
        realFrameRate: AVRational = AVRational(num: 0, den: 1),
        startTime: Int64? = nil,
        allowHardware: Bool = true,
        deinterlace: Bool = false
    ) throws {
        self.codecID = codecpar.pointee.codec_id
        self.codecName = avcodec_get_name(codecID).map { String(cString: $0) } ?? "unknown"
        self.timeBase = timeBase
        self.wantsDeinterlace = deinterlace
        self.startTime = startTime
        self.fieldRate = StandardFrameRate.detectFieldRate(average: averageFrameRate, real: realFrameRate)
        self.frameGrid = StandardFrameRate.detect(average: averageFrameRate, real: realFrameRate).flatMap {
            FrameGrid(rate: $0, sourceTimeBase: timeBase, startTime: startTime)
        }
        // The filter's own grid is built with its graph, which a seek tears
        // down. Its window is one tick of the stream too (`roundingTicks`), so
        // the field rate on the stream's time base gives the same lead.
        let outputGrid = deinterlace
            ? fieldRate.flatMap { FrameGrid(rate: $0, sourceTimeBase: timeBase, startTime: startTime) }
            : frameGrid
        self.seekMargin = (outputGrid?.maximumLead ?? .zero) + CMTime(value: 1, timescale: 1_000_000)
        // Deinterlacing only forfeits hardware decode when the deinterlacer
        // itself is CPU-only. With the VideoToolbox filter available there is
        // nothing to give up.
        self.allowHardware = allowHardware && (!deinterlace || Self.gpuDeinterlaceName != nil)
        if averageFrameRate.num > 0, averageFrameRate.den > 0 {
            self.nominalFrameDuration = CMTime(
                value: CMTimeValue(averageFrameRate.den),
                timescale: CMTimeScale(averageFrameRate.num)
            )
        } else {
            self.nominalFrameDuration = .invalid
        }

        guard let parameters = avcodec_parameters_alloc() else {
            throw Failure.allocationFailed("codec parameters")
        }
        self.codecParameters = parameters
        try FFmpegError.check(
            avcodec_parameters_copy(parameters, codecpar),
            "avcodec_parameters_copy(video decoder)"
        )

        guard let frame = av_frame_alloc() else {
            avcodec_parameters_free(&self.codecParameters)
            throw Failure.allocationFailed("decoder frame")
        }
        self.frame = frame

        try openContext(hardware: allowHardware)
    }

    deinit {
        close()
    }

    func close() {
        av_frame_free(&frame)
        if codecContext != nil {
            avcodec_free_context(&codecContext)
        }
        if hardwareDeviceContext != nil {
            av_buffer_unref(&hardwareDeviceContext)
        }
        avcodec_parameters_free(&codecParameters)
        teardownFilterGraph()
        transfer = nil
        formatDescription = nil
    }

    private func openContext(hardware: Bool) throws {
        guard let decoder = avcodec_find_decoder(codecID) else {
            throw Failure.decoderUnavailable(codecName)
        }
        guard let context = avcodec_alloc_context3(decoder) else {
            throw Failure.allocationFailed("video decoder context")
        }
        codecContext = context
        try FFmpegError.check(
            avcodec_parameters_to_context(context, codecParameters),
            "avcodec_parameters_to_context(video)"
        )
        context.pointee.pkt_timebase = timeBase

        var wantsHardware = hardware && !hardwareAbandoned
        if wantsHardware {
            do {
                try attachHardwareDevice(decoder: decoder, context: context)
            } catch {
                // No VideoToolbox device (a simulator, a locked-down sandbox):
                // that is a routing detail, not a failure.
                wantsHardware = false
            }
        }
        route = wantsHardware ? .videoToolboxZeroCopy : .softwareCopy
        // Frame threading is what makes CPU VP9/MPEG-2 keep up with real time
        // on a mobile core; 0 = "as many as the machine has". With the hwaccel
        // attached the CPU does no pixel work, and frame threads only add
        // their count in latency: N threads hold N frames before the first one
        // comes out, felt as a beat of black on every start and seek. One
        // thread there. (The CPU reopen in `recoverFromHardwareFailure` comes
        // back through here with `hardware == false` and gets 0 again.)
        context.pointee.thread_count = wantsHardware ? 1 : 0

        try FFmpegError.check(avcodec_open2(context, decoder, nil), "avcodec_open2(video decoder)")
    }

    /// Find the decoder's VideoToolbox config, create the device, and install
    /// the `get_format` callback that actually opts into it — without the
    /// callback libavcodec picks the software format and the device is ignored.
    private func attachHardwareDevice(
        decoder: UnsafePointer<AVCodec>,
        context: UnsafeMutablePointer<AVCodecContext>
    ) throws {
        var hardwareFormat = AV_PIX_FMT_NONE
        var index: Int32 = 0
        while let config = avcodec_get_hw_config(decoder, index) {
            if config.pointee.device_type == AV_HWDEVICE_TYPE_VIDEOTOOLBOX,
               config.pointee.methods & Int32(AV_CODEC_HW_CONFIG_METHOD_HW_DEVICE_CTX) != 0 {
                hardwareFormat = config.pointee.pix_fmt
                break
            }
            index += 1
        }
        guard hardwareFormat != AV_PIX_FMT_NONE else {
            throw Failure.decoderUnavailable("\(codecName) videotoolbox hwaccel")
        }

        var device: UnsafeMutablePointer<AVBufferRef>?
        try FFmpegError.check(
            av_hwdevice_ctx_create(&device, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, nil, nil, 0),
            "av_hwdevice_ctx_create(videotoolbox)"
        )
        hardwareDeviceContext = device
        context.pointee.hw_device_ctx = av_buffer_ref(device)

        let selection = FormatSelection(hardwareFormat: hardwareFormat)
        formatSelection = selection
        context.pointee.opaque = Unmanaged.passUnretained(selection).toOpaque()
        context.pointee.get_format = { context, formats in
            guard let context, let formats else { return AV_PIX_FMT_NONE }
            guard let opaque = context.pointee.opaque else { return formats[0] }
            let selection = Unmanaged<FormatSelection>.fromOpaque(opaque).takeUnretainedValue()
            var index = 0
            while formats[index] != AV_PIX_FMT_NONE {
                if formats[index] == selection.hardwareFormat {
                    return formats[index]
                }
                index += 1
            }
            // Hardware wasn't offered for this stream after all (a profile the
            // hwaccel declines). The list's head is the decoder's own preferred
            // software format, which the CPU path handles — and `route` corrects
            // itself from the first frame's format, so the diagnostics don't keep
            // claiming a hardware decode that isn't happening.
            return formats[0]
        }
    }

    // MARK: - Decoding

    /// Refused packets in a row before the route — then, on the CPU, playback —
    /// is given up. Longer than a keyframe interval usually gets (x264's
    /// default is 250 frames), because one lost VP9 or AV1 packet has every
    /// later one refused for a missing reference until the next keyframe:
    /// anything shorter would let a single bad packet cost the hardware route.
    static let corruptPacketLimit = 300
    private(set) var corruption = CorruptPacketRun(
        label: "software video decoder", limit: SoftwareVideoDecoder.corruptPacketLimit
    )

    /// The one place a failing decode call is judged. A refused packet is
    /// skipped and the decoder kept — it says nothing about VideoToolbox, and
    /// giving hardware up for it left a 4K film on the CPU from the first bad
    /// block on. Anything else, or a run past the limit, costs the hardware
    /// route if we are on it and throws if we are not.
    ///
    /// Returns `false` when the decoder was replaced: every pointer the caller
    /// still holds to the old context is dead.
    func continues(after code: Int32, _ operation: String) throws -> Bool {
        do {
            try corruption.skip(code, operation)
            return true
        } catch {
            guard try recoverFromHardwareFailure() else { throw error }
            // The CPU decoder gets a run of its own: opened mid-GOP, it
            // refuses everything up to the next keyframe.
            corruption.endRun()
            return false
        }
    }

    /// Feed one packet, or `nil` to drain at EOF. Emits every frame the decoder
    /// completed, already stamped and wrapped.
    ///
    /// A hardware decode that fails mid-stream is not propagated: the context is
    /// reopened on the CPU path and the caller is expected to keep feeding (from
    /// the next keyframe, which is where a reopened decoder starts producing).
    func decode(_ packet: UnsafeMutablePointer<AVPacket>?, emit: Emit) throws {
        guard let context = codecContext else { return }
        let sendResult = avcodec_send_packet(context, packet)
        if sendResult < 0, sendResult != swift_AVERROR(EAGAIN), sendResult != swift_AVERROR_EOF() {
            guard try continues(after: sendResult, "avcodec_send_packet(video)") else { return }
        }
        try drain(emit: emit)
        // Read again: the drain may have replaced a failed hardware decoder,
        // and `context` is freed memory then.
        if sendResult == swift_AVERROR(EAGAIN), let context = codecContext {
            // The decoder was holding output; the drain cleared it, so the
            // packet can be offered again.
            let retried = avcodec_send_packet(context, packet)
            if retried < 0 {
                guard try continues(after: retried, "avcodec_send_packet(video, retry)") else { return }
            }
            try drain(emit: emit)
        }
    }

    /// EOF, one frame at a time: signal end-of-stream on the first call, then
    /// hand out at most one buffered frame per call so the caller can stop at
    /// its memory cap between them. Returns false once the decoder (and the
    /// deinterlacer's tail) is dry. `decode(nil)` drains everything in one
    /// go, which is the burst this exists to avoid.
    func receiveOneAtEOF(emit: Emit) throws -> Bool {
        guard let context = codecContext, let frame else { return false }
        if !eofSignalled {
            eofSignalled = true
            let sendResult = avcodec_send_packet(context, nil)
            if sendResult < 0, sendResult != swift_AVERROR_EOF() {
                // The drain starts decoding inside this call, so a damaged
                // last picture surfaces here too.
                guard try continues(after: sendResult, "avcodec_send_packet(video, EOF)") else { return false }
            }
        }
        let result = avcodec_receive_frame(context, frame)
        if result == swift_AVERROR_EOF() {
            if wantsDeinterlace { try drainFilter(emit: emit) }
            return false
        }
        if result == swift_AVERROR(EAGAIN) { return true }
        if result < 0 {
            // Skipped: the frames behind it are still in there. Replaced: the
            // new decoder never saw this tail.
            return try continues(after: result, "avcodec_receive_frame(video, EOF)")
        }
        corruption.endRun()
        defer { av_frame_unref(frame) }
        if wantsDeinterlace {
            try filterAndEmit(frame, emit: emit)
        } else {
            try emit(try makeSampleBuffer(from: frame, timeBase: timeBase, grid: frameGrid))
        }
        return true
    }

    /// Whether `receiveOneAtEOF` has told the decoder the stream is over.
    /// Cleared by a flush, which is how a seek after EOF starts decoding again.
    private var eofSignalled = false

    /// Drop everything buffered — a seek. Cheap and mandatory: without it the
    /// first frames after a seek are the pre-seek ones. The filter graph goes
    /// with it: `bwdif` holds a frame of context, and pre-seek fields woven
    /// into post-seek frames are exactly the artifact a flush exists to
    /// prevent. It rebuilds lazily from the next frame.
    func flushBuffers() {
        guard let context = codecContext else { return }
        avcodec_flush_buffers(context)
        corruption.endRun()
        eofSignalled = false
        teardownFilterGraph()
    }

    /// Memory pressure: return the conversion pool's idle buffers. Only the
    /// CPU route owns a pool; VideoToolbox frames are the decoder's.
    func releaseIdlePixelBuffers() {
        transfer?.releaseIdleBuffers()
    }

    private func drain(emit: Emit) throws {
        guard let context = codecContext, let frame else { return }
        while true {
            let result = avcodec_receive_frame(context, frame)
            if result == swift_AVERROR_EOF() {
                // The decoder is dry for good — let the filter's own tail out.
                if wantsDeinterlace { try drainFilter(emit: emit) }
                return
            }
            if result == swift_AVERROR(EAGAIN) { return }
            if result < 0 {
                guard try continues(after: result, "avcodec_receive_frame(video)") else { return }
                continue
            }
            corruption.endRun()
            defer { av_frame_unref(frame) }
            if wantsDeinterlace {
                try filterAndEmit(frame, emit: emit)
            } else {
                let sampleBuffer = try makeSampleBuffer(from: frame, timeBase: timeBase, grid: frameGrid)
                try emit(sampleBuffer)
            }
        }
    }

    // MARK: - Deinterlacing

    /// `decoded frame → bwdif → 0…2 progressive frames → emit`.
    private func filterAndEmit(_ decoded: UnsafeMutablePointer<AVFrame>, emit: Emit) throws {
        if filterGraph == nil {
            try buildFilterGraph(for: decoded)
        }
        guard let filterSource, let filterSink, let filteredFrame else { return }
        // The filter derives its timestamps from `pts` alone, and carries
        // `best_effort_timestamp` along in the stream's ticks, not its own.
        if decoded.pointee.pts == swift_AV_NOPTS_VALUE() {
            decoded.pointee.pts = decoded.pointee.best_effort_timestamp
        }
        try FFmpegError.check(
            av_buffersrc_add_frame(filterSource, decoded),
            "av_buffersrc_add_frame(bwdif)"
        )
        while true {
            let result = av_buffersink_get_frame(filterSink, filteredFrame)
            if result == swift_AVERROR(EAGAIN) || result == swift_AVERROR_EOF() { return }
            try FFmpegError.check(result, "av_buffersink_get_frame(bwdif)")
            defer { av_frame_unref(filteredFrame) }
            let sampleBuffer = try makeSampleBuffer(from: filteredFrame, timeBase: filterTimeBase, grid: fieldGrid)
            try emit(sampleBuffer)
        }
    }

    /// EOF: `bwdif` holds the last frame until the stream is declared over.
    private func drainFilter(emit: Emit) throws {
        guard let filterSource, let filterSink, let filteredFrame else { return }
        _ = av_buffersrc_add_frame(filterSource, nil)
        while true {
            let result = av_buffersink_get_frame(filterSink, filteredFrame)
            if result == swift_AVERROR(EAGAIN) || result == swift_AVERROR_EOF() { return }
            try FFmpegError.check(result, "av_buffersink_get_frame(bwdif drain)")
            defer { av_frame_unref(filteredFrame) }
            let sampleBuffer = try makeSampleBuffer(from: filteredFrame, timeBase: filterTimeBase, grid: fieldGrid)
            try emit(sampleBuffer)
        }
    }

    /// buffer → deinterlacer → buffersink, dimensioned from a real decoded
    /// frame — the graph needs the true pixel format and SAR, which only a
    /// frame knows (the stream's `codecpar` can lag behind a mid-stream
    /// change).
    ///
    /// Which deinterlacer depends on what the frame *is*. A VideoToolbox frame
    /// carries a `hw_frames_ctx` and gets `yadif_videotoolbox`, which keeps the
    /// pixels on the GPU; a planar frame gets `bwdif`. Both run field-rate with
    /// `deint=interlaced`, so mixed content's progressive stretches pass
    /// through untouched either way.
    private func buildFilterGraph(for decoded: UnsafeMutablePointer<AVFrame>) throws {
        guard let graph = avfilter_graph_alloc() else {
            throw Failure.allocationFailed("filter graph")
        }
        filterGraph = graph

        let sar = decoded.pointee.sample_aspect_ratio
        let args = """
            video_size=\(decoded.pointee.width)x\(decoded.pointee.height):\
            pix_fmt=\(decoded.pointee.format):\
            time_base=\(timeBase.num)/\(timeBase.den):\
            pixel_aspect=\(max(sar.num, 0))/\(max(sar.den, 1))
            """

        var source: UnsafeMutablePointer<AVFilterContext>?
        try FFmpegError.check(
            avfilter_graph_create_filter(
                &source, avfilter_get_by_name("buffer"), "in", args, nil, graph
            ),
            "avfilter_graph_create_filter(buffer)"
        )
        var sink: UnsafeMutablePointer<AVFilterContext>?
        try FFmpegError.check(
            avfilter_graph_create_filter(
                &sink, avfilter_get_by_name("buffersink"), "out", nil, nil, graph
            ),
            "avfilter_graph_create_filter(buffersink)"
        )
        // Field-rate output (an interlaced 25 fps stream becomes 50 progressive
        // frames — motion as broadcast), parity from the frames themselves, and
        // `deint=interlaced` so progressive stretches of mixed content pass
        // through untouched.
        // A hardware frame's format alone doesn't describe it: the filter has
        // to be handed the frame pool it came from, or graph configuration
        // fails with "No hardware frames context provided".
        let isHardwareFrame = decoded.pointee.hw_frames_ctx != nil
        if isHardwareFrame {
            guard let params = av_buffersrc_parameters_alloc() else {
                throw Failure.allocationFailed("buffersrc parameters")
            }
            defer {
                var freeable: UnsafeMutableRawPointer? = UnsafeMutableRawPointer(params)
                av_freep(&freeable)
            }
            params.pointee.format = decoded.pointee.format
            params.pointee.width = decoded.pointee.width
            params.pointee.height = decoded.pointee.height
            params.pointee.time_base = timeBase
            params.pointee.sample_aspect_ratio = sar
            // Borrowed, not owned: `av_buffersrc_parameters_set` refs it.
            params.pointee.hw_frames_ctx = decoded.pointee.hw_frames_ctx
            try FFmpegError.check(
                av_buffersrc_parameters_set(source, params),
                "av_buffersrc_parameters_set"
            )
        }

        let deinterlacerName = isHardwareFrame
            ? (Self.gpuDeinterlaceName ?? "bwdif")
            : "bwdif"
        var deint: UnsafeMutablePointer<AVFilterContext>?
        try FFmpegError.check(
            avfilter_graph_create_filter(
                &deint, avfilter_get_by_name(deinterlacerName), "deint",
                "mode=send_field:parity=auto:deint=interlaced", nil, graph
            ),
            "avfilter_graph_create_filter(\(deinterlacerName))"
        )
        try FFmpegError.check(
            avfilter_link(source, 0, deint, 0), "avfilter_link(in→\(deinterlacerName))"
        )
        try FFmpegError.check(
            avfilter_link(deint, 0, sink, 0), "avfilter_link(\(deinterlacerName)→out)"
        )
        try FFmpegError.check(avfilter_graph_config(graph, nil), "avfilter_graph_config")

        guard let filtered = av_frame_alloc() else {
            throw Failure.allocationFailed("filtered frame")
        }
        filterSource = source
        filterSink = sink
        filteredFrame = filtered
        let outputTimeBase = av_buffersink_get_time_base(sink)
        filterTimeBase = outputTimeBase
        fieldGrid = fieldRate.flatMap {
            FrameGrid(
                rate: $0, sourceTimeBase: outputTimeBase,
                startTime: startTime.map { av_rescale_q($0, timeBase, outputTimeBase) },
                roundingTicks: av_rescale_q(1, timeBase, outputTimeBase)
            )
        }
    }

    private func teardownFilterGraph() {
        if filterGraph != nil {
            avfilter_graph_free(&filterGraph)
        }
        filterSource = nil
        filterSink = nil
        av_frame_free(&filteredFrame)
    }

    /// If we were on the hardware route, abandon it and reopen in software.
    /// Returns true when the caller should treat the failing call as handled.
    private func recoverFromHardwareFailure() throws -> Bool {
        guard route == .videoToolboxZeroCopy, !hardwareAbandoned else { return false }
        hardwareAbandoned = true
        if codecContext != nil {
            avcodec_free_context(&codecContext)
        }
        if hardwareDeviceContext != nil {
            av_buffer_unref(&hardwareDeviceContext)
        }
        formatSelection = nil
        // The pixel shape changes with the route, so neither the transfer nor
        // the format description survives.
        transfer = nil
        formatDescription = nil
        try openContext(hardware: false)
        return true
    }

    // MARK: - Frame → CMSampleBuffer

    /// - Parameters:
    ///   - timeBase: what `frame` is stamped in — the stream's, or the filter's.
    ///   - grid: the frame grid in that same time base, if the stream has one.
    private func makeSampleBuffer(
        from frame: UnsafeMutablePointer<AVFrame>, timeBase: AVRational, grid: FrameGrid?
    ) throws -> CMSampleBuffer {
        let pixelBuffer = try pixelBuffer(for: frame)

        if formatDescription == nil
            || !CMVideoFormatDescriptionMatchesImageBuffer(formatDescription!, imageBuffer: pixelBuffer) {
            var description: CMVideoFormatDescription?
            let status = CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescriptionOut: &description
            )
            guard status == noErr, let description else {
                throw Failure.formatDescriptionFailed(status)
            }
            formatDescription = description
        }

        // `pts` was already filled in for a filtered frame (`filterAndEmit`),
        // whose best effort would be in the wrong time base.
        let rawPTS = frame.pointee.pts != swift_AV_NOPTS_VALUE() || wantsDeinterlace
            ? frame.pointee.pts
            : frame.pointee.best_effort_timestamp
        // Time base straight into the CMTime: value = ticks × num,
        // timescale = den, so the source's exact rational survives instead
        // of going through a Double.
        let outputTimeBase = grid?.outputTimeBase ?? timeBase
        func time(_ ticks: Int64) -> CMTime {
            CMTime(
                value: CMTimeValue(ticks * Int64(outputTimeBase.num)),
                timescale: CMTimeScale(outputTimeBase.den)
            )
        }
        let presentationTime: CMTime = rawPTS != swift_AV_NOPTS_VALUE()
            ? time(grid?.timestamp(rawPTS) ?? rawPTS)
            : .invalid
        let duration: CMTime = frame.pointee.duration > 0
            ? time(grid?.duration(frame.pointee.duration) ?? frame.pointee.duration)
            : grid.map { time($0.ticksPerFrame) } ?? nominalFrameDuration

        var timing = CMSampleTimingInfo(
            duration: duration,
            presentationTimeStamp: presentationTime,
            // Decode order is libavcodec's business; the layer only ever needs
            // presentation order, which is what receive_frame already gives us.
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription!,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else {
            throw Failure.sampleBufferCreationFailed(status)
        }
        return sampleBuffer
    }

    /// The zero-copy fork: a VideoToolbox frame already *is* a `CVPixelBuffer`.
    private func pixelBuffer(for frame: UnsafeMutablePointer<AVFrame>) throws -> CVPixelBuffer {
        if AVPixelFormat(rawValue: frame.pointee.format) == AV_PIX_FMT_VIDEOTOOLBOX,
           let raw = frame.pointee.data.3 {
            route = .videoToolboxZeroCopy
            // `data[3]` holds the CVPixelBufferRef itself (not a pointer to it).
            // Unretained: the `CMSampleBuffer` we hand it to takes its own
            // reference, and the frame keeps this one until `av_frame_unref`.
            return Unmanaged<CVPixelBuffer>
                .fromOpaque(UnsafeRawPointer(raw))
                .takeUnretainedValue()
        }

        route = .softwareCopy
        let format = AVPixelFormat(rawValue: frame.pointee.format)
        if transfer?.matches(width: frame.pointee.width, height: frame.pointee.height, format: format) != true {
            transfer = try PixelBufferTransfer(
                width: frame.pointee.width,
                height: frame.pointee.height,
                sourceFormat: format,
                fullRange: frame.pointee.color_range == AVCOL_RANGE_JPEG
            )
            formatDescription = nil
        }
        guard let transfer else { throw Failure.allocationFailed("pixel transfer") }
        return try transfer.transfer(frame)
    }
}

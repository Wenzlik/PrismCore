import Foundation
import AVFoundation
import CoreMedia
import Libavcodec
import Libavformat
import Libavutil

/// The software decode path (roadmap phase 7): demux with libavformat, decode
/// with libavcodec, render with `AVSampleBufferDisplayLayer` +
/// `AVSampleBufferAudioRenderer` under an `AVSampleBufferRenderSynchronizer`.
///
/// This is where sources go that AVPlayer's HLS-fMP4 pipeline cannot carry at
/// all — VP9/VP8, MPEG-2, MPEG-4 ASP, VC-1, interlaced H.264. Unlike the rest
/// of PrismCore, it is a *player*, not a service: there is no AVPlayer to hand a
/// URL to, so this type owns the transport and the clock.
///
/// ```swift
/// let pipeline = SoftwarePlaybackPipeline()   // on the main actor
/// try pipeline.load(url: webmURL)          // synchronous; call off the main thread
/// // or, after a routing probe: try pipeline.load(probed: probedSource)
/// hostView.layer.addSublayer(pipeline.displayLayer!)
/// pipeline.play()
/// ```
///
/// ## Pacing, and why audio is not gated on video
///
/// Both renderers publish `isReadyForMoreMediaData` and both call back through
/// `requestMediaDataWhenReady`. The obvious loop — one cursor, paced on the
/// *video* renderer's readiness — is a classic pipeline trap: as soon
/// as video stops draining (a backgrounded app, a display layer off screen, a
/// decode that briefly outruns the queue) the gate never reopens, and audio
/// starves behind it even though its own renderer is begging for data. That is
/// audible as a dropout, and it is a coupling bug, not a throughput problem.
///
/// So the loop reads while *either* stream still wants data, decodes into two
/// small pending queues, and each renderer drains its own queue on its own
/// callback. Video being full therefore cannot stop audio from being read,
/// decoded and enqueued; the cost is that chasing audio past a full video queue
/// lets the video queue grow by roughly the container's interleave distance,
/// which a hard cap bounds (see `Pacing`). A pathological interleave stops reads
/// instead of growing memory — the honest failure. An independent
/// audio look-ahead cursor is the refinement this shape leaves room for.
///
/// ## Audio track switching
///
/// `selectAudioTrack(streamIndex:)` swaps the audio decoder mid-playback,
/// leaving the clock and the video renderer untouched (issue #35). The new
/// decoder is built *before* the old one is torn down — a track whose decoder
/// can't open leaves the current track playing rather than leaving silence —
/// and the demuxer is then rewound to the clock's present so the new track
/// starts where the listener is, not where the read cursor had run ahead to.
/// The rewind re-reads video the renderer already holds; those frames are
/// dropped by timestamp instead of re-enqueued, which is what keeps the video
/// path a bystander. On a source that refuses the rewind (no index), the new
/// track joins at the read position instead — a gap of the queue's look-ahead,
/// which beats refusing the switch.
///
/// ## Not here yet
///
/// Subtitle rendering belongs to the host: poll `activeSubtitleCues` for an
/// overlay. Bitmap subtitles and external subtitle files are not selected here.
/// `.ended` fires from a synchronizer
/// boundary at the last presentation end — when the speaker has finished the
/// last buffer, not when it was enqueued.
// Safety: decode and renderer feeding run on `feedQueue`; state the host thread also touches is behind `stateLock` / `seekLock`.
public final class SoftwarePlaybackPipeline: @unchecked Sendable {

    // MARK: - Public surface

    public enum State: String, Sendable, Equatable {
        case idle
        case loading
        case paused
        case playing
        /// The renderers have played out the last decoded buffer.
        case ended
        case failed
    }

    public enum Failure: Error, CustomStringConvertible {
        case alreadyLoaded
        case notLoaded
        /// The container has no stream this path can decode.
        case noDecodableStream
        /// A renderer kept failing after being flushed and re-primed.
        case rendererFailed

        public var description: String {
            switch self {
            case .alreadyLoaded: return "pipeline is single-use — make a new one per load"
            case .notLoaded: return "load(url:) has not run"
            case .noDecodableStream: return "no decodable video or audio stream in the source"
            case .rendererFailed: return "a renderer failed repeatedly; flushing and re-priming did not recover it"
            }
        }
    }

    /// Queue depths, in decoded buffers.
    ///
    /// Small on purpose: these queues exist to decouple the two renderers'
    /// drain schedules, not to buffer playback (the renderers do that
    /// themselves, and a deep queue here only delays a seek's flush).
    struct Pacing {
        /// 0.5 s at 24 fps, 0.2 s at 60: room for a slow frame or a short read
        /// stall. For large frames `maxPendingVideoBytes` binds first, so this
        /// costs 4K nothing.
        var videoDepth = 12
        /// ~0.5–0.7 s of audio, depending on the codec's frame size. Deeper than
        /// video because audio dropouts are far more noticeable than a late
        /// frame, so this is the queue that should be able to ride out a stall.
        var audioDepth = 24
        /// Multiple of the depth at which reads stop even though the other
        /// stream still wants data. Bounds the "chasing audio past a full video
        /// queue" case above.
        var hardCapMultiplier = 4
        /// Bytes of decoded video the pending queue may hold, whatever the
        /// frame count says. Frames are not a unit of memory: 24 pending
        /// frames is 3 MB of 480p and 600 MB of 4K P010, and the frame-count
        /// cap alone let a UHD source chase audio straight into a jetsam kill.
        /// 64 MB is ~5 frames of 8-bit 4K, ~3 of 10-bit, ~20 of 1080p — enough
        /// to decouple the renderers, which is all this queue is for.
        var maxPendingVideoBytes = 64 << 20
        /// How much content a seek may decode-and-discard before it gives up
        /// on landing at the target and shows from the keyframe instead.
        var maxSeekDiscardSeconds = 2.0
    }

    /// Counts video frames handed to the renderer when the clock had already
    /// passed them: decode or the source did not keep up, and the frame was
    /// dropped or shown late. Says so at most once per `noticeInterval` — a
    /// decoder that is too slow is late on every frame.
    struct LateFrameMonitor {
        static let noticeInterval: Duration = .seconds(10)
        private(set) var count = 0
        private var lastNotice: ContinuousClock.Instant?

        /// The line to log, when one is due.
        mutating func record(
            presentationTime: CMTime, clock: CMTime, now: ContinuousClock.Instant = .now
        ) -> String? {
            guard presentationTime.isNumeric, clock.isNumeric, presentationTime < clock else { return nil }
            count += 1
            if let lastNotice, now - lastNotice < Self.noticeInterval { return nil }
            lastNotice = now
            let late = Int(CMTimeGetSeconds(clock - presentationTime) * 1000)
            return "software video: frame \(late) ms late at the renderer, \(count) late so far"
        }
    }

    /// Called on the feed queue whenever `state` changes. Set before `load`.
    public var onStateChange: (@Sendable (State) -> Void)?

    public var state: State {
        stateLock.withLock { storedState }
    }

    /// Master-clock time, i.e. the presentation time being rendered. On the
    /// source's own axis (the pipeline never rebases timestamps to zero).
    public var currentTime: CMTime {
        timeline.currentTime
    }

    /// Whole-source duration in seconds — **what the pipeline currently
    /// knows**, not a constant. `nil` until `load`, and possibly for a while
    /// after: a container can withhold its duration (a Matroska written to a
    /// pipe carries none, and libavformat does not estimate one for it), in
    /// which case this becomes non-`nil` the moment the knowledge arrives —
    /// at the latest on EOF, when the last timestamp read *is* the duration.
    /// A host that copies this once at load keeps the `nil` forever; re-read
    /// it alongside the position (#58). Stays `nil` only for sources that
    /// genuinely have no end (live ingests).
    public var durationSeconds: Double? {
        stateLock.withLock { storedDurationSeconds }
    }

    /// The pipeline's own output level, `0…1`. Scales the audio renderer, not
    /// the device — a host's volume drag has no honest system-level lever, so
    /// this is the same contract AVPlayer's `volume` offers.
    public var volume: Float {
        get { (audioSink as? AudioRendererSink)?.renderer.volume ?? 1 }
        set { (audioSink as? AudioRendererSink)?.renderer.volume = max(0, min(1, newValue)) }
    }

    /// The layer to put in the host's view hierarchy. `nil` when the pipeline
    /// was built with injected sinks (tests).
    public var displayLayer: AVSampleBufferDisplayLayer? {
        (videoSink as? DisplayLayerVideoSink)?.layer
    }

    /// What each decoder ended up doing, for diagnostics: which route the video
    /// took (VideoToolbox zero-copy vs CPU) and the audio's output format.
    ///
    /// A snapshot published from `feedQueue`: reading the decoders from the
    /// host thread would race `selectAudioTrack` and `stop()` replacing and
    /// releasing them.
    public var routeDescription: String {
        stateLock.withLock { storedRouteDescription }
    }

    /// Re-publishes `routeDescription`. Feed-queue only — it reads the
    /// decoders. Called wherever a decoder is replaced, and after a video
    /// packet whose frame changed the pixel route (VideoToolbox fallback).
    private func publishRouteDescription() {
        publishedVideoRoute = videoDecoder?.route
        let description = [videoDecoder?.routeDescription, audioDecoder?.routeDescription]
            .compactMap { $0 }
            .joined(separator: "; ")
        stateLock.withLock { storedRouteDescription = description }
    }

    /// After any video decode — packet or EOF drain — since a VideoToolbox
    /// failure in either falls back to the CPU route; skipping the drain
    /// left `routeDescription` reporting VideoToolbox after the switch.
    private func publishRouteDescriptionIfChanged() {
        if videoDecoder?.route != publishedVideoRoute { publishRouteDescription() }
    }

    /// The probe's description of the loaded source — the same facts
    /// `SourceProbe` reports for routing (tracks with language/title/channels,
    /// chapters, subtitle streams), read off this pipeline's own context at
    /// `load`. `nil` before `load`.
    ///
    /// This is the enumeration half of track selection: a host transport lists
    /// `sourceInfo.audioTracks` (or `selectableAudioTracks`, already filtered
    /// to what this build can decode) and drives `selectAudioTrack` with the
    /// entry's `streamIndex`.
    public var sourceInfo: SourceInfo? {
        stateLock.withLock { storedSourceInfo }
    }

    /// What to ask the panel for before `play()` — this path's counterpart of
    /// `PrismCoreSession.displayCriteria`. `nil` before `load`, and for a
    /// source without video. tvOS hosts hand it to `DisplayCriteriaController`.
    ///
    /// Not `sourceInfo`'s own numbers, in two ways. An interlaced source is
    /// deinterlaced at field rate, so 25i asks for 50 Hz and 29.97i for 59.94:
    /// a panel matched to the source rate would drop every other frame. And
    /// Dolby Vision is never asked for, because decoded pixel buffers carry no
    /// RPU: a Dolby Vision source gets its base layer's range.
    public func displayCriteria(for display: DisplayCapabilities) -> DisplayCriteriaChoice? {
        sourceInfo?.video.map { Self.displayCriteria(for: $0, display: display) }
    }

    static func displayCriteria(
        for video: VideoTrackInfo, display: DisplayCapabilities
    ) -> DisplayCriteriaChoice {
        var frameRate = video.frameRate
        // The declared order, like `makeDecoders`: it is what engages the
        // deinterlacer. Progressive frames in interlaced carriage come out at
        // the source rate and sit evenly on twice it.
        if video.codedFieldOrder.isInterlaced,
           let doubled = frameRate.flatMap({ StandardFrameRate.matching($0) })?.doubled {
            frameRate = doubled.value
        }
        return .forSource(
            dynamicRange: video.dynamicRange, declaredDolbyVision: nil,
            display: display, frameRate: frameRate
        )
    }

    /// The audio tracks `selectAudioTrack(streamIndex:)` will accept: every
    /// audio stream this build has a decoder for, in stream order. A track in
    /// `sourceInfo.audioTracks` but not here exists in the container and cannot
    /// be played by this build — worth showing disabled, not hiding.
    public var selectableAudioTracks: [AudioTrackInfo] {
        stateLock.withLock { storedSelectableAudioTracks }
    }

    /// The source stream index of the audio track currently feeding the
    /// renderer — the selection a host's audio menu marks. `nil` when the
    /// source has no decodable audio (or before `load`).
    public var selectedAudioStreamIndex: Int? {
        stateLock.withLock {
            storedSelectedAudioStreamIndex >= 0 ? Int(storedSelectedAudioStreamIndex) : nil
        }
    }

    /// Embedded text tracks supported by the same converter as HLS. Bitmap
    /// tracks remain in `sourceInfo` but are not selectable on this surface.
    public var selectableSubtitleTracks: [SubtitleTrackInfo] {
        stateLock.withLock { storedSourceInfo?.textSubtitleTracks ?? [] }
    }

    /// `nil` means Off, including initially. Stream indices belong to the source.
    public var selectedSubtitleStreamIndex: Int? {
        stateLock.withLock { storedSelectedSubtitleStreamIndex }
    }

    /// Poll alongside `currentTime` to draw (or clear) a host subtitle overlay.
    /// Times use the source axis, like this pipeline's clock. Text is WebVTT
    /// payload with optional inline tags, not an attributed string. Reading this
    /// never waits for demux I/O. Cues expire even when no more packets arrive.
    /// Already shifted by `subtitleDelaySeconds`.
    public var activeSubtitleCues: [TimedTextCue] {
        guard let index = selectedSubtitleStreamIndex else { return [] }
        let delay = subtitleDelaySeconds
        return subtitleCues.active(streamIndex: index, at: CMTimeGetSeconds(currentTime) - delay)
            .compactMap { $0.delayed(by: delay) }
    }

    /// The offset `activeSubtitleCues` is shifted by, in seconds. Positive
    /// values show text later. Range: -10...10 seconds.
    public var subtitleDelaySeconds: Double { stateLock.withLock { storedSubtitleDelaySeconds } }

    /// Shift subtitle text against the picture. Unlike the audio offset this
    /// needs no flush: the store keeps cues on the source axis and the shift
    /// is applied when they are read, so the next `activeSubtitleCues` poll
    /// already carries it. A non-finite value becomes zero.
    ///
    /// A negative offset shows a cue before the demuxer's look-ahead may have
    /// reached it; text further ahead than that appears late until the feed
    /// catches up.
    public func setSubtitleDelaySeconds(_ seconds: Double) {
        let value = SubtitleDelay.normalized(seconds)
        stateLock.withLock { storedSubtitleDelaySeconds = value }
    }

    /// Render ASS/SSA tracks with libass for the host overlay; see
    /// `ASSRenderingMode`. Takes effect at the next `load` — set it before.
    public func setASSRendering(_ mode: ASSRenderingMode) {
        stateLock.withLock { storedASSRendering = mode }
    }

    /// The libass renderer of one ASS/SSA stream after a `load` under
    /// `.libass`, else `nil`. Its frames are on this pipeline's source axis —
    /// the clock `currentTime` reads — without `subtitleDelaySeconds`: ask
    /// for `frame(at: CMTimeGetSeconds(currentTime) - subtitleDelaySeconds,
    /// canvas:)`. Events arrive with the demux; a seek needs nothing (see
    /// `ASSSubtitleRenderer`).
    public func assRenderer(streamIndex: Int) -> ASSSubtitleRenderer? {
        stateLock.withLock { storedASSTracks }?.renderer(streamIndex: streamIndex)
    }

    /// Select embedded text or `nil` for Off. Conversion runs as packets arrive
    /// for every supported text track, so switching needs no A/V flush or seek,
    /// including while paused. Completion runs on the feed queue; dispatch to
    /// the main queue for UI work and do not call synchronous load/stop from it.
    public func selectSubtitleTrack(
        streamIndex: Int?, completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        feedQueue.async { [self] in
            guard !stopped, storedStateIsResumable,
                  streamIndex == nil || selectableSubtitleTracks.contains(where: { $0.streamIndex == streamIndex })
            else { completion?(false); return }
            stateLock.withLock { storedSelectedSubtitleStreamIndex = streamIndex }
            completion?(true)
        }
    }

    // MARK: - Collaborators

    private let videoSink: VideoSampleSink
    private let audioSink: AudioSampleSink
    private let timeline: RenderTimeline
    private let pacing: Pacing
    private let allowHardwareDecode: Bool

    /// Everything below — the demuxer, the decoders, the pending queues — is
    /// touched only on this serial queue, which is also the queue both renderers
    /// call back on. That is the whole concurrency story: no locks around
    /// libav* state, because there is only ever one thread in it.
    private let feedQueue = DispatchQueue(label: "cz.aether.prismcore.software.feed", qos: .userInitiated)
    /// The offset audio is being enqueued with, in seconds. Positive values
    /// present audio later. Range: -2...2 seconds. Changeable while playing —
    /// see `setAudioDelaySeconds(_:completion:)`.
    ///
    /// Under `stateLock` rather than feed-queue confined: the feed queue
    /// writes it, and the host reads it from wherever its lip-sync control
    /// lives.
    public var audioDelaySeconds: Double { stateLock.withLock { storedAudioDelaySeconds } }

    private let stateLock = NSLock()
    private var storedAudioDelaySeconds: Double = 0
    private var storedSubtitleDelaySeconds: Double = 0
    private var storedState: State = .idle
    private var storedDurationSeconds: Double?
    private var storedSourceInfo: SourceInfo?
    private let subtitleCues = SoftwareSubtitleCueStore()
    private var storedSelectedSubtitleStreamIndex: Int?
    private var storedASSRendering: ASSRenderingMode = .text
    private var storedASSTracks: ASSTrackSet?
    /// Feed-queue confined: each ASS stream's parsed script header, so the
    /// styled runs do not re-parse the styles on every packet.
    private var assHeaders: [Int32: ASSScriptHeader] = [:]
    private var movTextDescriptions: [Int32: TextSubtitleConverter.MovTextDescription] = [:]
    /// Feed-queue confined: whether `prerollASSEvents` has sought once on
    /// this context, so Matroska has parsed its Cues.
    private var assIndexPrimed = false
    private var storedSelectableAudioTracks: [AudioTrackInfo] = []
    /// Mirror of `audioStreamIndex` (feed-queue state) for cross-thread reads.
    private var storedSelectedAudioStreamIndex: Int32 = -1
    private var storedRouteDescription = ""
    /// Feed-queue confined: the video route `storedRouteDescription` was built
    /// from, so a per-frame route change re-publishes without rebuilding the
    /// string on every packet.
    private var publishedVideoRoute: SoftwareVideoDecoder.PixelRoute?
    public var audioDelivery: AudioDelivery {
        stateLock.withLock {
            guard let info = storedSourceInfo else { return .pending }
            if info.audioTracks.isEmpty { return .noAudioInSource }
            return storedSelectedAudioStreamIndex >= 0 ? .decoded : .unavailable
        }
    }

    // MARK: - Feed-queue state

    private var input: UnsafeMutablePointer<AVFormatContext>?
    private var packet: UnsafeMutablePointer<AVPacket>?
    /// The guard `input`'s blocking reads were CREATED with — an adopted
    /// context brings the probe's, a self-opened one gets its own before the
    /// open (see `ReadInterruptGuard` for why it cannot be added later). Under
    /// `stateLock` rather than feed-queue confined because `stop()` trips it
    /// from the caller's thread, *before* it can get onto the feed queue: the
    /// queue may be blocked inside a read against a server that stopped
    /// answering, and the trip is what brings that read back.
    private var interruptGuard: ReadInterruptGuard?
    /// Set by `stop()` in the same critical section that takes the guard it
    /// trips, so a guard published later — a re-open that was just starting —
    /// is born cancelled (`publish`) instead of running out its open budget.
    private var stopRequested = false

    /// What a re-open needs to reach the same bytes again.
    private struct Source {
        let url: URL
        let httpHeaders: [String: String]
        let coordinatedHTTP: Bool
        let inputFactory: PrismCoreInputFactory?
        /// How long the first open took — what a re-open's budget is made of.
        var firstOpen: Duration = .zero
        /// The streams the decoders were built from.
        var streams: [HLSRemuxer.StreamSignature] = []
    }
    private var source: Source?

    /// A re-open in progress: scheduled, or between two attempts. While it is
    /// set the feed loop only drains what is already decoded, and `input` may
    /// be nil in a pipeline that is otherwise alive.
    private struct Recovery {
        /// What playback actually hit — reported if the re-opens fail.
        let failure: any Error
        /// Where to resume when it is not the playhead: a seek that failed
        /// part-way, or one the host made meanwhile.
        var target: CMTime?
    }
    private var recovery: Recovery?
    private var recoveryPolicy = ProducerRecoveryPolicy()
    /// The furthest A/V packet read, in seconds, and what a read must pass to
    /// count as progress after a re-open. The stretch from the playhead up to
    /// the byte that failed reads fine on every attempt and proves nothing;
    /// nor does a little beyond it, because where a failing block starts
    /// shifts with the buffer alignment. Five seconds is about what a landed
    /// segment proves to the planned remux.
    private var readFront = -Double.infinity
    private var progressMark = -Double.infinity
    private static let progressSeconds = 5.0
    /// `av_read_frame` refusing bytes, as opposed to failing to get them.
    /// Each refusal leaves the demuxer further into the file, so a damaged
    /// cluster is over well within this; a file that is not a film is not.
    private var demuxCorruption = CorruptPacketRun(label: "software demuxer", limit: 100)

    /// `av_read_frame` failed, and a fresh context may read on. Its own type,
    /// because what it needs — a new demuxer, a seek, flushed decoders —
    /// cannot happen inside the feed loop that finds it.
    private struct SourceReadFailure: Error { let underlying: any Error }
    /// Where an adopted context came from, kept alive until teardown: the
    /// guard's callback holds an unretained pointer and `ProbedSource` is what
    /// owns the guard on that path.
    private var adoptedSource: ProbedSource?
    private var videoDecoder: SoftwareVideoDecoder?
    private var audioDecoder: SoftwareAudioDecoder?
    private var videoStreamIndex: Int32 = -1
    private var audioStreamIndex: Int32 = -1

    private(set) var pendingVideo: [CMSampleBuffer] = []
    /// Decoded bytes held in `pendingVideo`, kept alongside so the byte cap
    /// is one comparison rather than a walk of the queue per packet.
    private var pendingVideoBytes = 0
    private var pendingAudio: [CMSampleBuffer] = []
    private(set) var lateVideoFrames = LateFrameMonitor()
    /// Set while the system reports memory pressure: the pending window
    /// shrinks to the minimum that still decouples the renderers, and the
    /// pixel pool is flushed of its idle buffers. Restored on `.normal`.
    private var underMemoryPressure = false
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    /// The synchronizer boundary that turns "last buffer enqueued" into
    /// "last buffer played" — `.ended` fires from it, not from the enqueue.
    private var endObserver: Any?
    private var endGeneration: UInt64 = 0
    /// End (PTS + duration) of the newest audio buffer handed to the sink,
    /// and of the newest video frame — the later of the two is where the
    /// presentation actually ends.
    private var lastEnqueuedAudioEnd: CMTime = .invalid
    private var lastEnqueuedVideoEnd: CMTime = .invalid
    /// Renderer-failure recoveries in the current window, so a renderer that
    /// fails on every re-prime ends the session instead of looping forever.
    private var rendererRecoveries: [ContinuousClock.Instant] = []

    private var reachedEOF = false
    /// EOF reached but the frame-threaded video decoder still holds frames.
    /// They come out one per pump iteration, under the byte cap, instead of
    /// all at once — a full drain of a 4K tail into a blocked sink is exactly
    /// the allocation burst the cap exists to prevent.
    private var videoTailPending = false
    private var stopped = false
    /// The furthest packet end (PTS + duration, seconds) the demuxer has seen
    /// — the duration-of-record for a container that never states one (#58).
    /// Feed-queue confined, like the rest of the demux state; a seek can only
    /// lower the current position, never this maximum.
    private var maxSeenPacketEndSeconds: Double = 0
    /// The newest video PTS handed to the sink — where the renderer's picture
    /// horizon is. A track switch rewinds the demuxer to the clock's present,
    /// so the video decoder re-emits frames the renderer already holds; this
    /// is the watermark that identifies them.
    private var lastEnqueuedVideoPTS: CMTime = .invalid
    /// Set by a track switch: drop re-decoded video up to and including this
    /// PTS (the renderer already has it), cleared once a frame passes it.
    private var discardVideoUpTo: CMTime = .invalid
    /// Set by a track switch: drop audio that ends at or before this time —
    /// the rewind lands on a keyframe *before* the clock's present, and audio
    /// from that gap would either be dropped late by the renderer (playing) or
    /// worse, played as a stale burst (paused). Cleared once a buffer crosses it.
    private var discardAudioBefore: CMTime = .invalid
    /// False until the master clock has been parked on the first decoded
    /// buffer's timestamp. Cleared by a seek, which re-anchors on the first
    /// buffer after it.
    private var clockAnchored = false
    private var anchorTime: CMTime = .zero
    /// The PTS of the first frame decoded inside a seek's discard window —
    /// how far before the target the keyframe landed. Bounds the window: past
    /// `Pacing.maxSeekDiscardSeconds` of discarded content the frames are
    /// shown from the keyframe instead of thrown away (see `acceptVideo`).
    private var seekDiscardOrigin: CMTime?
    /// True while the discard window belongs to a seek (bounded), false for a
    /// track switch's (unbounded — those frames are on screen already).
    private var discardIsBounded = false

    /// Seek coalescing. Bumped on the CALLER's thread by every `seek(to:)`, so
    /// a seek block that runs later can tell it has been superseded and skip
    /// the flush-and-refill the next block is about to redo.
    private let seekLock = NSLock()
    private var seekGeneration: UInt64 = 0

    // MARK: - Init

    /// The shipping configuration: a real display layer, audio renderer and
    /// synchronizer.
    ///
    /// `@MainActor` because resolving the layer's `sampleBufferRenderer` is a
    /// main-actor read in the SDK (see `DisplayLayerVideoSink`). Construction
    /// only — `load`, transport and teardown stay callable from any thread.
    @MainActor
    public convenience init(allowHardwareDecode: Bool = true, audioDelaySeconds: Double = 0) {
        let video = DisplayLayerVideoSink()
        let audio = AudioRendererSink()
        self.init(
            videoSink: video,
            audioSink: audio,
            timeline: SynchronizerTimeline(),
            allowHardwareDecode: allowHardwareDecode,
            audioDelaySeconds: audioDelaySeconds
        )
    }

    // Injecting the FFmpeg calls lets tests refuse a seek without network
    // timing, and damage a read no fixture provokes on every demuxer version.
    private let demuxSeek: (UnsafeMutablePointer<AVFormatContext>, Int64) -> Int32
    private let demuxRead: (UnsafeMutablePointer<AVFormatContext>, UnsafeMutablePointer<AVPacket>) -> Int32

    /// Injected seam — the constructor tests use. See `SampleBufferSinks.swift`
    /// for why the boundary sits here.
    init(
        videoSink: VideoSampleSink,
        audioSink: AudioSampleSink,
        timeline: RenderTimeline,
        pacing: Pacing = Pacing(),
        allowHardwareDecode: Bool = true,
        audioDelaySeconds: Double = 0,
        demuxSeek: @escaping (UnsafeMutablePointer<AVFormatContext>, Int64) -> Int32 = { input, target in
            avformat_seek_file(input, -1, Int64.min, target, target, AVSEEK_FLAG_BACKWARD)
        },
        demuxRead: @escaping (UnsafeMutablePointer<AVFormatContext>, UnsafeMutablePointer<AVPacket>) -> Int32 = {
            av_read_frame($0, $1)
        }
    ) {
        self.demuxSeek = demuxSeek
        self.demuxRead = demuxRead
        self.videoSink = videoSink
        self.audioSink = audioSink
        self.timeline = timeline
        self.pacing = pacing
        self.allowHardwareDecode = allowHardwareDecode
        self.storedAudioDelaySeconds = AudioDelay.normalized(audioDelaySeconds)
    }

    deinit {
        // Best effort: a pipeline dropped without stop() still must not leak an
        // AVFormatContext. Safe to run here because deinit means nothing else
        // holds a reference, so no feed-queue work can be in flight.
        teardown()
    }

    // MARK: - Transport

    /// Open the source, pick streams, build decoders, and decode enough to park
    /// the master clock on the first frame. Synchronous — call it off the main
    /// thread, like `HLSRemuxer.run()`.
    ///
    /// The open is bounded (`SourceOpenTuning.probeBudget`): a server that
    /// accepts the connection and then starves the reads would otherwise pin
    /// the caller inside `avformat_open_input` for as long as the socket lives,
    /// with no error and no way for the host to give up. On expiry this throws.
    /// - Parameter startAt: where playback should begin, on the source's own
    ///   axis. Seeked BEFORE the first frame is decoded: a resume that loads at
    ///   the head and then seeks pays for a keyframe's worth of decode it
    ///   throws straight away, and shows the wrong picture for that long.
    ///   `nil` (or zero) starts at the head.
    public func load(url: URL, httpHeaders: [String: String] = [:], startAt: CMTime? = nil, coordinatedHTTP: Bool = false) throws {
        try load(startAt: startAt) {
            source = Source(url: url, httpHeaders: httpHeaders, coordinatedHTTP: coordinatedHTTP, inputFactory: nil)
            try openInput(role: .first(skipAttachments: false))
        }
    }

    /// Adopt the context a routing probe already opened, instead of opening
    /// the source a second time. The same handover `PrismCoreSession(probed:)`
    /// does, for the same reason: over a network the second open is a real
    /// round trip and a real download inside the wait the user is watching —
    /// and the *context* has to travel, not merely the probe's conclusions,
    /// because `avformat_find_stream_info` fills state the decoders need (see
    /// `ProbedSource`).
    ///
    /// A `ProbedSource` whose context was already taken (handed to a session
    /// that then declined, say) falls back to a fresh open of `probed.url`, so
    /// the call never fails for a reason the host cannot see.
    public func load(probed: ProbedSource, startAt: CMTime? = nil) throws {
        try load(startAt: startAt) {
            source = Source(
                url: probed.url, httpHeaders: probed.httpHeaders,
                coordinatedHTTP: probed.interruptGuard.usesCoordinatedHTTP, inputFactory: probed.inputFactory,
                firstOpen: probed.timing.total
            )
            if let adopted = probed.consumeContext() {
                try adoptInput(adopted, from: probed)
            } else {
                try openInput(role: .reopen)
            }
        }
    }

    private func load(startAt: CMTime?, opening open: () throws -> Void) throws {
        try feedQueue.sync {
            guard input == nil, !stopped else { throw Failure.alreadyLoaded }
            setState(.loading)
            do {
                try open()
                try makeDecoders()
                if let startAt, startAt.isValid, startAt > .zero, let input {
                    // Before priming, not after: the head keyframe would be
                    // decoded, shown, and thrown away by the seek. A source
                    // that refuses the seek (no index) simply starts at the
                    // head — the same degradation `seek(to:)` accepts.
                    prerollASSEvents(input, before: startAt)
                    if seekDemuxer(input, to: startAt) {
                        beginDiscarding(upTo: startAt)
                    }
                }
                // Prime only as far as the first frame: park the clock on it
                // and hand it to the layer, so the host has a picture before
                // it ever calls play(). The rest of the queue depth fills on
                // the renderers' own pull — `load` returning a decode-window
                // later than it has to is latency the user sees on every open.
                try pumpUntilAnchored()
                startRequestingSamples()
                observeRendererFailures()
                installMemoryPressureSource()
                setState(.paused)
                feedQueue.async { [weak self] in self?.pump() }
            } catch {
                teardown()
                setState(.failed)
                // Not retried here: the host is waiting inside this call, and
                // its fallback is another engine rather than a longer wait.
                throw (error as? SourceReadFailure)?.underlying ?? error
            }
        }
    }

    public func play() {
        feedQueue.async { [self] in
            guard input != nil || recovery != nil, !stopped else { return }
            // Resuming from `.ended` would need a seek first; a host that wants
            // replay calls seek(to: .zero) then play().
            guard storedStateIsResumable else { return }
            timeline.setRate(1, time: clockAnchored ? timeline.currentTime : anchorTime)
            setState(.playing)
            pump()
        }
    }

    public func pause() {
        feedQueue.async { [self] in
            guard input != nil || recovery != nil, !stopped, state == .playing else { return }
            timeline.setRate(0, time: timeline.currentTime)
            setState(.paused)
        }
    }

    /// Seek to `time`: libavformat lands on the keyframe at or before it, the
    /// decoders are flushed, and frames between the keyframe and the target are
    /// decoded but discarded (up to `Pacing.maxSeekDiscardSeconds` of them), so
    /// the clock re-anchors on the first frame at or after `time`. Beyond that
    /// window — a very long GOP — playback resumes at the keyframe instead,
    /// which is late by less than showing nothing while a whole GOP decodes.
    ///
    /// Seeks coalesce: a scrub that queues several before the first has run
    /// executes only the newest, because each earlier one would flush and
    /// refill a queue the next one flushes again.
    public func seek(to time: CMTime) {
        performSeek(to: time, forceRefill: false)
    }

    /// - Parameter forceRefill: flush and re-prime even when the demuxer
    ///   refuses the seek (renderer recovery needs the flush more than the
    ///   position).
    private func performSeek(to time: CMTime, forceRefill: Bool) {
        let generation = seekLock.withLock {
            seekGeneration += 1
            return seekGeneration
        }
        feedQueue.async { [self] in
            guard !stopped else { return }
            // Superseded before it ran: the newer seek does the work.
            guard isCurrentSeek(generation) else { return }
            guard recovery == nil else {
                // Nothing to seek in until the source is back; the re-open
                // resumes here instead of where playback broke off.
                recovery?.target = time
                readFront = -.infinity
                progressMark = -.infinity
                return
            }
            guard let input else { return }
            let wasPlaying = state == .playing

            // Stop the clock first: refilling under a running clock means every
            // buffer we enqueue lands in the clock's past and is dropped.
            timeline.setRate(0, time: timeline.currentTime)

            prerollASSEvents(input, before: time)
            guard seekDemuxer(input, to: time) || forceRefill else {
                // A source with no index (raw MPEG-2 TS) can refuse; leaving the
                // demuxer where it is beats tearing the session down.
                setState(wasPlaying ? .playing : .paused)
                if wasPlaying { timeline.setRate(1, time: timeline.currentTime) }
                return
            }
            // `forceRefill` with a refused seek: a renderer recovery on a
            // non-seekable source. The demuxer stays where it is and the
            // renderers are re-fed from there — a gap of the queue's
            // look-ahead, which beats staying black.

            // Somewhere else in the file: what was read before says nothing
            // about progress from here.
            readFront = -.infinity
            progressMark = -.infinity
            refill(from: time, generation: generation, resumePlaying: wasPlaying)
        }
    }

    /// The demuxer has just been moved to `time`: drop everything decoded from
    /// where it was, prime from there, and let the clock go again. The second
    /// half of a seek, and of a re-opened source. Feed queue only, clock
    /// stopped.
    private func refill(from time: CMTime, generation: UInt64, resumePlaying: Bool) {
        videoDecoder?.flushBuffers()
        audioDecoder?.flushBuffers()
        clearPendingVideo()
        pendingAudio.removeAll()
        // Hold the last frame instead of blanking: the post-seek keyframe can
        // be half a second of decode away on exactly the codecs this path
        // serves, and a black flash reads as a bug.
        videoSink.flush(removingDisplayedImage: false)
        audioSink.flush()
        reachedEOF = false
        videoTailPending = false
        clockAnchored = false
        cancelEndObserver()
        // The renderer's queue is gone with the flush, and any in-flight
        // track-switch discard is moot — the seek moved the target.
        lastEnqueuedVideoPTS = .invalid
        lastEnqueuedVideoEnd = .invalid
        lastEnqueuedAudioEnd = .invalid
        subtitleCues.reset()
        beginDiscarding(upTo: time)

        do {
            try pumpUntilAnchored(bailingIfSuperseded: generation)
        } catch {
            // The state is set first: a seek out of `.ended` that has to
            // re-open the source resumes like any other.
            if error is SourceReadFailure { setState(resumePlaying ? .playing : .paused) }
            feedFailed(error, resumeAt: time)
            return
        }
        guard isCurrentSeek(generation) else {
            // A newer seek arrived while this one was decoding towards its
            // target; it is queued right behind us and will flush anyway,
            // so don't restart the clock on a position nobody wants.
            return
        }
        setState(resumePlaying ? .playing : .paused)
        if resumePlaying {
            timeline.setRate(1, time: anchorTime)
        }
        pump()
    }

    // MARK: - Source recovery

    /// Where every error of the feed loop ends up. A failed READ re-opens the
    /// source (`ProducerRecoveryPolicy`, as in a planned remux); everything
    /// else ends playback.
    private func feedFailed(_ error: any Error, resumeAt target: CMTime? = nil) {
        // `stop()` aborts the read it lands in. That is the teardown it is
        // queued behind us to finish, not a failure to report or repair.
        if stateLock.withLock({ stopRequested }) { return }
        guard let read = error as? SourceReadFailure else { return fail(error) }
        // A failed pipeline can still be pumped (memory pressure lifting); it
        // must not come back to life here.
        guard storedStateIsResumable else { return fail(read.underlying) }
        progressMark = readFront + Self.progressSeconds
        scheduleReopen(after: read.underlying, target: target, reopening: false)
    }

    /// Schedule the next re-open, or give up. The backoff is a timer on the
    /// feed queue and not a sleep in it: pause, seek and above all `stop()`
    /// get their turn at once, and a stopped pipeline has nothing to interrupt.
    private func scheduleReopen(after failure: any Error, target: CMTime?, reopening: Bool) {
        let cause = PrismCoreError.classify(failure)
        guard source != nil, let attempt = recoveryPolicy.nextAttempt(
            for: cause, at: ProcessInfo.processInfo.systemUptime, reopening: reopening
        ) else {
            // The failure playback hit, unless the re-open got a final answer
            // about the source (a 404 now): then that is what the host acts on.
            let original = recovery?.failure ?? failure
            fail(cause.retryability == .permanent ? failure : original)
            return
        }
        if recovery == nil { recovery = Recovery(failure: failure, target: target) }
        PrismCoreLog.notice(
            "software playback: source read failed (\(cause)); re-opening, attempt \(attempt.number)"
                + " of \(ProducerRecoveryPolicy.maxAttempts) in \(Int(attempt.delay.seconds)) s"
        )
        feedQueue.asyncAfter(deadline: .now() + attempt.delay.seconds) { [weak self] in self?.reopen() }
    }

    /// One attempt: a new context on the same source, positioned where the
    /// viewer is, feeding the decoders that are already there.
    private func reopen() {
        guard !stopped, let pending = recovery, let source else { return }
        // First, not after the new one stands: a host factory that hands out
        // one connection at a time has none left for us otherwise.
        teardownInput()
        let target: CMTime
        do {
            // Never with the attachments: the libass tracks of the first open
            // keep their fonts and their events.
            try openContext(role: .reopen, budget: HLSRemuxer.reopenBudget(firstOpen: source.firstOpen))
            guard let input, HLSRemuxer.streamSignatures(of: input) == source.streams else {
                // Not the source the decoders were built from.
                PrismCoreLog.notice("software playback: re-opened source no longer has the same streams; giving up")
                fail(pending.failure)
                return
            }
            target = pending.target ?? resumePosition
            timeline.setRate(0, time: timeline.currentTime)
            assIndexPrimed = false
            prerollASSEvents(input, before: target)
            guard seekDemuxer(input, to: target) else {
                // At the head of the film instead of where the viewer is.
                throw FFmpegError(code: swift_AVERROR(EIO), operation: "avformat_seek_file(re-open)")
            }
        } catch {
            let cause = sourceFailure(behind: error)
            teardownInput()
            if stateLock.withLock({ stopRequested }) { return }
            scheduleReopen(after: cause, target: nil, reopening: true)
            return
        }
        recovery = nil
        recoveryPolicy.noteRecovered()
        PrismCoreLog.notice("software playback: source re-opened")
        refill(
            from: target, generation: seekLock.withLock { seekGeneration }, resumePlaying: state == .playing
        )
    }

    /// Where the viewer is: the clock, unless it ran on past the last buffer
    /// while the source was away — nothing after that one was shown or heard.
    private var resumePosition: CMTime {
        let now = timeline.currentTime.isNumeric ? timeline.currentTime : anchorTime
        // Audio ends are on the delayed axis; the demuxer is not.
        let audioEnd = lastEnqueuedAudioEnd - CMTime(seconds: audioDelaySeconds, preferredTimescale: 1_000_000)
        let ends = [lastEnqueuedVideoEnd, audioEnd].filter(\.isNumeric)
        return ends.max().map { min(now, $0) } ?? now
    }

    /// What the source's transport says is behind a failing libav* call, most
    /// specific first — the order `HLSRemuxer` reports in, so one failure
    /// reads the same on both paths.
    private func sourceFailure(behind error: any Error) -> any Error {
        let readGuard = stateLock.withLock { interruptGuard }
        return readGuard?.customInputFailure ?? readGuard?.failedReadCause ?? readGuard?.originFailure ?? error
    }

    private func isCurrentSeek(_ generation: UInt64) -> Bool {
        seekLock.withLock { seekGeneration == generation }
    }

    /// Position the demuxer at the keyframe at or before `time`. Stream index
    /// -1 + `AV_TIME_BASE` units lets libavformat pick its reference stream
    /// instead of us rescaling onto a guess; `avformat_seek_file` rather than
    /// `av_seek_frame` because the latter trips assertions in matroskadec with
    /// nested elements (AGENTS.md). Returns false when the source refused (no
    /// index — raw MPEG-2 TS), in which case the position is unchanged.
    ///
    /// Bounded by the read guard: a Matroska without Cues turns a timestamp
    /// seek into a linear scan of the whole container (66 s on one 5.4 GB
    /// file, AGENTS.md), and over a starving server that scan never ends. On
    /// expiry the seek fails like a refused one, and the latched
    /// `AVERROR_EXIT` is cleared so the context can read again.
    private func seekDemuxer(_ input: UnsafeMutablePointer<AVFormatContext>, to time: CMTime) -> Bool {
        let seconds = CMTimeGetSeconds(time)
        guard seconds.isFinite, seconds < Double(Int64.max) / Double(AV_TIME_BASE) else { return false }
        let target = Int64(max(0, seconds) * Double(AV_TIME_BASE))
        let readGuard = stateLock.withLock { interruptGuard }
        readGuard?.arm(budget: Self.seekBudget)
        let result = demuxSeek(input, target)
        // Cancellation is permanent: disarming a seek must not undo a stop
        // that arrived while FFmpeg was blocked inside it.
        readGuard?.disarm()
        if let pb = input.pointee.pb, pb.pointee.error < 0 {
            pb.pointee.error = 0
        }
        guard result >= 0 else { return false }
        avformat_flush(input)
        return true
    }

    /// With libass on, hand it the ASS events already running at `target`
    /// before the real seek. Matroska keeps a subtitle event in the cluster
    /// where it STARTS, and a seek lands on the target's keyframe — so a
    /// sign that began earlier and is still up was never read (review r3
    /// P1.1; FFmpeg's own backtrack reaches only the latest subtitle Cue).
    ///
    /// A separate pass rather than an earlier seek: the decode-and-discard
    /// window is bounded at `maxSeekDiscardSeconds`, and starting the real
    /// seek 30 s early would resume playback at the early keyframe. This
    /// seeks to `ASSTrackSet.prerollStart` (the earliest indexed event in the
    /// window, else a byte-sized blind window), reads packets WITHOUT
    /// decoding, feeds only the ASS ones to libass (its ReadOrder dedup
    /// makes overlap with the real read harmless) and stops at the first
    /// video packet at or past the target; the caller then seeks as always.
    /// Bounded by the same read guard as a seek. No-op without libass.
    private func prerollASSEvents(_ input: UnsafeMutablePointer<AVFormatContext>, before target: CMTime) {
        guard let tracks = stateLock.withLock({ storedASSTracks }) else { return }
        let targetSeconds = CMTimeGetSeconds(target)
        guard targetSeconds.isFinite, targetSeconds > 0 else { return }
        // Matroska reads its Cues on the first seek; until then the subtitle
        // index is empty and the walk below would find nothing. One index
        // seek to the target (no packet read) loads them — once per load.
        // (A non-empty index is no signal: reading packets adds video
        // keyframe entries long before the Cues are parsed.)
        if !assIndexPrimed {
            assIndexPrimed = true
            _ = seekDemuxer(input, to: target)
        }
        let start = max(0, tracks.prerollStart(in: input, before: targetSeconds))
        guard start < targetSeconds,
              seekDemuxer(input, to: CMTime(seconds: start, preferredTimescale: 90_000)),
              let packet = av_packet_alloc() else { return }
        defer {
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            av_packet_free(&owned)
        }
        let readGuard = stateLock.withLock { interruptGuard }
        readGuard?.arm(budget: Self.seekBudget)
        defer {
            readGuard?.disarm()
            if let pb = input.pointee.pb, pb.pointee.error < 0 { pb.pointee.error = 0 }
        }
        while av_read_frame(input, packet) >= 0 {
            defer { av_packet_unref(packet) }
            let index = Int(packet.pointee.stream_index)
            guard index < Int(input.pointee.nb_streams), let stream = input.pointee.streams[index] else { continue }
            tracks.ingest(packet)
            if stream.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_VIDEO,
               packet.pointee.pts != swift_AV_NOPTS_VALUE(),
               Double(packet.pointee.pts) * av_q2d(stream.pointee.time_base) >= targetSeconds {
                break
            }
        }
    }

    /// Generous like the probe's: a healthy index seek is milliseconds, so
    /// the budget only ever cuts off a scan that was not going to finish.
    static let seekBudget: Duration = SourceOpenTuning.probeBudget

    /// Arm the decode-and-discard window after a seek: the keyframe libavformat
    /// landed on is *before* the target, and everything between is decoded
    /// (the decoder needs it as reference) but not shown. Video strictly
    /// before the target goes, audio that ENDS at or before it goes, and the
    /// clock anchors on the first survivor — so playback resumes where the
    /// user asked, not where the GOP happened to start. `seekDiscardOrigin`
    /// bounds the window (see `acceptVideo`).
    private func beginDiscarding(upTo target: CMTime) {
        // Set back so the frame at the target survives. By how much is the
        // decoder's to say: its frame grid may stamp a frame half a source tick
        // before the container time a chapter or a host names it by, which is
        // 0.5 ms in Matroska and 5 ms in a 1/100 time base.
        discardVideoUpTo = target - (videoDecoder?.seekMargin ?? .zero)
        discardAudioBefore = target
        seekDiscardOrigin = nil
        discardIsBounded = true
    }

    /// Read and decode until the clock is anchored on a first frame and one
    /// drain pass has offered it to the sink — the minimum `load` must do
    /// before it can return. Bounded by EOF and by the pending caps, the same
    /// way `pump` is.
    private func pumpUntilAnchored(bailingIfSuperseded generation: UInt64? = nil) throws {
        while !stopped, !reachedEOF || videoTailPending {
            if let generation, !isCurrentSeek(generation) { return }
            if clockAnchored {
                drainPending()
                return
            }
            let videoCapped = pendingVideoBytes >= pacing.maxPendingVideoBytes
                || pendingVideo.count >= pacing.videoDepth * pacing.hardCapMultiplier
            let audioCapped = pendingAudio.count >= pacing.audioDepth * pacing.hardCapMultiplier
            if videoCapped || audioCapped { return }
            if reachedEOF, let videoDecoder {
                videoTailPending = try videoDecoder.receiveOneAtEOF(emit: acceptVideo)
                publishRouteDescriptionIfChanged()
            } else {
                try readAndDecodeOnePacket()
            }
        }
        drainPending()
    }

    /// Re-read the source from where the listener is and refill the audio
    /// renderer from there, leaving the clock and the picture alone. What a
    /// track switch and an offset change both need, and the only part of
    /// either that is delicate. Feed queue only.
    ///
    /// - Parameter install: the change itself, applied between the rewind and
    ///   the flush — a new decoder, or nothing. Runs on the feed queue.
    private func refeedAudioFromPlayhead(
        _ input: UnsafeMutablePointer<AVFormatContext>, installing install: () -> Void
    ) {
        // Rewind the demuxer to the clock's present so the audio picks up
        // where the listener is, not where the read cursor had run ahead to.
        // `.invalid` clock (never anchored) means nothing has played yet —
        // the read position IS the present, skip the seek.
        let now = timeline.currentTime
        // Positive output delay means the source audio we need is earlier
        // than the playhead; negative delay needs later source samples.
        let audioTarget = now - CMTime(seconds: audioDelaySeconds, preferredTimescale: 1_000_000)
        let rewound = now.isNumeric && seekDemuxer(input, to: min(now, audioTarget))

        install()
        pendingAudio.removeAll()
        audioSink.flush()
        cancelEndObserver()
        discardAudioBefore = audioTarget

        if rewound {
            // A refused rewind at EOF cannot enqueue a new audio boundary;
            // keep the old horizon so audio-only playback does not end now.
            lastEnqueuedAudioEnd = .invalid
            // The rewind re-reads video the renderer already holds: flush
            // the decoder (its reference chain broke with the seek) and
            // drop re-decoded frames up to the renderer's horizon, so the
            // video path never notices anything happened.
            videoDecoder?.flushBuffers()
            clearPendingVideo()
            discardVideoUpTo = lastEnqueuedVideoPTS
            discardIsBounded = false
            // The rewind lands on a keyframe before the present; audio
            // from that gap is late (playing) or a stale burst on resume
            // (paused) — drop it here rather than trusting the renderer.
            reachedEOF = false
            videoTailPending = false
        }
    }

    /// Change the audio offset while the title is playing — lip-sync
    /// correction is something a viewer turns with the picture in front of
    /// them, not a value chosen before the first frame.
    ///
    /// Clamped to +/-2 s; a non-finite value becomes zero. Video, subtitles
    /// and the clock are untouched, and the rate never changes.
    ///
    /// **When it takes effect.** On this path, at once: the offset is applied
    /// where a decoded buffer is handed to the renderer, so nothing on disk
    /// or in a container constrains it. What the renderer already holds was
    /// shifted by the OLD value, so the call flushes it and refills from the
    /// source at the playhead — the same move a track switch makes. The
    /// audible cost is a gap of decode-to-playhead time, not a re-buffer;
    /// `audioDelaySeconds` reports the new value as soon as the call has run,
    /// and it is then true of everything the renderer holds.
    ///
    /// Works while paused (the new offset is primed at the paused position)
    /// and refuses only what a track switch refuses: a pipeline that is not
    /// in a playable state.
    ///
    /// - Parameter completion: called on the feed queue with whether the
    ///   offset changed. Optional — a slider can fire and forget and read
    ///   `audioDelaySeconds` for the settled answer.
    public func setAudioDelaySeconds(
        _ seconds: Double, completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        let value = AudioDelay.normalized(seconds)
        feedQueue.async { [self] in
            guard let input, !stopped, storedStateIsResumable else {
                completion?(false)
                return
            }
            guard value != audioDelaySeconds else {
                // No flush for a change that changes nothing: a slider that
                // settles back on its old value must not cost a gap.
                completion?(true)
                return
            }
            stateLock.withLock { storedAudioDelaySeconds = value }
            if audioDecoder != nil {
                refeedAudioFromPlayhead(input) {
                    // The demuxer moved; the decoder's frames belong to the
                    // old read position.
                    audioDecoder?.flushBuffers()
                }
            }
            pump()
            completion?(state != .failed)
        }
    }

    /// Switch the audio to another of the source's tracks, mid-playback,
    /// without touching the clock or the video renderer (issue #35).
    ///
    /// `streamIndex` is the source stream index, i.e.
    /// `AudioTrackInfo.streamIndex` from `selectableAudioTracks`. Selecting the
    /// already-playing track is a no-op that still reports success. The switch
    /// is refused (`completion(false)`) when the pipeline isn't in a playable
    /// state, the index isn't a selectable audio stream, or the new track's
    /// decoder fails to open — in every refusal the current track keeps
    /// playing, because the old decoder is only torn down *after* the new one
    /// stands.
    ///
    /// The audible gap depends on transport and decode-to-playhead time. The
    /// clock continues running and the video renderer keeps its queued frames.
    /// Works identically while paused — the new
    /// track is primed at the paused position and plays on `play()`.
    ///
    /// - Parameter completion: called on the feed queue with whether the
    ///   switch happened. Optional — fire-and-forget is fine for a menu tap;
    ///   read `selectedAudioStreamIndex` for the settled answer.
    public func selectAudioTrack(
        streamIndex: Int,
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        feedQueue.async { [self] in
            guard let input, !stopped, storedStateIsResumable else {
                completion?(false)
                return
            }
            if audioStreamIndex >= 0, streamIndex == Int(audioStreamIndex) {
                completion?(true)
                return
            }
            guard streamIndex >= 0, streamIndex < Int(input.pointee.nb_streams),
                  let stream = input.pointee.streams[streamIndex],
                  stream.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_AUDIO
            else {
                completion?(false)
                return
            }

            // New decoder first: a track whose decoder can't open must leave
            // the current track playing, not playback silent.
            let newDecoder: SoftwareAudioDecoder
            do {
                newDecoder = try SoftwareAudioDecoder(
                    codecpar: stream.pointee.codecpar,
                    timeBase: stream.pointee.time_base
                )
            } catch {
                completion?(false)
                return
            }

            // Rewind the demuxer to the clock's present so the new track picks
            // up where the listener is, not where the read cursor had run
            // ahead to. `.invalid` clock (never anchored) means nothing has
            // played yet — the read position IS the present, skip the seek.
            let hadAudio = audioDecoder != nil
            refeedAudioFromPlayhead(input) {
                audioDecoder?.close()
                audioDecoder = newDecoder
                audioStreamIndex = Int32(streamIndex)
                publishRouteDescription()
                stateLock.withLock { storedSelectedAudioStreamIndex = Int32(streamIndex) }
            }

            if !hadAudio {
                // The source loaded without a working audio decoder (the best
                // stream's codec is missing from this build) — the sink was
                // never attached, so the switch is also the audio bring-up.
                timeline.attach(audioSink)
                audioSink.requestSamples(on: feedQueue) { [weak self] in
                    self?.pump()
                }
            }

            pump()
            completion?(state != .failed)
        }
    }

    /// Tear everything down. The pipeline is single-use afterwards.
    public func stop() {
        // Trip the read guard BEFORE queueing behind the feed loop: the loop
        // may be blocked inside `av_read_frame` against a server that stopped
        // answering, and `feedQueue.sync` would wait on exactly that read.
        // With the guard tripped the read aborts (`AVERROR_EXIT`), the loop
        // fails out, and the sync below gets its turn. Permanent cancellation
        // survives a concurrently finishing seek disarming its deadline.
        let readGuard = stateLock.withLock {
            stopRequested = true
            return interruptGuard
        }
        readGuard?.cancel()
        feedQueue.sync {
            guard !stopped else { return }
            stopped = true
            timeline.setRate(0, time: timeline.currentTime)
            videoSink.stopRequestingSamples()
            audioSink.stopRequestingSamples()
            videoSink.stopObservingFailure()
            audioSink.stopObservingFailure()
            videoSink.flush(removingDisplayedImage: true)
            audioSink.flush()
            teardown()
            setState(.idle)
        }
    }

    /// Block until the feed queue has run everything already scheduled on it.
    /// Exists for tests, whose assertions would otherwise race the async
    /// transport calls; harmless in production and never called there.
    func waitForFeedQueue() {
        feedQueue.sync { }
    }

    /// Park the feed queue until `gate` is signalled. Exists so a test can
    /// queue several transport calls and know they are pending *together* —
    /// the precondition seek coalescing is about. Never called in production.
    func blockFeedQueueForTesting(until gate: DispatchSemaphore) {
        feedQueue.async { gate.wait() }
    }

    // MARK: - Setup

    /// Same open pattern as `HLSRemuxer` / `SourceProbe`: the caller's headers
    /// ride the demux connection, dropped HTTP connections reconnect, and the
    /// analysis runs under the shared read caps (`SourceOpenTuning`) — over a
    /// network this open IS the wait the user sees.
    /// `role` is `.reopen` whenever a probe already opened this source: the
    /// fonts were read once, and this path does not render them anyway.
    private func openInput(role: SourceOpenTuning.OpenRole) throws {
        let started = ContinuousClock.now
        try openContext(role: role, budget: SourceOpenTuning.probeBudget)
        source?.firstOpen = ContinuousClock.now - started
        try describeInput()
    }

    /// The open alone — what a re-open repeats, without describing the source
    /// to the host again.
    private func openContext(role: SourceOpenTuning.OpenRole, budget: Duration) throws {
        guard let source else { throw Failure.notLoaded }
        // Publish before allocation, as on the original software path; stop()
        // reaches the permanent callback throughout open and analysis.
        let readGuard = ReadInterruptGuard()
        publish(readGuard)
        defer { readGuard.disarm() }
        _ = try SourceOpener.open(
            url: source.url, httpHeaders: source.httpHeaders, coordinatedHTTP: source.coordinatedHTTP,
            inputFactory: source.inputFactory,
            role: role, interruptGuard: readGuard, budget: budget, policy: .software,
            opened: { self.input = $0 }
        )
    }

    /// Make `readGuard` the one `stop()` trips — already tripped, if `stop()`
    /// has been and found none.
    private func publish(_ readGuard: ReadInterruptGuard) {
        let late = stateLock.withLock {
            interruptGuard = readGuard
            return stopRequested
        }
        if late { readGuard.cancel() }
    }

    /// Take over a probe's context: its guard, its description, and a read
    /// position the probe left wherever its reads ended (the interlace
    /// verification decodes a dozen frames). Playback starts at the head, so
    /// rewind and flush before the first packet is read.
    private func adoptInput(
        _ context: UnsafeMutablePointer<AVFormatContext>, from probed: ProbedSource
    ) throws {
        input = context
        adoptedSource = probed
        publish(probed.interruptGuard)
        // An expired probe budget latched AVERROR_EXIT in the AVIOContext and
        // the first read here would return it verbatim; the probe clears it,
        // but a context that travelled through other hands may not have been.
        if let pb = context.pointee.pb, pb.pointee.error < 0 {
            pb.pointee.error = 0
        }
        guard seekDemuxer(context, to: .zero) else {
            // A source that cannot rewind (a range-less HTTP server, a pipe)
            // would start wherever the probe's interlace verification left
            // it — the first frames of the film silently clipped. A fresh
            // open costs the round trip this path was meant to save, and is
            // the only way to start at the head there.
            teardownInput()
            try openInput(role: .reopen)
            return
        }
        try describeInput(using: probed.info)
    }

    /// Close the demux context (and release what travels with it) without
    /// touching decoders or sinks — the adopt-then-reopen fallback, and every
    /// recovery attempt.
    private func teardownInput() {
        let readGuard = stateLock.withLock { interruptGuard }
        if input != nil {
            withExtendedLifetime(readGuard) {
                avformat_close_input(&input)
            }
        }
        // Only now that the context is closed: its callbacks hold the input
        // unretained. The host keeps an adopted source's guard alive, so
        // dropping ours alone would not give its connection back.
        readGuard?.releaseHostInput()
        adoptedSource = nil
        stateLock.withLock { interruptGuard = nil }
    }

    /// Publish duration and the per-stream description off the open context,
    /// and allocate the read packet. `info` lets an adopted context reuse the
    /// probe's answer — which includes the verified interlace verdict that
    /// costs decoded frames and must not be paid twice.
    private func describeInput(using info: SourceInfo? = nil) throws {
        guard let context = input else { throw Failure.notLoaded }
        source?.streams = HLSRemuxer.streamSignatures(of: context)
        let known = context.pointee.duration
        if known != swift_AV_NOPTS_VALUE() {
            stateLock.withLock { storedDurationSeconds = Double(known) / Double(AV_TIME_BASE) }
        }

        // The probe's per-stream description, off this very context — track
        // menus and chapter markers for the host, plus the enumeration half of
        // audio selection. No interlace verification on a self-opened context:
        // that read consumes packets, and this context's read position is the
        // playback.
        let description = info ?? SourceProbe.describe(input: context)
        let selectable = description.audioTracks.filter { track in
            guard track.streamIndex < Int(context.pointee.nb_streams),
                  let stream = context.pointee.streams[track.streamIndex]
            else { return false }
            return avcodec_find_decoder(stream.pointee.codecpar.pointee.codec_id) != nil
        }
        stateLock.withLock {
            storedSourceInfo = description
            storedSelectableAudioTracks = selectable
        }
        if stateLock.withLock({ storedASSRendering }) == .libass {
            let tracks = ASSTrackSet(input: context)
            stateLock.withLock { storedASSTracks = tracks }
        }

        guard let allocated = av_packet_alloc() else {
            throw FFmpegError(code: -1, operation: "av_packet_alloc")
        }
        packet = allocated
    }

    private func makeDecoders() throws {
        guard let input else { throw Failure.notLoaded }

        let video = av_find_best_stream(input, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        if video >= 0, let stream = input.pointee.streams[Int(video)] {
            do {
                // Declared interlaced → run the deinterlacer. Routing only
                // sends *verified* interlaced sources here, so this mostly
                // agrees with the probe; when a host loads the pipeline
                // directly, `bwdif deint=interlaced` still passes progressive
                // frames through untouched, so over-engaging costs the
                // hardware route, never correctness.
                let declaredInterlaced = VideoTrackInfo.CodedFieldOrder(
                    stream.pointee.codecpar.pointee.field_order
                ).isInterlaced
                let startTime = stream.pointee.start_time
                videoDecoder = try SoftwareVideoDecoder(
                    codecpar: stream.pointee.codecpar,
                    timeBase: stream.pointee.time_base,
                    averageFrameRate: stream.pointee.avg_frame_rate,
                    realFrameRate: stream.pointee.r_frame_rate,
                    startTime: startTime == swift_AV_NOPTS_VALUE() ? nil : startTime,
                    allowHardware: allowHardwareDecode,
                    deinterlace: declaredInterlaced
                )
                videoStreamIndex = video
                timeline.attach(videoSink)
            } catch {
                // No decoder for this video codec in this build. Audio-only
                // playback of a video file is a poor experience but a better one
                // than a failed load, and `SoftwareDecoderAvailability` is how a
                // router avoids getting here in the first place.
                videoDecoder = nil
                videoStreamIndex = -1
            }
        }

        let audio = av_find_best_stream(input, AVMEDIA_TYPE_AUDIO, -1, video, nil, 0)
        if audio >= 0, let stream = input.pointee.streams[Int(audio)] {
            do {
                audioDecoder = try SoftwareAudioDecoder(
                    codecpar: stream.pointee.codecpar,
                    timeBase: stream.pointee.time_base
                )
                audioStreamIndex = audio
                stateLock.withLock { storedSelectedAudioStreamIndex = audio }
                timeline.attach(audioSink)
            } catch {
                audioDecoder = nil
                audioStreamIndex = -1
            }
        }

        guard videoDecoder != nil || audioDecoder != nil else {
            throw Failure.noDecodableStream
        }
        publishRouteDescription()
    }

    /// Both renderers pull on the same serial queue, so a callback can never run
    /// concurrently with the feed loop — it just re-enters it.
    private func startRequestingSamples() {
        if videoDecoder != nil {
            videoSink.requestSamples(on: feedQueue) { [weak self] in
                self?.pump()
            }
        }
        if audioDecoder != nil {
            audioSink.requestSamples(on: feedQueue) { [weak self] in
                self?.pump()
            }
        }
    }

    // MARK: - The feed loop

    /// One pass of drain-then-read. Always on `feedQueue`.
    private func pump() {
        guard !stopped else { return }
        if recovery != nil {
            // Nothing to read, but what is decoded still plays.
            drainPending()
            return
        }
        guard input != nil else { return }
        do {
            while !stopped {
                drainPending()

                let videoDepth = underMemoryPressure ? min(2, pacing.videoDepth) : pacing.videoDepth
                let audioDepth = underMemoryPressure ? min(8, pacing.audioDepth) : pacing.audioDepth
                let videoWantsMore = videoDecoder != nil && pendingVideo.count < videoDepth
                let audioWantsMore = audioDecoder != nil && pendingAudio.count < audioDepth
                guard videoWantsMore || audioWantsMore || reachedEOF else { return }

                // The bound on "read for whoever is still hungry": one stream's
                // queue may run ahead of its depth while we chase the other, but
                // not without limit — and for video the limit is BYTES, because
                // a frame count says nothing about what 4K costs.
                let videoByteCap = underMemoryPressure
                    ? pacing.maxPendingVideoBytes / 4
                    : pacing.maxPendingVideoBytes
                let videoCapped = pendingVideoBytes >= videoByteCap
                    || pendingVideo.count >= videoDepth * pacing.hardCapMultiplier
                let audioCapped = pendingAudio.count >= audioDepth * pacing.hardCapMultiplier

                if reachedEOF {
                    if videoTailPending, !videoCapped, let videoDecoder {
                        videoTailPending = try videoDecoder.receiveOneAtEOF(emit: acceptVideo)
                        publishRouteDescriptionIfChanged()
                        continue
                    }
                    if !videoTailPending, pendingVideo.isEmpty, pendingAudio.isEmpty {
                        scheduleEndedIfNeeded()
                    }
                    return
                }
                if videoCapped || audioCapped { return }

                try readAndDecodeOnePacket()
            }
        } catch {
            feedFailed(error)
        }
    }

    /// Hand each sink as much as it will take. Per-sink, so a full video
    /// renderer never blocks the audio renderer.
    private func drainPending() {
        while let next = pendingVideo.first, videoSink.isReadyForMoreSamples {
            videoSink.enqueue(next)
            pendingVideo.removeFirst()
            pendingVideoBytes = max(0, pendingVideoBytes - Self.decodedByteCount(of: next))
            let pts = CMSampleBufferGetPresentationTimeStamp(next)
            // Only under a running clock: paused, and through a seek's refill,
            // the clock is parked and nothing can be late.
            if timeline.rate != 0,
               let notice = lateVideoFrames.record(presentationTime: pts, clock: timeline.currentTime) {
                PrismCoreLog.notice(notice)
            }
            if pts.isValid, !lastEnqueuedVideoPTS.isValid || pts > lastEnqueuedVideoPTS {
                lastEnqueuedVideoPTS = pts
            }
            let end = Self.presentationEnd(of: next)
            if end.isValid, !lastEnqueuedVideoEnd.isValid || end > lastEnqueuedVideoEnd {
                lastEnqueuedVideoEnd = end
            }
        }
        while let next = pendingAudio.first, audioSink.isReadyForMoreSamples {
            let delivered: CMSampleBuffer
            do { delivered = try AudioDelay.shifted(next, seconds: audioDelaySeconds) }
            catch { fail(error); return }
            audioSink.enqueue(delivered)
            pendingAudio.removeFirst()
            let end = Self.presentationEnd(of: delivered)
            if end.isValid, !lastEnqueuedAudioEnd.isValid || end > lastEnqueuedAudioEnd {
                lastEnqueuedAudioEnd = end
            }
        }
    }

    private func appendPendingVideo(_ sampleBuffer: CMSampleBuffer) {
        pendingVideo.append(sampleBuffer)
        pendingVideoBytes += Self.decodedByteCount(of: sampleBuffer)
    }

    private func clearPendingVideo() {
        pendingVideo.removeAll()
        pendingVideoBytes = 0
    }

    /// What a decoded frame costs in memory: the pixel buffer's planes as
    /// allocated (stride × height, so padding counts — it is real memory).
    /// Falls back to width × height × 1.5 for a buffer with no image (never
    /// the case on this path, but the cap must not become zero if it were).
    private static func decodedByteCount(of sampleBuffer: CMSampleBuffer) -> Int {
        guard let image = CMSampleBufferGetImageBuffer(sampleBuffer) else { return 0 }
        if CVPixelBufferIsPlanar(image) {
            var total = 0
            for plane in 0..<CVPixelBufferGetPlaneCount(image) {
                total += CVPixelBufferGetBytesPerRowOfPlane(image, plane)
                    * CVPixelBufferGetHeightOfPlane(image, plane)
            }
            if total > 0 { return total }
        }
        let rowBytes = CVPixelBufferGetBytesPerRow(image)
        if rowBytes > 0 { return rowBytes * CVPixelBufferGetHeight(image) }
        return CVPixelBufferGetWidth(image) * CVPixelBufferGetHeight(image) * 3 / 2
    }

    /// PTS + duration, or the PTS alone when the buffer carries no duration.
    private static func presentationEnd(of sampleBuffer: CMSampleBuffer) -> CMTime {
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        guard pts.isValid else { return .invalid }
        return duration.isValid && duration > .zero ? pts + duration : pts
    }

    // MARK: - End of playout

    /// Every buffer is with the renderers; `.ended` must still wait until the
    /// speaker has finished the last one. Firing it on the last enqueue — as
    /// this pipeline once did — cut off roughly the renderer's queue depth of
    /// audio, half a second on AAC, because hosts tear down on `.ended`. So
    /// the synchronizer is asked to call back when its clock reaches the last
    /// presentation end, and only that callback flips the state.
    private func scheduleEndedIfNeeded() {
        guard state != .ended, endObserver == nil else { return }
        var end: CMTime = lastEnqueuedVideoEnd
        if lastEnqueuedAudioEnd.isValid, !end.isValid || lastEnqueuedAudioEnd > end {
            end = lastEnqueuedAudioEnd
        }
        guard end.isValid else {
            // Nothing was ever enqueued (an empty source): there is no
            // presentation to wait for.
            setState(.ended)
            return
        }
        let generation = endGeneration
        endObserver = timeline.observeBoundary(end, on: feedQueue) { [weak self, end] in
            guard let self, !self.stopped, self.endGeneration == generation else { return }
            self.endObserver = nil
            // A seek in between cancelled the observer, so reaching here
            // means the same run reached its end.
            self.timeline.setRate(0, time: end)
            self.setState(.ended)
        }
    }

    private func cancelEndObserver() {
        endGeneration &+= 1
        if let endObserver {
            timeline.cancelBoundaryObserver(endObserver)
        }
        endObserver = nil
    }

    // MARK: - Memory pressure

    /// Shrink under pressure instead of being killed under it. The pending
    /// window drops to the minimum that still decouples the renderers, and the
    /// pixel pool returns its idle buffers — those are the two allocations
    /// this pipeline owns that are not already bounded by the renderers.
    private func installMemoryPressureSource() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical, .normal], queue: feedQueue
        )
        source.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            let event = source.data
            if event.contains(.critical) || event.contains(.warning) {
                self.underMemoryPressure = true
                self.videoDecoder?.releaseIdlePixelBuffers()
            } else if event.contains(.normal) {
                self.underMemoryPressure = false
                // Depth is back; the next pull refills it.
                self.pump()
            }
        }
        source.activate()
        memoryPressureSource = source
    }

    // MARK: - Renderer failure

    /// A renderer that failed (the app came back from the background with its
    /// decode session gone, a `requiresFlushToResumeDecoding` on the display
    /// layer, an audio route change the renderer did not survive) shows black
    /// or goes silent for good unless it is flushed and re-fed — the samples
    /// it holds are not coming back. Recover by flushing everything, seeking
    /// to where the clock is, and priming again as a `seek` would; give up
    /// after three in ten seconds, because a renderer that fails on every
    /// re-prime is telling us something a fourth attempt will not fix.
    private func recoverRenderers() {
        guard input != nil, !stopped, storedStateIsResumable else { return }
        let now = ContinuousClock.now
        rendererRecoveries.removeAll { now - $0 > .seconds(10) }
        rendererRecoveries.append(now)
        guard rendererRecoveries.count <= 3 else {
            fail(Failure.rendererFailed)
            return
        }
        let resumeAt = timeline.currentTime.isValid ? timeline.currentTime : anchorTime
        performSeek(to: resumeAt, forceRefill: true)
    }

    private func observeRendererFailures() {
        videoSink.observeFailure(on: feedQueue) { [weak self] in self?.recoverRenderers() }
        audioSink.observeFailure(on: feedQueue) { [weak self] in self?.recoverRenderers() }
    }

    private func readAndDecodeOnePacket() throws {
        guard let input, let packet else { return }

        let readResult = demuxRead(input, packet)
        // Some demuxers (mov) answer a failed read with a plain EOF, which
        // ended the film wherever the connection dropped; the I/O context
        // still has the error latched.
        let readError = min(0, input.pointee.pb?.pointee.error ?? 0)
        if readResult == swift_AVERROR_EOF(), readError == 0 {
            reachedEOF = true
            // A container that never stated its duration has now been read to
            // the end, and the furthest packet end IS the duration — the one
            // moment the pipeline can stop answering nil honestly (#58).
            if maxSeenPacketEndSeconds > 0,
               stateLock.withLock({ storedDurationSeconds == nil }) {
                stateLock.withLock { storedDurationSeconds = maxSeenPacketEndSeconds }
            }
            // Drain the decoders: a frame-threaded decoder holds several frames
            // at EOF, and they are real picture. Audio's tail is a few small
            // buffers; video's is pulled a frame at a time by `pump`, under
            // the byte cap.
            videoTailPending = videoDecoder != nil
            try audioDecoder?.decode(nil, emit: acceptAudio)
            return
        }
        if readResult < 0 {
            if readResult == swift_AVERROR_INVALIDDATA(), readError == 0 {
                // Refused bytes, not missing ones: the next call reads on past
                // them. Re-opening would only lead back to the same place.
                try demuxCorruption.skip(readResult, "av_read_frame")
                return
            }
            throw SourceReadFailure(underlying: sourceFailure(behind: FFmpegError(
                code: readResult == swift_AVERROR_EOF() ? readError : readResult, operation: "av_read_frame"
            )))
        }
        demuxCorruption.endRun()
        defer { av_packet_unref(packet) }
        noteReadProgress(of: packet, in: input)

        // The duration is knowledge, not a constant: the header may not have
        // carried one at `load`, and libavformat can learn it later. While the
        // answer is still nil, keep looking — one comparison per packet, and
        // it stops mattering the moment either source of truth lands (#58).
        if stateLock.withLock({ storedDurationSeconds == nil }) {
            let known = input.pointee.duration
            if known != swift_AV_NOPTS_VALUE(), known > 0 {
                stateLock.withLock { storedDurationSeconds = Double(known) / Double(AV_TIME_BASE) }
            }
            let streamIndex = Int(packet.pointee.stream_index)
            if packet.pointee.pts != swift_AV_NOPTS_VALUE(),
               streamIndex < Int(input.pointee.nb_streams),
               let stream = input.pointee.streams[streamIndex] {
                let end = Double(packet.pointee.pts + max(packet.pointee.duration, 0))
                    * av_q2d(stream.pointee.time_base)
                if end > maxSeenPacketEndSeconds { maxSeenPacketEndSeconds = end }
            }
        }

        if let stream = input.pointee.streams[Int(packet.pointee.stream_index)],
           let kind = SubtitleRenditionSet.kind(for: stream.pointee.codecpar.pointee.codec_id) {
            subtitleCues.ingest(packet, timeBase: stream.pointee.time_base, kind: kind,
                                // On the source axis the store prunes on: a delayed cue
                                // is still on screen until its end plus the delay.
                                currentTime: clockAnchored
                                    ? CMTimeGetSeconds(timeline.currentTime) - subtitleDelaySeconds : .nan,
                                playResolution: SubtitleRenditionSet.playResolution(of: stream.pointee.codecpar, kind: kind),
                                assHeader: kind == .ass ? assHeader(for: stream) : nil,
                                movText: kind == .movText ? movTextDescription(for: stream) : nil)
            if kind == .ass { stateLock.withLock { storedASSTracks }?.ingest(packet) }
        }

        switch Int32(packet.pointee.stream_index) {
        case videoStreamIndex:
            try videoDecoder?.decode(packet, emit: acceptVideo)
            publishRouteDescriptionIfChanged()
        case audioStreamIndex:
            try audioDecoder?.decode(packet, emit: acceptAudio)
        default:
            break   // a stream we didn't select (second audio track, subtitles)
        }
    }

    /// Tell the recovery policy once reading is well past where it last failed
    /// (see `readFront`).
    private func noteReadProgress(
        of packet: UnsafeMutablePointer<AVPacket>, in input: UnsafeMutablePointer<AVFormatContext>
    ) {
        let index = packet.pointee.stream_index
        guard index == videoStreamIndex || index == audioStreamIndex, packet.pointee.pts != swift_AV_NOPTS_VALUE(),
              let stream = input.pointee.streams[Int(index)] else { return }
        let seconds = Double(packet.pointee.pts) * av_q2d(stream.pointee.time_base)
        readFront = max(readFront, seconds)
        if seconds > progressMark { recoveryPolicy.noteProgress() }
    }

    private func assHeader(for stream: UnsafeMutablePointer<AVStream>) -> ASSScriptHeader? {
        if let cached = assHeaders[stream.pointee.index] { return cached }
        let parsed = SubtitleRenditionSet.assHeader(of: stream.pointee.codecpar)
        if let parsed { assHeaders[stream.pointee.index] = parsed }
        return parsed
    }

    private func movTextDescription(for stream: UnsafeMutablePointer<AVStream>) -> TextSubtitleConverter.MovTextDescription? {
        if let cached = movTextDescriptions[stream.pointee.index] { return cached }
        let parsed = SubtitleRenditionSet.movTextDescription(of: stream.pointee.codecpar)
        if let parsed { movTextDescriptions[stream.pointee.index] = parsed }
        return parsed
    }

    private func acceptVideo(_ sampleBuffer: CMSampleBuffer) throws {
        // A track switch's rewind re-decodes frames the renderer already
        // holds; re-enqueuing them would make the video path a participant in
        // an audio-only operation. Drop up to the watermark, then stand down.
        if discardVideoUpTo.isValid {
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            if pts.isValid, pts <= discardVideoUpTo {
                // A seek's window is bounded: a keyframe further before the
                // target than the cap means decoding seconds of picture
                // nobody sees, on exactly the codecs (MPEG-2 broadcast, VC-1)
                // where CPU decode is slowest. Then show from the keyframe —
                // late, but at once. Decided on the FIRST decoded frame, so a
                // too-long window costs nothing before it is abandoned. A
                // track switch's window is never bounded: those frames ARE on
                // screen already.
                if seekDiscardOrigin == nil { seekDiscardOrigin = pts }
                if discardIsBounded, let origin = seekDiscardOrigin,
                   CMTimeGetSeconds(discardVideoUpTo - origin) > pacing.maxSeekDiscardSeconds {
                    discardVideoUpTo = .invalid
                    discardAudioBefore = .invalid
                } else {
                    return
                }
            } else {
                discardVideoUpTo = .invalid
            }
        }
        anchorClock(on: sampleBuffer)
        appendPendingVideo(sampleBuffer)
    }

    private func acceptAudio(_ sampleBuffer: CMSampleBuffer) throws {
        // The switch's rewind lands on a keyframe before the clock's present;
        // the new track's audio from that gap must not reach the renderer
        // (late while playing, a stale burst on resume while paused).
        if discardAudioBefore.isValid {
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let duration = CMSampleBufferGetDuration(sampleBuffer)
            let end = duration.isValid ? pts + duration : pts
            if end.isValid, end <= discardAudioBefore { return }
            discardAudioBefore = .invalid
        }
        // Video anchors the clock when there is video: starting the clock at an
        // audio buffer that precedes the first frame (common — audio leads in
        // most interleaves) would put the first frames in the clock's past.
        if videoDecoder == nil {
            anchorClock(on: sampleBuffer)
        }
        pendingAudio.append(sampleBuffer)
    }

    /// Park the master clock on the first buffer of a run (load, or after a
    /// seek). Rate stays where it is: `play()` starts it, and a seek that was
    /// playing restarts it once the queues are refilled.
    private func anchorClock(on sampleBuffer: CMSampleBuffer) {
        guard !clockAnchored else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard time.isValid else { return }
        anchorTime = time
        clockAnchored = true
        timeline.setRate(0, time: time)
    }

    private var storedStateIsResumable: Bool {
        switch state {
        case .paused, .playing: return true
        case .idle, .loading, .ended, .failed: return false
        }
    }

    private func fail(_ error: any Error) {
        // A read or decode error ends the session: the renderers keep whatever
        // they were given (so the last second still plays out) and the state
        // tells the host to route elsewhere. A re-open still on its timer must
        // not bring the session back after that.
        recovery = nil
        videoSink.stopRequestingSamples()
        audioSink.stopRequestingSamples()
        timeline.setRate(0, time: timeline.currentTime)
        stateLock.withLock { storedFailureError = error }
        setState(.failed)
    }

    /// The terminal error, if any. Polled by a host that saw `.failed`.
    /// Behind `stateLock`: `fail` is not necessarily the last write — a
    /// memory-pressure `.normal` re-pumps a failed pipeline, and a second
    /// read error would overwrite the error while the host is reading it.
    public var failureError: (any Error)? { stateLock.withLock { storedFailureError } }
    private var storedFailureError: (any Error)?

    // MARK: - Teardown

    private func teardown() {
        recovery = nil
        source = nil
        cancelEndObserver()
        subtitleCues.reset()
        assHeaders = [:]
        movTextDescriptions = [:]
        assIndexPrimed = false
        stateLock.withLock {
            storedSelectedSubtitleStreamIndex = nil
            storedASSTracks = nil
        }
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        videoDecoder?.close()
        videoDecoder = nil
        audioDecoder?.close()
        audioDecoder = nil
        publishRouteDescription()
        clearPendingVideo()
        pendingAudio.removeAll()
        timeline.detach(videoSink)
        timeline.detach(audioSink)
        if packet != nil {
            av_packet_free(&packet)
        }
        // The guard's callback runs on the teardown reads too (a tail request
        // being torn down), and it holds an unretained pointer — this keeps
        // the guard alive through the close.
        teardownInput()
        videoStreamIndex = -1
        audioStreamIndex = -1
        stateLock.withLock { storedSelectedAudioStreamIndex = -1 }
    }

    private func setState(_ newState: State) {
        let changed: Bool = stateLock.withLock {
            guard storedState != newState else { return false }
            storedState = newState
            return true
        }
        guard changed else { return }
        onStateChange?(newState)
    }
}

import Foundation
import Libavformat
import Libavcodec
import Libavutil

/// One HLS **alternate audio rendition**: its own fMP4 segment writer, its own
/// media playlist, its own subdirectory (`audio0/index.m3u8`, `audio0/init.mp4`,
/// `audio0/seg00000.m4s`, …).
///
/// Why a rendition per track instead of muxing several audio traks into the
/// video's own segments: in-band alternates are only reachable through a
/// URI-less `EXT-X-MEDIA`, which HLS defines as "this rendition is inside the
/// variant" — one group, one muxed track, and AVFoundation gets no honest way to
/// switch. A demuxed rendition is the shape HLS was designed for: AVPlayer
/// fetches only the audio the user selected (a five-language MKV stops costing
/// five times the audio bandwidth), and each track keeps its own init segment,
/// which is what lets an AAC track and an AC3 track coexist at all.
///
/// The remuxer drives the cuts — this type never decides a boundary, it is told
/// one (see `cut(durationSeconds:)`), so every rendition is segmented on the
/// *video's* boundaries and the presentation stays comparable across renditions.
final class AudioRenditionWriter {

    /// Where the audio bits come from.
    let route: HLSRemuxer.AudioRoute
    /// What the probe said about the source track — the metadata the master
    /// playlist's `NAME` / `LANGUAGE` / `CHANNELS` come from.
    let track: AudioTrackInfo

    /// `audio0`, `audio1`, … — both the on-disk directory and the URI prefix.
    let directoryName: String
    private let ordinal: Int
    private let directory: URL

    private var writer = FMP4SegmentWriter()
    var audioDelaySeconds: Double = 0
    /// The remux's session-wide tally, handed to every writer this rendition
    /// builds. Set by the remuxer.
    var timestampRepairs: TimestampRepairLedger?
    /// Planned (demand-driven) mode: the playlist was written complete
    /// upfront from the segment plan — cuts write FILES only.
    private var plannedMode = false
    /// Read by a sequential session's `SequentialWindow`, which moves the
    /// front of every playlist together.
    let playlist: MediaPlaylistWriter
    private var bridge: RenditionEncoder?
    var onBridgeProgress: ((AudioBridgeProgress) -> Void)?
    /// A `.bridge` route over TrueHD Atmos that renders its heights (`HeightsBridge`) instead
    /// of bridging its bed. Cleared when the renderer cannot be built — before the master is
    /// written, so the track is declared as what it will really be.
    private(set) var rendersHeights: Bool
    /// The loudspeaker layout a heights rendition renders into.
    let heightsLayout: HeightsLayout
    /// How a heights rendition delivers its layout: APAC, or LPCM in an `ipcm` track.
    let heightsOutput: HeightsOutput
    /// The renderer's report of what is playing. Set by the remuxer.
    var onObjectAudio: ((ObjectAudioDelivery, String?) -> Void)?
    /// The APAC encoder's cookie, for the sample entry the init segment gets (`.apac` only:
    /// movenc writes the `ipcm` entry itself).
    private var heightsCookie: Data?
    /// Set once the master has read this rendition's description: from then on its codec is
    /// a promise to the player, and `rendersHeights` may no longer fall back to another one.
    private var codecDeclared = false
    /// Tests only: builds the heights encoder in place of `HeightsBridge`.
    var heightsBridgeFactoryForTesting: ((UnsafeMutablePointer<AVStream>) throws -> RenditionEncoder)?
    /// The encoder a `.bridge` route asks for. A boost rendition keeps the
    /// compressed default: it is a derived extra whose point is
    /// intelligibility, not fidelity.
    private let bridgeTarget: AVCodecID
    /// Night mode and the channel cap, for the bridge this rendition builds.
    private let bridgeProcessing: BridgedAudioProcessing
    private var outputIndex: Int32 = 0
    private var segmentIndex = 0
    /// Boundary time that had no audio bytes to carry (see `cut`). Rolled into
    /// the next segment's `EXTINF` so the rendition's total duration keeps
    /// matching the video's.
    private var pendingDuration: Double = 0

    /// `complexity_index_type_a` sniffed out of this track's first readable
    /// E-AC-3 syncframe, for the `dec3` box the muxer writes without it.
    ///
    /// Read from the bitstream rather than assumed from the probe's
    /// `isObjectAudio`: the probe knows the track *claims* Atmos, but the index
    /// is a number only the frame carries, and the box needs the number.
    private var atmosComplexityIndex: Int?
    /// Stop paying for the walk once the question is settled — answered, or
    /// asked of `atmosSniffPacketBudget` frames without one.
    private var atmosSniffDone = false
    /// Frames the walk may read before it accepts "no JOC here" as the answer.
    /// A partial first frame is normal, so one packet is not enough to conclude
    /// anything; ~24 E-AC-3 frames is under a second of audio and the walk is
    /// bytes, not decode.
    private static let atmosSniffPacketBudget = 24
    private var atmosSniffPacketsRead = 0
    /// Reports the settled question to the remux, once. Set by the remuxer.
    var onObjectAudioSettled: ((ObjectAudioFinding) -> Void)?
    /// Whether AudioToolbox plays this track's JOC as silence — created only
    /// once the sniff found JOC, fed until the init is written, decided there
    /// (`SilentJOCProbe`). `nil` for every other track, which is never decoded.
    private var silentJOCProbe: SilentJOCProbe?
    /// This track's packets past the ones written so far, for a probe the head
    /// segment left undecided. Set by the remuxer, which owns the demuxer.
    var silentJOCLookahead: SilentJOCProbe.Lookahead?

    static let initFileName = "init.mp4"

    /// Planned mode only: the outcome of a boundary for this rendition —
    /// `produced == false` means it had no audio and the slot keeps its
    /// index empty (see `cut`), which the remuxer relays to the demand seam
    /// so a fetch of it is a fast 404 rather than a 15 s pending wait;
    /// `true` clears that mark, because a re-anchor can land audio in a slot
    /// the first pass found empty.
    var onPlannedSegment: ((_ index: Int, _ produced: Bool) -> Void)?

    /// Lazy renditions (dialogue boost, and every bridged track that is not
    /// the DEFAULT one — see `HLSRemuxer.audioProduction`) are DECLARED at
    /// open but PRODUCED only once a fetch under `audioN/` says someone
    /// selected them — the same pattern as OCR subtitles
    /// (`SubtitleRenditionSet.noteSegmentDemand`). Until then the bridge
    /// (decoder + filter + encoder + resampler + FIFO) does not exist and the
    /// copy loop's `write` is a no-op, so a session pays nothing for the two
    /// boost levels the host always requests, nor for the three or four
    /// TrueHD / DTS tracks of a UHD remux nobody is listening to. `arm()` is
    /// called from the server's thread, hence the lock; the producer applies
    /// it at the next safe point.
    let isLazy: Bool
    /// Whether the producer may stop this rendition again once AVPlayer has
    /// left it (`requestSuspend`): every rendition that encodes, in the
    /// planned shape (`HLSRemuxer.audioSuspendable`). A bridged DEFAULT the
    /// viewer switched away from used to be encoded for the rest of the film
    /// next to the track they switched to — exactly twice the encoder, measured
    /// at 9.9 s of CPU instead of 5.1 s per 150 s of 4K. Suspended, it is a
    /// dormant lazy rendition again, and the next fetch under its directory
    /// re-arms it through `arm()` like any first selection.
    let isSuspendable: Bool
    private let armLock = NSLock()
    /// Whether someone wants this rendition produced: set from the start for
    /// an eager one, by `arm()` for a lazy one, cleared by `requestSuspend`.
    /// The producer reads it at its safe points (`open`, a cut, a re-anchor).
    private var wanted: Bool
    /// The lock's copy of "not producing", committed by the producer under
    /// the same lock that `arm()` reads it in. That is what lets `arm()` tell
    /// a suspension the producer already applied (re-anchor needed) from one
    /// it has not reached yet (nothing to do: production never stopped).
    private var dormant: Bool
    /// Suspensions applied and resumptions after one, for the diagnostic
    /// report — a field log has to show it happened.
    private var suspensions = 0
    private var resumptions = 0
    /// Switched off after an error (`disable`). Terminal: nothing arms it again.
    private var failed = false
    /// Segment fetches under this directory still waiting for their file,
    /// index → count (`beginWait`/`endWait`). Under `armLock` with `wanted`:
    /// a rendition somebody waits on is wanted by definition, and a re-arm
    /// anchors at the lowest of them — a join anchored at whichever wait woke
    /// first skipped the one below it, which then timed out.
    private var pendingWaits: [Int: Int] = [:]
    /// Whether the muxer (and bridge) currently exist. Always true for an
    /// eager rendition after `open` until a suspension; a lazy one turns it
    /// on when the producer honours the arm request.
    private(set) var isProducing = false
    /// The encoder's negotiated channel count, learned at `open` from a
    /// bridge that is built and torn down again — `CHANNELS` in the master
    /// has to be right before the first fetch, but the bridge itself need
    /// not exist for that.
    private var negotiatedChannelCount: Int?
    /// The encoder that answered the same negotiation, for `CODECS`: the
    /// build's default target is what a bridge asks for, but the probe is
    /// what actually opened.
    private var negotiatedCodecName: String?

    init(
        route: HLSRemuxer.AudioRoute, track: AudioTrackInfo, ordinal: Int, parent: URL,
        lazy: Bool = false,
        suspendable: Bool = false,
        bridgeTarget: AVCodecID = AudioBridge.defaultTargetCodec,
        rendersHeights: Bool = false,
        heightsLayout: HeightsLayout = .atmos7_1_4,
        heightsOutput: HeightsOutput = .apac,
        bridgeProcessing: BridgedAudioProcessing = .init()
    ) {
        self.bridgeProcessing = bridgeProcessing
        self.route = route
        self.heightsLayout = heightsLayout
        self.heightsOutput = heightsOutput
        self.rendersHeights = rendersHeights && route.mode == .bridge
        switch route.mode {
        case .bridge: self.bridgeTarget = bridgeTarget
        // AAC-LC stereo: what every headphone route decodes, at a third of
        // the bit rate an EAC3 stereo stream would ask.
        case .headphones: self.bridgeTarget = AV_CODEC_ID_AAC
        case .streamCopy, .boost: self.bridgeTarget = AudioBridge.defaultTargetCodec
        }
        self.track = track
        self.ordinal = ordinal
        self.isLazy = lazy
        self.isSuspendable = suspendable
        self.wanted = !lazy
        self.dormant = lazy
        self.directoryName = "audio\(ordinal)"
        self.directory = parent.appendingPathComponent(directoryName, isDirectory: true)
        self.playlist = MediaPlaylistWriter(directory: directory, initFileName: Self.initFileName)
    }

    /// A fetch under this rendition's directory: the demand that turns a
    /// lazy (or suspended) rendition on. Returns `true` when this call needs
    /// production re-anchored so the rendition joins with a whole first
    /// segment; `false` for an eager rendition, one already wanted, and one
    /// whose suspension the producer has not applied yet — it never stopped,
    /// so there is nothing to rejoin. Server-thread safe.
    func arm() -> Bool {
        guard isLazy || isSuspendable else { return false }
        return armLock.withLock {
            if wanted || failed { return false }
            wanted = true
            return dormant
        }
    }

    /// AVPlayer has left this rendition (`AudioDemandTracker`): stop
    /// producing it at the producer's next safe point. Returns `true` when
    /// this call is the one that withdrew it. Idempotent; a no-op for a
    /// rendition that cannot be suspended. Server-thread safe.
    @discardableResult
    func requestSuspend() -> Bool {
        guard isSuspendable else { return false }
        return armLock.withLock {
            // Not while a fetch waits for one of its segments: stopping it
            // then is what left a re-armed join without the segment below.
            guard wanted, pendingWaits.isEmpty else { return false }
            wanted = false
            return true
        }
    }

    /// A segment fetch under this directory starts waiting for `index`
    /// (registered before it can arm the rendition). Balanced by `endWait`
    /// on every exit — served, timed out, cancelled. Server-thread safe.
    func beginWait(index: Int) {
        armLock.withLock { pendingWaits[index, default: 0] += 1 }
    }

    func endWait(index: Int) {
        armLock.withLock {
            guard let count = pendingWaits[index] else { return }
            pendingWaits[index] = count > 1 ? count - 1 : nil
        }
    }

    /// The lowest segment a fetch is still waiting for — where a (re-)arm
    /// must join so every pending wait is produced. `nil` when none waits.
    var lowestPendingWait: Int? {
        armLock.withLock { pendingWaits.keys.min() }
    }

    /// Whether the rendition is wanted (armed) — not the same as producing:
    /// the producer opens or suspends it at the next safe point.
    var isArmed: Bool {
        armLock.withLock { wanted }
    }

    /// `(suspensions, resumptions)` so far — what the diagnostic report shows.
    var suspensionCounts: (suspended: Int, resumed: Int) {
        armLock.withLock { (suspensions, resumptions) }
    }

    /// Producer thread, at a boundary (after a cut, or before a re-anchor):
    /// apply a suspension `requestSuspend` asked for. Returns `true` when the
    /// rendition stopped here. The bridge goes (it is the cost), and the
    /// muxer with it; the init and every segment already on disk stay
    /// servable. What is not on disk any more is what a dormant lazy
    /// rendition lacks too, and the fetch that wants it re-arms production.
    @discardableResult
    func suspendIfUnwanted() -> Bool {
        guard isSuspendable, isProducing else { return false }
        let stop = armLock.withLock { () -> Bool in
            if wanted { return false }
            dormant = true
            suspensions += 1
            return true
        }
        guard stop else { return false }
        // Kept for the master's `CODECS` / `CHANNELS`, which read the bridge
        // when there is one and these when there is not.
        if let bridge {
            negotiatedChannelCount = bridge.outputChannelCount
            negotiatedCodecName = bridge.outputCodecName
        }
        close()
        writer = FMP4SegmentWriter()
        isProducing = false
        PrismCoreLog.notice("audio rendition \(directoryName) (#\(track.streamIndex)) suspended: the player left it")
        return true
    }

    /// Whether `disable` switched this rendition off.
    var hasFailed: Bool { armLock.withLock { failed } }

    /// Whether the player can have this rendition's init segment.
    var hasServedInit: Bool { servedTimelineBase != nil }

    /// Producer thread: stop this rendition for good after an error in it.
    ///
    /// From here on it is a dormant rendition that cannot be armed, so every
    /// boundary and re-anchor still passes through it — its indexes stay
    /// aligned and what it already wrote stays servable — while nothing in it
    /// can fail again. `HLSRemuxer.run` is the only caller, and tells the
    /// demand side and the host.
    func disable() {
        // Kept for a master that may still be rewritten (`suspendIfUnwanted`).
        if let bridge {
            negotiatedChannelCount = bridge.outputChannelCount
            negotiatedCodecName = bridge.outputCodecName
        }
        close()
        writer = FMP4SegmentWriter()
        isProducing = false
        silentSlots.removeAll()
        armLock.withLock {
            failed = true
            wanted = false
            dormant = true
        }
        // An EVENT playlist that only stops growing looks live, and AVPlayer
        // polls a live playlist it is stuck on; one that ended just ends.
        // Best effort: the rendition is lost either way.
        if !plannedMode { try? playlist.finish() }
    }

    /// Create the rendition's directory, its muxer and — for a bridged track —
    /// its encoder. Must run before the master playlist is written: a bridged
    /// rendition's declared codec and channel count come from the encoder that
    /// only exists after this call.
    func open(input: UnsafeMutablePointer<AVFormatContext>, restart: Bool = false) throws {
        // Not even the probe bridge below: it is what may have failed.
        if hasFailed { return }
        // Once: a re-anchor goes through `reanchor`, which keeps the directory
        // (and the bridge) and only rebuilds the muxer.
        if !directoryCreated {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            directoryCreated = true
        }

        let index = Int32(track.streamIndex)
        // Decided and committed under one lock with `arm()`'s read of
        // `dormant`: a suspension landing between a separate check and the
        // commit would leave a wanted rendition dormant with nothing left to
        // re-anchor it.
        let produce = armLock.withLock { () -> Bool in
            if !wanted, !dormant {
                dormant = true
                if isProducing { suspensions += 1 }
            }
            return wanted
        }
        if !produce {
            // Declared, not produced. The bridge is built once so that the
            // eligibility checks (a stereo track has no centre to favour, a
            // build without the encoder) fail HERE — where the caller skips
            // the rendition — rather than after the master has promised it,
            // and so `CHANNELS` can be read off the negotiated layout; then
            // it is released again. Nothing else exists until `arm()`. A
            // suspended rendition lands here too, its negotiation kept.
            if negotiatedChannelCount == nil, route.mode != .streamCopy {
                if let probeBridge = try makeBridge(input.pointee.streams[Int(index)]!) {
                    negotiatedChannelCount = probeBridge.outputChannelCount
                    negotiatedCodecName = probeBridge.outputCodecName
                    probeBridge.close()
                }
            }
            isProducing = false
            return
        }

        if route.mode != .streamCopy, bridge == nil {
            bridge = try makeBridge(input.pointee.streams[Int(index)]!)
            bridge?.onProgress = onBridgeProgress
        }
        try openMuxer(input: input, restart: restart)
    }

    private var directoryCreated = false

    /// The rendition's encoder: the heights renderer when this route renders heights and it
    /// can be built here, otherwise FFmpeg's bridge — so a renderer that cannot exist (an OS
    /// without the APAC encoder, a build without the library) costs the heights, never the
    /// track.
    ///
    /// Only before the master has declared the rendition (`codecDeclared`). After that the
    /// rendition IS `apac` — its init segment may already be in the player — and a rebuild
    /// that fails (a resume after suspension, a re-anchor after EOF) must not hand it EAC3 or
    /// FLAC fragments under that entry: it returns nil, the rendition produces nothing until a
    /// later re-anchor builds the encoder again, and the video plays on (review r2).
    private func makeBridge(_ inStream: UnsafeMutablePointer<AVStream>) throws -> RenditionEncoder? {
        if rendersHeights {
            do {
                if let factory = heightsBridgeFactoryForTesting { return try factory(inStream) }
                guard #available(macOS 26.0, iOS 26.0, tvOS 26.0, visionOS 26.0, *) else {
                    throw HeightsUnavailable.operatingSystem
                }
                let heights = try HeightsBridge(
                    codecpar: inStream.pointee.codecpar, timeBase: inStream.pointee.time_base, layout: heightsLayout,
                    output: heightsOutput
                )
                if heightsOutput == .apac { heightsCookie = heights.magicCookie }
                heights.onObjectAudio = { [weak self] delivery, why in self?.onObjectAudio?(delivery, why) }
                return heights
            } catch where codecDeclared {
                PrismCoreLog.notice("audio rendition \(directoryName) (#\(track.streamIndex)): heights encoder could not be rebuilt (\(error)); silent until the next re-anchor")
                onObjectAudio?(.notPreserved, "\(error)")
                return nil
            } catch {
                PrismCoreLog.notice("audio rendition \(directoryName) (#\(track.streamIndex)): heights unavailable (\(error)); bridging the bed")
                rendersHeights = false
            }
        }
        return try AudioBridge(
            codecpar: inStream.pointee.codecpar,
            timeBase: inStream.pointee.time_base,
            // mp4/mov is a global-header muxer: the encoder's extradata
            // belongs in codecpar, not in-band.
            globalHeader: true,
            // Nil for a plain bridge; a boost rendition's bridge carries
            // the centre-favouring filter between decode and re-encode.
            dialogueBoost: route.mode.dialogueBoostLevel,
            virtualizesForHeadphones: route.mode == .headphones,
            targetCodec: bridgeTarget,
            processing: bridgeProcessing
        )
    }

    private enum HeightsUnavailable: Error { case operatingSystem }

    /// The muxer alone, described from the bridge when there is one — the
    /// part of `open` a re-anchor repeats.
    private func openMuxer(input: UnsafeMutablePointer<AVFormatContext>, restart: Bool) throws {
        writer.audioDelaySeconds = audioDelaySeconds
        writer.timestampRepairs = timestampRepairs
        writer.servedTimelineBase = servedTimelineBase
        let index = Int32(track.streamIndex)
        let plan: FMP4SegmentWriter.StreamPlan
        if let bridge {
            plan = .init(inputIndex: index, language: sourceLanguage) { outStream in
                try bridge.configure(outputStream: outStream)
            }
        } else if rendersHeights {
            // A declared heights rendition without its encoder: the same stand-in stream, so
            // the muxer still describes the entry the served init carries.
            plan = .init(inputIndex: index, language: sourceLanguage) { outStream in
                if self.heightsOutput == .lpcm {
                    try LPCMSampleEntry.configure(outputStream: outStream, layout: self.heightsLayout)
                } else {
                    try APACSampleEntry.configureStandIn(outputStream: outStream, channelCount: self.heightsLayout.channelCount)
                }
            }
        } else {
            plan = .init(inputIndex: index, language: sourceLanguage)
        }
        _ = try writer.open(input: input, plan: [plan], restart: restart)
        outputIndex = writer.streamMap[track.streamIndex] ?? 0
        isProducing = true
        let resumed = armLock.withLock { () -> Bool in
            defer { dormant = false }
            guard dormant, suspensions > 0 else { return false }
            resumptions += 1
            return true
        }
        if resumed {
            PrismCoreLog.notice("audio rendition \(directoryName) (#\(track.streamIndex)) resumed")
        }
    }

    func close() {
        bridge?.close()
        bridge = nil
    }

    /// Planned mode: publish the complete rendition playlist upfront (same
    /// durations as the video's — the playlist arithmetic must agree across
    /// renditions) and stop appending at cuts.
    func writePlannedVOD(durations: [Double]) throws {
        plannedMode = true
        try playlist.writePlannedVOD(durations: durations) { index in
            String(format: "seg%05d.m4s", index)
        }
    }

    /// Demand-driven jump: fresh muxer (and bridge) anchored at plan segment
    /// `segmentIndex`. The old muxer's partial fragment is abandoned — that
    /// segment gets reproduced if anything ever asks for it.
    func reanchor(input: UnsafeMutablePointer<AVFormatContext>, segmentIndex: Int, startSeconds: Double? = nil) throws {
        // Before anything that can throw: a rendition that fails in here is
        // disabled, and its boundaries keep passing from the new position.
        self.segmentIndex = segmentIndex
        pendingDuration = 0
        // A held slot is "silence is coming", not "never coming": dropped
        // unmarked, a fetch of it re-anchors production onto it.
        silentSlots.removeAll()
        lastBoundarySeconds = startSeconds
        emittedSinceCut = false
        writer = FMP4SegmentWriter()
        // A re-anchor is a boundary too: a suspension asked for while the
        // producer was parked takes effect here instead of rebuilding a
        // bridge for a rendition nobody is fetching.
        suspendIfUnwanted()
        if isProducing {
            if let bridge, bridge.isDrained {
                // Flushed at EOF: the encoder is in its terminal state and
                // cannot be revived, so this one case rebuilds the bridge.
                bridge.close()
                self.bridge = nil
                try open(input: input, restart: true)
            } else if rendersHeights, bridge == nil {
                // A declared heights rendition whose encoder could not be rebuilt: every
                // re-anchor tries again.
                try open(input: input, restart: true)
            } else {
                // The bridge stays: its buffered state is reset, its decoder
                // lives on (`AudioBridge.reset`; an encoder that delays its
                // output is re-opened there). Only the muxer is new — tfdt
                // continuity under frag_discont needs a fresh one.
                try bridge?.reset()
                try openMuxer(input: input, restart: true)
            }
        } else {
            // A lazy (or suspended) rendition that nobody armed stays dormant
            // through the re-anchor (`open` returns before the muxer); an
            // armed one opens here, at a plan boundary, which is what makes
            // its first segment a complete one.
            try open(input: input, restart: true)
        }
    }

    /// Push one source packet for this track through copy or bridge.
    func write(_ packet: UnsafeMutablePointer<AVPacket>, sourceTimeBase: AVRational) throws {
        // Dormant lazy rendition: the packet is nobody's. The check is the
        // whole per-packet cost of a boost level nobody selected.
        guard isProducing else { return }
        sniffAtmosIfNeeded(packet)
        // Only until the init is written: after that the verdict can't change
        // what the player was given.
        if let silentJOCProbe, servedTimelineBase == nil,
           let data = packet.pointee.data, packet.pointee.size > 0 {
            silentJOCProbe.collect(UnsafeBufferPointer(start: data, count: Int(packet.pointee.size)))
        }
        if let bridge {
            // Timestamps arrive in the source stream's base (the bridge's
            // decoder is configured for it) and come back out on the encoder's.
            try bridge.feed(packet) { encoded in
                try self.emit(encoded, from: bridge.timeBase)
            }
        } else if rendersHeights {
            // No encoder (see `makeBridge`): TrueHD bytes must never reach an `apac` track.
            return
        } else {
            try emit(packet, from: sourceTimeBase)
        }
    }

    /// The newest planned slot cut empty, with its span on the source clock,
    /// while it waits to be filled (`fillSilentSlots`); and the last boundary
    /// passed.
    private var silentSlots: [(index: Int, start: Double, end: Double)] = []
    private var lastBoundarySeconds: Double?
    /// Whether anything has been muxed since the last cut.
    private var emittedSinceCut = false

    /// Silence for planned slots of a bridged rendition that carried no audio:
    /// a listed segment that answers 404 fails the player — at the end of a
    /// film whose audio track ends early, or across a gap in it. A slot is
    /// filled only once the next one has passed without audio too (an
    /// interleave never lags a whole segment, so nothing late can still land
    /// in it), or at the end of the source; the resumed audio re-anchors the
    /// bridge's clock after the silence (`BridgeClock`), so nothing drifts.
    /// Each slot is cut on its own index.
    /// ponytail: written outside `cut`, so retention does not count these (small) files.
    private func fillSilentSlots(_ slots: [(index: Int, start: Double, end: Double)], final: Bool) throws {
        guard !slots.isEmpty, let bridge = bridge as? AudioBridge else { return }
        let tick = av_q2d(bridge.timeBase)
        let emit: AudioBridge.Emit = { try self.emit($0, from: bridge.timeBase) }
        for slot in slots {
            let start = Int64((slot.start / tick).rounded())
            if bridge.padOpensNewTimeline(from: start) { writer.markDiscontinuity() }
            try bridge.padSilence(from: start, until: Int64((slot.end / tick).rounded()), final: final, emit: emit)
            let (initSegment, media) = try writer.cutSegment()
        emittedSinceCut = false
            if let initSegment, !initSegment.isEmpty {
                try writeInitSegment(initSegment)
            }
            guard !media.isEmpty else {
                onPlannedSegment?(slot.index, false)
                continue
            }
            try media.write(
                to: directory.appendingPathComponent(String(format: "seg%05d.m4s", slot.index)), options: .atomic
            )
            onPlannedSegment?(slot.index, true)
        }
        // Audio that resumes after the silence is its own fragment at its own time:
        // left continuous, movenc would close the gap between the two.
        if !final { writer.markDiscontinuity() }
    }


    /// The end of the source: the held slot gets its silence, and the time up to
    /// the video's end (`endSeconds`) joins the final segment — an audio track
    /// shorter than its video plays out silent instead of stalling the player.
    /// Planned shape and bridged renditions only: a stream copy has no encoder
    /// to make its silence, and the heights bridge pads its own timeline.
    /// Call before `flushBridge`.
    func fillTail(untilSeconds endSeconds: Double) throws {
        // Not producing (left by the player): the hold is dropped unmarked, so a
        // later fetch re-anchors onto the slot instead of meeting a 404.
        guard plannedMode, isProducing, let bridge = bridge as? AudioBridge else { return silentSlots.removeAll() }
        if emittedSinceCut {
            // Audio came back after the held slot was cut: it belongs to the final
            // segment, and the held slot stays empty, as at any cut that brings audio.
            for slot in silentSlots { onPlannedSegment?(slot.index, false) }
            silentSlots.removeAll()
        }
        let slots = silentSlots
        silentSlots.removeAll()
        try fillSilentSlots(slots, final: true)
        guard let startSeconds = slots.last?.end ?? lastBoundarySeconds else { return }
        let tick = av_q2d(bridge.timeBase)
        let start = Int64((startSeconds / tick).rounded())
        if bridge.padOpensNewTimeline(from: start) { writer.markDiscontinuity() }
        try bridge.padSilence(from: start, until: Int64((endSeconds / tick).rounded()), final: true) {
            try self.emit($0, from: bridge.timeBase)
        }
    }

    /// Flush the bridge's encoder tail. Only meaningful on EOF — a cancelled
    /// session is being torn down and the tail would be work for nobody.
    func flushBridge() throws {
        guard let bridge else { return }
        try bridge.flush { encoded in
            try self.emit(encoded, from: bridge.timeBase)
        }
    }

    /// The served init's timeline base (`FMP4SegmentWriter.timelineBase`),
    /// which every re-anchored muxer shifts onto. `nil` until it is written.
    private var servedTimelineBase: [Int: Int64]?

    /// Write the init segment the first time one is minted, adding the JOC
    /// declaration the muxer omits — unless `SilentJOCProbe` finds that
    /// AudioToolbox decodes this stream as silence with it, in which case the
    /// init declares the 5.1 core instead and the track reports
    /// `ObjectAudioDelivery.notPreserved`.
    ///
    /// The master playlist was written before the first packet, so a JOC
    /// rendition it declared stays `CHANNELS="16/JOC"`: the master is static
    /// and may already be in the player. That attribute is a selection hint;
    /// the `dec3` here is what engages the decoder, so it is the one that has
    /// to tell the truth — and the API (`audioTrackDeliveries`) says what
    /// actually plays.
    ///
    /// FFmpeg writes a `dec3` without the TS 103 420 extension even for a
    /// stream-copied Atmos track, and that omission is the difference between
    /// Atmos and plain DD+ at the speaker.
    ///
    /// First write wins, as for the video's: a re-anchored muxer mints its
    /// moov again, and AVPlayer keeps the `EXT-X-MAP` it already fetched, so a
    /// rewrite would only make the file disagree with what is playing — the
    /// restarted moov carries no edit list, the head's trims the encoder's
    /// priming.
    private func writeInitSegment(_ initSegment: Data) throws {
        guard servedTimelineBase == nil else { return }
        let served = SilentJOCProbe.servedInit(
            initSegment, atmosComplexityIndex: atmosComplexityIndex, probe: silentJOCProbe,
            label: "audio rendition \(directoryName) (#\(track.streamIndex))"
        )
        var bytes = served.bytes
        if served.fellBackToCore {
            onObjectAudio?(.notPreserved, "AudioToolbox decodes this E-AC-3 JOC as silence; serving the 5.1 core")
        }
        // The muxer wrote the heights renderer's stand-in ALAC entry; the player gets `apac`.
        if rendersHeights, let heightsCookie {
            if let patched = APACSampleEntry.patch(
                initSegment: bytes, magicCookie: heightsCookie, sampleRate: HeightsBridgeConstants.sampleRate
            ) {
                bytes = patched
            } else {
                PrismCoreLog.notice("audio rendition \(directoryName): no stand-in sample entry to replace with apac")
            }
        }
        try bytes.write(
            to: directory.appendingPathComponent(Self.initFileName),
            options: .atomic
        )
        servedTimelineBase = writer.timelineBases
    }

    /// Look for the JOC declaration in this track's first readable E-AC-3
    /// syncframes.
    ///
    /// Stream-copy only — a bridged track's output is the encoder's and carries
    /// no JOC, so declaring it there would promise Atmos the bridge destroyed.
    ///
    /// Deliberately **not** gated on the probe's `isObjectAudio`. That flag
    /// comes from `AVCodecParameters.profile`, which libavformat fills in only
    /// when `avformat_find_stream_info` happened to decode an audio frame — so
    /// gating on it meant a real Atmos track whose profile went unset was never
    /// even asked, its `dec3` shipped without the extension, and it played as
    /// plain DD+ with nothing anywhere reporting a problem. The bitstream is
    /// cheap to ask and is the only thing that actually knows.
    private func sniffAtmosIfNeeded(_ packet: UnsafeMutablePointer<AVPacket>) {
        guard !atmosSniffDone, route.mode == .streamCopy,
              track.codecName == "eac3",
              let data = packet.pointee.data, packet.pointee.size > 0
        else { return }
        atmosSniffPacketsRead += 1
        if let index = EAC3Syncframe.atmosComplexityIndex(
            in: UnsafeBufferPointer(start: data, count: Int(packet.pointee.size))
        ) {
            atmosComplexityIndex = index
            if servedTimelineBase == nil {
                silentJOCProbe = SilentJOCProbe(
                    sampleRate: track.sampleRate, channelCount: track.channelCount, lookahead: silentJOCLookahead
                )
            }
            settleAtmos()
            return
        }
        // A frame that didn't answer leaves the sniff open: the first packet of a
        // stream-copied track can be a partial frame, and the next one usually
        // isn't. The budget is what turns "kept looking" into "there is none" —
        // without it, a plain DD+ track pays the walk on every packet of a film.
        if atmosSniffPacketsRead >= Self.atmosSniffPacketBudget { settleAtmos() }
    }

    /// The question is answered — publish it and stop paying for the walk.
    private func settleAtmos() {
        atmosSniffDone = true
        onObjectAudioSettled?(
            ObjectAudioFinding(
                streamIndex: track.streamIndex,
                complexityIndex: atmosComplexityIndex,
                claimedByMetadata: track.isObjectAudio
            )
        )
    }

    /// Rescale onto this rendition's single output stream and mux.
    /// `sourceTimeBase` is the packet's own base — the input stream's for
    /// copied packets, the encoder's for bridged ones.
    private func emit(
        _ packet: UnsafeMutablePointer<AVPacket>,
        from sourceTimeBase: AVRational
    ) throws {
        guard let output = writer.context else { return }
        let outStream = output.pointee.streams[Int(outputIndex)]!
        av_packet_rescale_ts(packet, sourceTimeBase, outStream.pointee.time_base)
        packet.pointee.stream_index = outputIndex
        packet.pointee.pos = -1
        try writer.write(packet)
        emittedSinceCut = true
    }

    /// Cut a segment at the boundary the *video* just chose.
    ///
    /// `durationSeconds` is the video segment's own duration rather than the
    /// audio's measured span, and deliberately so: the two differ by whatever
    /// the container's interleave and the codec's frame size make them differ by
    /// (an AAC frame is 21 ms, an EAC3 frame 32 ms — neither divides a video
    /// boundary), and it is the *playlist arithmetic* that has to agree across
    /// renditions for AVPlayer to switch between them without drifting. The
    /// real sample times ride in the segments' own `tfdt`, which is what
    /// playback follows.
    /// Returns the media bytes written for this boundary (0 for an empty or
    /// dormant one) — what retention accounts, without a `stat` per rendition
    /// per cut.
    ///
    /// `superseded`: this index's earlier output was muxed with an audio
    /// offset that is no longer in force (`ResidentSegmentStore`).
    @discardableResult
    ///
    /// `endSeconds`: the boundary on the source clock, for `fillTail`.
    func cut(durationSeconds: Double, endSeconds: Double? = nil, superseded: Bool = false) throws -> Int {
        if let endSeconds { lastBoundarySeconds = endSeconds }
        guard isProducing else {
            // Dormant: the boundary still passes. The planned slot keeps its
            // index (the playlist maps it to this time) but is NOT declared
            // unproducible — the fetch that arms this rendition re-anchors
            // production to reproduce exactly these slots, and a 404 mark
            // would race that fetch's pending wait. In the sequential shape
            // the time folds into the next entry, as for any silent boundary.
            if plannedMode {
                defer { segmentIndex += 1 }
                return dormantSlot(superseded: superseded)
            }
            pendingDuration += durationSeconds
            return 0
        }
        let (initSegment, media) = try writer.cutSegment()
        emittedSinceCut = false
        // The first cut mints the init segment; write it BEFORE the playlist
        // entry that references it.
        if let initSegment, !initSegment.isEmpty {
            try writeInitSegment(initSegment)
        }
        guard !media.isEmpty else {
            if plannedMode {
                // The planned playlist already maps this index to this time
                // span, so the slot must stay EMPTY rather than be reused: a
                // rendition whose audio starts after the head boundary (a
                // late-starting track, or an interleave lagging the shorter
                // 2 s head) would otherwise write its first audio as
                // segment 0 and shift every later segment against the video.
                if let endSeconds, bridge is AudioBridge {
                    // Held, neither served nor declared empty: silence fills it
                    // once a whole further slot passes without audio
                    // (`fillSilentSlots`), or at the end of the source.
                    let passed = silentSlots
                    silentSlots = [(segmentIndex, endSeconds - durationSeconds, endSeconds)]
                    segmentIndex += 1
                    try fillSilentSlots(passed, final: false)
                    return 0
                }
                onPlannedSegment?(segmentIndex, false)
                segmentIndex += 1
                return 0
            }
            // Sequential: nothing to carry for this boundary. Skipping the
            // entry keeps the EVENT playlist free of zero-byte segments; the
            // time it covered joins the next one.
            pendingDuration += durationSeconds
            return 0
        }
        let file = String(format: "seg%05d.m4s", segmentIndex)
        try media.write(to: directory.appendingPathComponent(file), options: .atomic)
        // Audio came back within a slot: the one held before it may have been
        // that audio's late interleave, so it stays empty, as it always did.
        for slot in silentSlots { onPlannedSegment?(slot.index, false) }
        silentSlots.removeAll()
        if plannedMode {
            onPlannedSegment?(segmentIndex, true)
        } else {
            try playlist.appendSegment(
                duration: max(0.001, pendingDuration + durationSeconds),
                file: file
            )
        }
        pendingDuration = 0
        segmentIndex += 1
        return media.count
    }

    /// A dormant rendition's planned slot at a boundary the producer is
    /// cutting: what a SUSPENDED one produced there before it stopped is
    /// still on disk. It stays servable and is reported for retention —
    /// whose per-index record the producer replaces at this cut, so leaving
    /// it out would drop it from the budget — unless the audio offset has
    /// changed since: then it goes now, because the cut is about to clear
    /// the index's superseded mark, and the unlink that would have removed
    /// it skips an index that is resident again. A stale file served as
    /// current is the failure a delay control must not have.
    private func dormantSlot(superseded: Bool) -> Int {
        let file = directory.appendingPathComponent(String(format: "seg%05d.m4s", segmentIndex))
        if superseded {
            try? FileManager.default.removeItem(at: file)
            return 0
        }
        return (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    /// Final cut: whatever is buffered plus the trailer's tail bytes.
    func finish(durationSeconds: Double, endList: Bool, superseded: Bool = false) throws {
        guard isProducing else {
            if plannedMode { _ = dormantSlot(superseded: superseded) }
            // Dormant to the end: an EVENT playlist still gets its ENDLIST so
            // a late selection sees a finished (empty) rendition rather than
            // one that looks live forever; planned playlists were born ended.
            if endList, !plannedMode { try playlist.finish() }
            return
        }
        let (initSegment, media) = try writer.cutSegment()
        emittedSinceCut = false
        if let initSegment, !initSegment.isEmpty {
            try writeInitSegment(initSegment)
        }
        var finalSegment = media
        finalSegment.append(try writer.finish())
        if !finalSegment.isEmpty {
            let file = String(format: "seg%05d.m4s", segmentIndex)
            try finalSegment.write(to: directory.appendingPathComponent(file), options: .atomic)
            if !plannedMode {
                try playlist.appendSegment(
                    duration: max(0.001, pendingDuration + durationSeconds),
                    file: file
                )
            }
            pendingDuration = 0
            segmentIndex += 1
        }
        if endList, !plannedMode {
            try playlist.finish()
        }
    }

    // MARK: - Master playlist description

    /// Relative URI of this rendition's media playlist, as the master refers
    /// to it.
    var playlistURI: String { "\(directoryName)/index.m3u8" }

    /// The container's language tag, or `nil` when it has none. "und" is the
    /// container's way of saying it doesn't know, which is not a language tag —
    /// omitting it says the same thing without lying to the language-preference
    /// matcher.
    private var sourceLanguage: String? {
        track.language.flatMap { $0 == "und" || $0.isEmpty ? nil : $0 }
    }

    /// How this rendition is declared in the master playlist.
    func rendition(groupID: String, isDefault: Bool) -> MasterPlaylistBuilder.AudioRendition {
        // The master is what reads this; from here the codec is the player's.
        codecDeclared = true
        return MasterPlaylistBuilder.AudioRendition(
            groupID: groupID,
            name: renditionName,
            language: sourceLanguage,
            codecString: outputCodecString,
            channels: MasterPlaylistBuilder.channelsAttribute(
                channelCount: outputChannelCount,
                isObjectAudio: outputCarriesObjectAudio
            ),
            uri: playlistURI,
            isDefault: isDefault,
            // The characteristic is what lets a host FIND the boost options
            // (`hasMediaCharacteristic(.enhancesSpeechIntelligibility)`); it
            // also keeps AVFoundation from auto-selecting them for anyone who
            // hasn't asked, AUTOSELECT=YES notwithstanding — accessibility
            // renditions engage on the user's system preference.
            // Binaural stereo is for headphones only: auto-selected, it would
            // reach a speaker route (and AirPods with Spatial Audio, which
            // would spatialize it a second time). The host picks it, knowing
            // the route.
            autoselect: route.mode != .headphones,
            // None on a headphone rendition: it is a listening mode, not an
            // accessibility feature, and a characteristic would let the
            // system's accessibility preferences engage it.
            characteristics: route.mode == .headphones ? [] : Self.characteristics(
                isDialogueBoost: route.mode.dialogueBoostLevel != nil,
                isAudioDescription: track.isAudioDescription
            )
        )
    }

    /// A boost derived from an audio-description track still narrates the
    /// picture, so it carries both.
    static func characteristics(isDialogueBoost: Bool, isAudioDescription: Bool) -> [String] {
        (isDialogueBoost ? [dialogueBoostCharacteristic] : [])
            + (isAudioDescription ? [audioDescriptionCharacteristic] : [])
    }

    /// This rendition's entry in the session's dialogue-boost report, or nil
    /// for the base renditions.
    var dialogueBoostInfo: DialogueBoostRendition? {
        guard let level = route.mode.dialogueBoostLevel else { return nil }
        return DialogueBoostRendition(level: level, name: renditionName)
    }

    /// This rendition's entry in the session's headphone report, or nil for
    /// every other rendition.
    var headphoneInfo: HeadphoneRendition? {
        guard route.mode == .headphones else { return nil }
        return HeadphoneRendition(streamIndex: track.streamIndex, name: renditionName)
    }

    /// `NAME` is what the user picks from, so the container's own title wins;
    /// failing that the language, spelled out in the viewer's locale ("Czech",
    /// not "ces"); failing that an ordinal, which at least distinguishes the
    /// tracks from each other. A boost rendition appends its level's suffix so
    /// the two stay tellable-apart in AVKit's own picker. A derived NAME must
    /// also not repeat one already in the group, which a suffix alone cannot
    /// promise (a source track may already be titled "Main (Headphones /
    /// Virtual Surround)"), so the remuxer settles it with `makeNamesUnique`
    /// once the whole group is known. Base tracks keep their name as is.
    var renditionName: String { uniqueName ?? derivedName }

    private var uniqueName: String?

    /// Settles `NAME` for the derived renditions (boost / headphones) of one
    /// group: a derived name that collides with any name already in the group
    /// — a base track's, or an earlier derived one's — gets " 2", " 3", …
    /// Without it a host picking "the rendition named X" (as the
    /// `headphoneRenditions` / `dialogueBoostRenditions` reports invite) could
    /// land on the source track instead. Base tracks are never renamed, even
    /// when two share a NAME: hosts look them up by the NAME 4.0.9 gave them
    /// (`cachedAudio(renditionName:)`), so with no derived rendition in the
    /// group nothing changes. Case-insensitive, like the subtitles'
    /// `withUniqueNames`: two spellings are one row in a menu.
    static func makeNamesUnique(_ renditions: [AudioRenditionWriter]) {
        let isDerived = { (r: AudioRenditionWriter) in
            r.route.mode.dialogueBoostLevel != nil || r.route.mode == .headphones
        }
        // All base names first, so a derived rendition listed before a base
        // track still cannot take that track's NAME.
        var used = Set(renditions.filter { !isDerived($0) }.map { $0.derivedName.lowercased() })
        for rendition in renditions where isDerived(rendition) {
            let derived = rendition.derivedName
            var name = derived
            var ordinal = 2
            while !used.insert(name.lowercased()).inserted {
                name = "\(derived) \(ordinal)"
                ordinal += 1
            }
            rendition.uniqueName = name
        }
    }

    private var derivedName: String {
        if let level = route.mode.dialogueBoostLevel {
            return "\(baseRenditionName) (\(level.renditionNameSuffix))"
        }
        if route.mode == .headphones {
            return "\(baseRenditionName) (\(HeadphoneRendition.nameSuffix))"
        }
        return baseRenditionName
    }

    private var baseRenditionName: String {
        if let title = track.title, !title.isEmpty { return title }
        if let language = track.language, language != "und", !language.isEmpty {
            if let localized = Locale.current.localizedString(forLanguageCode: language) {
                return localized
            }
            return language
        }
        return "Audio \(ordinal + 1)"
    }

    /// The RFC 6381 tag for what this rendition actually *contains* — the
    /// source's codec when copying, the bridge's when bridging (never the
    /// source's: a bridged rendition carries EAC3, whatever it started as).
    private var outputCodecString: String? {
        switch route.mode {
        case .streamCopy:
            return MasterPlaylistBuilder.audioCodecString(
                forCodecName: track.codecName,
                profileName: track.profileName
            )
        case .headphones:
            // Fixed by construction (`AudioBridge` refuses anything but AAC
            // stereo for it), so the master can say it before any encoder ran.
            return MasterPlaylistBuilder.audioCodecString(forCodecName: "aac")
        case .bridge, .boost:
            if rendersHeights {
                // Apple's HLS authoring spec names no PCM format; `ipcm` is the sample entry's code.
                return heightsOutput == .lpcm
                    ? "ipcm" : APACSampleEntry.codecsString(channelCount: heightsLayout.channelCount)
            }
            // Whichever encoder the bridge negotiated — FLAC when the host
            // asked for lossless, else EAC3 where the build has it, AAC
            // otherwise — never assumed.
            return MasterPlaylistBuilder.audioCodecString(
                forCodecName: bridge?.outputCodecName ?? negotiatedCodecName
                    ?? AudioBridge.defaultTargetCodecName
            )
        }
    }

    /// The most this rendition's output can carry that the source's bytes do
    /// not: zero for a copy (its bits are the source's), the encoder's rate
    /// for a bridge — the ceiling `BANDWIDTH` adds on top of the video peak.
    var bitRateCeilingOverSource: Int {
        switch route.mode {
        case .streamCopy:
            return 0
        case .headphones:
            return 2 * 128_000   // `AudioBridge`'s lossy rate, two channels
        case .bridge, .boost:
            if rendersHeights {
                // LPCM at 24 bits; APAC at the 256 kbps per channel `HeightsBridge` asks for.
                return heightsOutput == .lpcm
                    ? heightsLayout.channelCount * 24 * Int(HeightsBridgeConstants.sampleRate)
                    : heightsLayout.channelCount * 256_000
            }
            // An unknown layout is priced as 7.1, the widest a bridge leaves as.
            let channels = outputChannelCount ?? 8
            let codec = bridge?.outputCodecName ?? negotiatedCodecName ?? AudioBridge.defaultTargetCodecName
            // FLAC has no rate; its ceiling is the 24-bit PCM it compresses.
            return codec == "flac"
                ? channels * 24 * max(track.sampleRate, 48_000)
                : channels * 128_000   // `AudioBridge`'s lossy rate
        }
    }

    /// `CHANNELS` — the bridge renegotiates the layout (a 7.1 source can leave
    /// as 5.1), so the encoder is the authority when one is in the path.
    private var outputChannelCount: Int? {
        switch route.mode {
        case .streamCopy:
            return track.channelCount > 0 ? track.channelCount : nil
        case .headphones:
            return 2
        case .bridge, .boost:
            return bridge?.outputChannelCount ?? negotiatedChannelCount
        }
    }

    /// Whether the bits this rendition actually serves carry object audio, which
    /// is what earns `CHANNELS="16/JOC"`.
    ///
    /// True only for a **stream-copied** Atmos EAC3 track. The bridge is excluded
    /// on principle rather than by measurement: it decodes to PCM and re-encodes
    /// with an encoder that produces no JOC, so a bridged TrueHD-Atmos source
    /// comes out as plain surround. Declaring otherwise would promise an Atmos
    /// rendition that isn't one.
    private var outputCarriesObjectAudio: Bool {
        switch route.mode {
        case .streamCopy:
            return track.isObjectAudio && track.codecName == "eac3"
        case .bridge, .boost, .headphones:
            return false
        }
    }
}

/// Which encoded renditions AVPlayer has left, judged from the loopback's
/// fetches alone — the only signal the engine has of a track switch.
///
/// A rendition is left once `abandonAfter` audio SEGMENT fetches went to
/// other renditions since its own last fetch. Counted in fetches, not
/// seconds: a paused player fetches nothing and must not lose its track, and
/// a seek moves every index, so neither time nor segment numbers say "the
/// viewer switched" — another rendition being fetched while this one is not
/// does. Only segments advance the count: AVPlayer may read an alternate's
/// init without playing it. An init fetch still resets the fetched
/// rendition's own gap, so one just selected is not judged left before its
/// first segment arrives. Three is about 18 s of 6 s segments — AVPlayer's
/// switch burst plus its read-ahead — while a rendition that is playing is
/// fetched every segment and never gets near it.
///
/// Pure on purpose (the rule is what must not drift); the remuxer holds one
/// under its lock and acts on the answer.
struct AudioDemandTracker {
    static let abandonAfter = 3

    private var fetches = 0
    /// Fetch count at each directory's last fetch. A watched rendition that
    /// was never fetched counts from 0 — the session's start.
    private var lastFetch: [String: Int] = [:]
    private let watched: [String]

    /// `watched`: the directories that may be suspended (`isSuspendable`).
    init(watched: [String]) {
        self.watched = watched
    }

    /// Note a fetch under an audio rendition's `directory` and return the
    /// watched directories that have now gone `abandonAfter` segment fetches
    /// without one of their own. Never the one just fetched.
    mutating func noteFetch(under directory: String, isSegment: Bool) -> [String] {
        if isSegment { fetches += 1 }
        lastFetch[directory] = fetches
        guard isSegment else { return [] }
        return watched.filter { fetches - (lastFetch[$0] ?? 0) >= Self.abandonAfter }
    }
}

import AudioToolbox
import Foundation
import Libavcodec
import Libavutil

/// Whether Apple's decoder plays a stream-copied E-AC-3 JOC (Atmos) track as
/// **silence** — and, if it does, what the served init segment must say instead.
///
/// ## Why this exists
///
/// Some E-AC-3 JOC streams decode to all-zero PCM in AudioToolbox once their
/// `dec3` declares the TS 103 420 type-A extension, while FFmpeg's `eac3`
/// decoder gets ordinary 5.1 out of the very same frames. The viewer hears
/// nothing, and nothing errors. Without the extension the system decodes the
/// same bitstream as plain DD+ 5.1 — the core every JOC stream carries — so
/// for such a stream the bed is the best this engine can serve.
///
/// ## The invariant that matters most
///
/// **A silent source must never trigger the fallback.** Films open on silence
/// often enough, and AudioToolbox's silence over a silent core is the correct
/// answer, not the bug. So the fallback needs both halves on the same frames:
/// FFmpeg's core *audible* (above `audibleThreshold`) **and** AudioToolbox's
/// output silent. A core that stayed silent for the whole `packetBudget` is
/// inconclusive, and inconclusive keeps JOC — as does every failure on the
/// AudioToolbox side, which is a broken probe, not a silent decode.
///
/// ## When it runs
///
/// Once per track, at the moment the init segment is written — the only moment
/// the answer can change anything (the first init write wins, see
/// `AudioRenditionWriter.writeInitSegment`), and the first moment the exact
/// `dec3` we would serve exists to hand AudioToolbox as its magic cookie. Until
/// then the track's packets are copied aside (`collect`); the first cut decodes
/// them, caches the verdict and frees them.
///
/// The head segment is about two seconds, and a film that opens on silence has
/// said nothing by then. So while those packets leave the question open,
/// `decide` goes on to the track's following ones through `lookahead`
/// (`PacketLookahead`), *before* it returns: the init is not written, so not
/// fetchable, until the verdict is in, and never changes afterwards. A track
/// audible in its head segment is decided from it and reads nothing ahead.
///
/// Only tracks whose bitstream carries JOC (`atmosComplexityIndex != nil`) are
/// probed; everything else is never decoded.
final class SilentJOCProbe {

    enum Verdict: Equatable {
        /// Serve the `dec3` with its JOC declaration, as always.
        case keepJOC(Reason)
        /// AudioToolbox renders audible core as silence: serve the 5.1 core.
        case fallbackToCore
    }

    enum Reason: Equatable {
        /// AudioToolbox produced audible PCM: JOC works on this system.
        case appleAudible
        /// The core never got audible enough to tell, lookahead included — a
        /// silent source looks exactly like this, and must keep its Atmos.
        case inconclusive
        /// AudioToolbox could not be built or reported an error. A probe that
        /// failed proves nothing about the stream.
        case appleFailed
        /// FFmpeg's decoder could not be built: no reference to compare with.
        case coreFailed
        /// Nothing was collected (no packet reached the track before its init).
        case noPackets
    }

    /// One decoder's view of a packet: the largest absolute sample it decoded
    /// (full scale 1.0), or `nil` when it produced no PCM for it (priming, a
    /// partial frame). Injected so the decision is testable without a device.
    protocol PeakDecoder: AnyObject {
        func peak(of packet: UnsafeBufferPointer<UInt8>) throws -> Float?
    }

    /// Packets of the track the probe may decode, collected and read ahead
    /// together: ~20 s of E-AC-3 (32 ms a frame). Bounds the copies `collect`
    /// keeps when a cut is late (≈ 2 MB at 768 kbit/s) and the decode time.
    /// What reading ahead costs the source is `PacketLookahead`'s to bound.
    static let packetBudget = 640
    /// -80 dBFS. Silence from AudioToolbox is exact zeros, but a quiet core
    /// with dither must not count as audible, and a real programme is far above.
    static let audibleThreshold: Float = 1e-4
    /// -120 dBFS: AudioToolbox output up to here is the all-zero PCM of the
    /// bug. Between this and `audibleThreshold` it proves nothing either way:
    /// the two decoders do not apply the same level (dialnorm), so a slow
    /// fade-in puts the core over the audible line while a *working* JOC decode
    /// is still a few dB under it, and that must not read as silence.
    static let digitalSilence: Float = 1e-6
    /// Audible core frames — with AudioToolbox output counted over the same
    /// stretch — needed before silence is called a bug: ~256 ms, so one stray
    /// transient or the decoder's own priming delay cannot decide it.
    static let requiredAudibleFrames = 8
    /// Audible core frames (~1 s) after which an undecided probe stops reading
    /// ahead: the intro is over and AudioToolbox still gave no usable answer
    /// (no PCM at all, say), so more of the film would only delay the init.
    static let unansweredAudibleFrames = 32

    /// The track's next packet after the collected ones, or `nil` when there is
    /// no more to be had (end of source, a budget, a cancel).
    typealias Lookahead = () -> [UInt8]?

    private let budget: Int
    private var lookahead: Lookahead?
    private let makeCore: () throws -> PeakDecoder
    private let makeApple: (_ cookie: [UInt8]) throws -> PeakDecoder
    private var packets: [[UInt8]] = []
    /// The cached answer: decided once per track for the whole session.
    private(set) var verdict: Verdict?

    /// Production: FFmpeg's `eac3` decoder against AudioToolbox's.
    convenience init(sampleRate: Int, channelCount: Int, lookahead: Lookahead?) {
        self.init(
            lookahead: lookahead,
            makeCore: { try FFmpegEAC3PeakDecoder() },
            makeApple: { try AudioToolboxEAC3PeakDecoder(sampleRate: sampleRate, channelCount: channelCount, cookie: $0) }
        )
    }

    init(
        budget: Int = SilentJOCProbe.packetBudget,
        lookahead: Lookahead? = nil,
        makeCore: @escaping () throws -> PeakDecoder,
        makeApple: @escaping (_ cookie: [UInt8]) throws -> PeakDecoder
    ) {
        self.budget = budget
        self.lookahead = lookahead
        self.makeCore = makeCore
        self.makeApple = makeApple
    }

    /// Copy one of the track's packets aside for the decision. A no-op once
    /// the budget is full or the verdict is in.
    func collect(_ packet: UnsafeBufferPointer<UInt8>) {
        guard verdict == nil, packets.count < budget, !packet.isEmpty else { return }
        packets.append(Array(packet))
    }

    /// The verdict for this track, decided on the first call and cached.
    ///
    /// - Parameter cookie: the `dec3` payload the init would be served with —
    ///   JOC extension included, since that declaration is what is on trial.
    func decide(cookie: [UInt8]) -> Verdict {
        if let verdict { return verdict }
        let decided = run(cookie: cookie)
        verdict = decided
        packets = []
        lookahead = nil
        return decided
    }

    private func run(cookie: [UInt8]) -> Verdict {
        guard !packets.isEmpty else { return .keepJOC(.noPackets) }
        guard let core = try? makeCore() else { return .keepJOC(.coreFailed) }
        let apple: PeakDecoder
        do { apple = try makeApple(cookie) } catch {
            PrismCoreLog.notice("E-AC-3 JOC probe: AudioToolbox decoder unavailable (\(error)); keeping JOC")
            return .keepJOC(.appleFailed)
        }
        var tally = Tally()
        func judge(_ packet: [UInt8]) -> Verdict? {
            packet.withUnsafeBufferPointer { bytes in
                // A core packet FFmpeg cannot decode just answers nothing; the
                // reference being unsure is not a reason to drop Atmos.
                let corePeak = try? core.peak(of: bytes)
                do {
                    return tally.note(core: corePeak, apple: try apple.peak(of: bytes))
                } catch {
                    PrismCoreLog.notice("E-AC-3 JOC probe: AudioToolbox decode failed (\(error)); keeping JOC")
                    return .keepJOC(.appleFailed)
                }
            }
        }
        for packet in packets {
            if let answer = judge(packet) { return answer }
        }
        guard let lookahead else { return .keepJOC(.inconclusive) }
        var answer: Verdict?
        var used = packets.count
        while answer == nil, used < budget, !tally.isUnanswered, let packet = lookahead() {
            used += 1
            answer = judge(packet)
        }
        let verdict = answer ?? .keepJOC(.inconclusive)
        if used > packets.count {
            // The one trace a field log has of why a start took longer.
            PrismCoreLog.notice("E-AC-3 JOC probe: silent head, read \(used - packets.count) more audio packets before the init: \(verdict)")
        }
        return verdict
    }

    /// The decision rule, packet by packet — pure, so the invariant above is
    /// tested directly rather than through two real decoders.
    struct Tally {
        private var audibleCoreFrames = 0
        /// Silent AudioToolbox outputs since the core first got audible:
        /// AudioToolbox delays its output, so "the same frames" is a stretch,
        /// not an index.
        private var appleOutputsSinceAudible = 0

        /// The core has been audible for long enough that more packets will
        /// not settle what these did not.
        var isUnanswered: Bool { audibleCoreFrames >= SilentJOCProbe.unansweredAudibleFrames }

        /// `nil` while undecided.
        mutating func note(core: Float?, apple: Float?) -> Verdict? {
            if let apple, apple > SilentJOCProbe.audibleThreshold { return .keepJOC(.appleAudible) }
            if let core, core > SilentJOCProbe.audibleThreshold { audibleCoreFrames += 1 }
            if let apple, apple <= SilentJOCProbe.digitalSilence, audibleCoreFrames > 0 {
                appleOutputsSinceAudible += 1
            }
            if audibleCoreFrames >= SilentJOCProbe.requiredAudibleFrames,
               appleOutputsSinceAudible >= SilentJOCProbe.requiredAudibleFrames {
                return .fallbackToCore
            }
            return nil
        }
    }
}

// MARK: - The init segment a JOC track is served with

extension SilentJOCProbe {

    /// Declare JOC in `initSegment`'s `dec3` (what the muxer leaves out) — or,
    /// when `probe` finds AudioToolbox silent on it, declare the plain 5.1 core.
    /// Shared by both output shapes so a source's verdict cannot depend on
    /// which one carried it.
    ///
    /// The fallback strips rather than skips: a `dec3` the muxer wrote with the
    /// extension itself would otherwise keep it.
    ///
    /// - Returns: the bytes to serve, and whether the fallback was taken.
    static func servedInit(
        _ initSegment: Data, atmosComplexityIndex: Int?, probe: SilentJOCProbe?, label: String
    ) -> (bytes: Data, fellBackToCore: Bool) {
        guard let index = atmosComplexityIndex else { return (initSegment, false) }
        let declared = EAC3Configuration.patch(initSegment: initSegment, atmosComplexityIndex: index) ?? initSegment
        guard let probe, let cookie = EAC3Configuration.dec3Payload(in: declared) else { return (declared, false) }
        guard probe.decide(cookie: cookie) == .fallbackToCore else { return (declared, false) }
        guard let core = EAC3Configuration.strippingAtmos(initSegment: declared) else {
            PrismCoreLog.notice("\(label): AudioToolbox decodes this E-AC-3 JOC as silence, but its dec3 could not be rewritten; keeping JOC")
            return (declared, false)
        }
        PrismCoreLog.notice("\(label): AudioToolbox decodes this E-AC-3 JOC as silence while its core is audible; serving the 5.1 core without the JOC declaration")
        return (core, true)
    }
}

// MARK: - FFmpeg: the reference

/// FFmpeg's `eac3` decoder — the 5.1 (or 7.1) core, JOC ignored. The reference
/// that tells a silent source from a silent decoder.
final class FFmpegEAC3PeakDecoder: SilentJOCProbe.PeakDecoder {
    private var context: UnsafeMutablePointer<AVCodecContext>?
    private var frame: UnsafeMutablePointer<AVFrame>?
    private var packet: UnsafeMutablePointer<AVPacket>?

    init() throws {
        guard let codec = avcodec_find_decoder(AV_CODEC_ID_EAC3) else {
            throw FFmpegError(code: swift_AVERROR(ENOENT), operation: "avcodec_find_decoder(eac3)")
        }
        context = avcodec_alloc_context3(codec)
        frame = av_frame_alloc()
        packet = av_packet_alloc()
        guard context != nil, frame != nil, packet != nil else {
            release()
            throw FFmpegError(code: swift_AVERROR(ENOMEM), operation: "alloc(eac3 probe)")
        }
        let opened = avcodec_open2(context, codec, nil)
        guard opened >= 0 else {
            release()
            throw FFmpegError(code: opened, operation: "avcodec_open2(eac3 probe)")
        }
    }

    deinit { release() }

    /// Idempotent: every free nils its pointer.
    private func release() {
        avcodec_free_context(&context)
        av_frame_free(&frame)
        av_packet_free(&packet)
    }

    func peak(of bytes: UnsafeBufferPointer<UInt8>) throws -> Float? {
        guard let context, let frame, let packet, let base = bytes.baseAddress, !bytes.isEmpty else { return nil }
        try FFmpegError.check(av_new_packet(packet, Int32(bytes.count)), "av_new_packet(eac3 probe)")
        defer { av_packet_unref(packet) }
        packet.pointee.data.update(from: base, count: bytes.count)
        guard avcodec_send_packet(context, packet) >= 0 else { return nil }
        var peak: Float?
        while avcodec_receive_frame(context, frame) >= 0 {
            defer { av_frame_unref(frame) }
            peak = max(peak ?? 0, Self.peak(of: frame))
        }
        return peak
    }

    private static func peak(of frame: UnsafeMutablePointer<AVFrame>) -> Float {
        let samples = Int(frame.pointee.nb_samples)
        let channels = Int(frame.pointee.ch_layout.nb_channels)
        guard samples > 0, channels > 0, let planes = frame.pointee.extended_data else { return 0 }
        func planePeak(_ plane: UnsafeMutablePointer<UInt8>?, count: Int) -> Float {
            guard let plane else { return 0 }
            let floats = UnsafeBufferPointer(start: UnsafeRawPointer(plane).assumingMemoryBound(to: Float.self), count: count)
            return floats.reduce(0) { max($0, abs($1)) }
        }
        // `eac3` decodes to float planar; the packed case is for a build that differs.
        switch frame.pointee.format {
        case AV_SAMPLE_FMT_FLTP.rawValue:
            return (0..<channels).reduce(0) { max($0, planePeak(planes[$1], count: samples)) }
        case AV_SAMPLE_FMT_FLT.rawValue:
            return planePeak(planes[0], count: samples * channels)
        default:
            return 0
        }
    }
}

// MARK: - AudioToolbox: the decoder on trial

/// AudioToolbox's E-AC-3 decoder, given the `dec3` we would serve as its magic
/// cookie — the same declaration AVPlayer's pipeline would see.
final class AudioToolboxEAC3PeakDecoder: SilentJOCProbe.PeakDecoder {
    struct Failure: Error, CustomStringConvertible {
        let operation: String
        let status: OSStatus
        var description: String { "\(operation) failed (OSStatus \(status))" }
    }

    /// What the input callback returns once its one packet is handed over:
    /// "no more for now", so the converter returns what it decoded.
    private static let drained: OSStatus = 0x6472_6E64 // 'drnd'
    /// More than one access unit (1536 frames) can ever decode to.
    private static let capacityFrames = 4096

    private var converter: AudioConverterRef?
    private let channels: Int
    private var pcm: [Float]

    init(sampleRate: Int, channelCount: Int, cookie: [UInt8]) throws {
        channels = channelCount > 0 ? channelCount : 6
        pcm = [Float](repeating: 0, count: Self.capacityFrames * channels)
        var input = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate > 0 ? sampleRate : 48_000), mFormatID: kAudioFormatEnhancedAC3,
            mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 1536, mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 0, mReserved: 0
        )
        var output = AudioStreamBasicDescription(
            mSampleRate: input.mSampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(4 * channels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(4 * channels),
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0
        )
        var created: AudioConverterRef?
        let status = AudioConverterNew(&input, &output, &created)
        guard status == noErr, let created else { throw Failure(operation: "AudioConverterNew(ec-3)", status: status) }
        if !cookie.isEmpty {
            let set = cookie.withUnsafeBytes { raw in
                AudioConverterSetProperty(created, kAudioConverterDecompressionMagicCookie, UInt32(raw.count), raw.baseAddress!)
            }
            guard set == noErr else {
                AudioConverterDispose(created)
                throw Failure(operation: "AudioConverterSetProperty(dec3 cookie)", status: set)
            }
        }
        converter = created
    }

    deinit {
        if let converter { AudioConverterDispose(converter) }
    }

    /// The one packet the input callback hands over, and the description that
    /// has to outlive the callback's return.
    private struct Feed {
        let bytes: UnsafeRawPointer
        let size: UInt32
        var consumed = false
        let description: UnsafeMutablePointer<AudioStreamPacketDescription>
    }

    func peak(of packet: UnsafeBufferPointer<UInt8>) throws -> Float? {
        guard let converter, let base = packet.baseAddress, !packet.isEmpty else { return nil }
        let description = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)
        defer { description.deallocate() }
        var feed = Feed(bytes: UnsafeRawPointer(base), size: UInt32(packet.count), description: description)
        var frames = UInt32(Self.capacityFrames)
        let channels = self.channels
        let status: OSStatus = pcm.withUnsafeMutableBytes { raw in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: UInt32(channels), mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            return withUnsafeMutablePointer(to: &feed) { feedPointer in
                AudioConverterFillComplexBuffer(converter, { _, packetCount, data, packetDescription, userData in
                    guard let feed = userData?.assumingMemoryBound(to: Feed.self), !feed.pointee.consumed else {
                        packetCount.pointee = 0
                        return AudioToolboxEAC3PeakDecoder.drained
                    }
                    feed.pointee.consumed = true
                    packetCount.pointee = 1
                    data.pointee.mNumberBuffers = 1
                    data.pointee.mBuffers = AudioBuffer(
                        mNumberChannels: 0, mDataByteSize: feed.pointee.size,
                        mData: UnsafeMutableRawPointer(mutating: feed.pointee.bytes)
                    )
                    feed.pointee.description.pointee = AudioStreamPacketDescription(
                        mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: feed.pointee.size
                    )
                    packetDescription?.pointee = feed.pointee.description
                    return noErr
                }, feedPointer, &frames, &list, nil)
            }
        }
        guard status == noErr || status == Self.drained else {
            throw Failure(operation: "AudioConverterFillComplexBuffer(ec-3)", status: status)
        }
        guard frames > 0 else { return nil }
        return pcm.prefix(Int(frames) * channels).reduce(0) { max($0, abs($1)) }
    }
}

import Foundation
import Libavcodec
import Libavformat
import Libavutil
import Libswresample

/// Decode → resample → re-encode for audio the HLS-fMP4 pipeline can't
/// stream-copy (roadmap phase 3).
///
/// `HLSRemuxer` copies AAC/AC3/EAC3/FLAC/ALAC bit-for-bit — that path must never
/// change, because it's the one that keeps Atmos objects alive. Everything else
/// (AAC-LATM, TrueHD, MLP, DTS, DTS-HD MA, MP3, MP2, Opus, Vorbis, PCM) is either
/// illegal in ISOBMFF/HLS or something AVPlayer won't decode, so v0 either
/// dropped it or fell back to a lesser compatibility track. This bridge gives
/// those sources a track AVPlayer *does* take, in surround.
///
/// Target codec is **EAC3 at 128 kbps per channel** (256 stereo, 768 for 5.1).
/// The reasoning is about the sink, not the file: AVPlayer hands an encoded
/// EAC3 elementary stream to HDMI as a bitstream, so a soundbar or a basic AVR
/// decodes its own 5.1 — which is the majority install base. The lossless
/// alternative (FLAC 7.1) makes AVPlayer emit multichannel LPCM, and a route
/// that only accepts stereo LPCM silently downmixes it, i.e. the lossless
/// choice is the one that loses surround more often. Object metadata is gone
/// either way: FFmpeg's EAC3 encoder produces no JOC, so a TrueHD-MAT or
/// DTS:X source arrives here already reduced to its channel bed. That's an
/// accepted downgrade for tracks that otherwise wouldn't play at all — a real
/// EAC3+JOC source never enters this class, it stream-copies.
///
/// A host whose route does take 8 channels can opt into the lossless
/// alternative anyway (`BridgedAudioFormat.lossless`): FLAC at the source's
/// channel count and 24 bits, which for TrueHD is its whole 7.1 presentation
/// without loss (FLAC's 8-channel order is FFmpeg's 7.1, so nothing is
/// remixed) — the most of a TrueHD Atmos track anything public can deliver.
///
/// Shape of the pipeline, and why each stage exists:
///
/// ```
/// compressed packets ─► decoder ─► swresample ─► av_audio_fifo ─► EAC3 encoder ─► packets
///                                  (to FLTP,      (1536-sample     (encoder tb =
///                                   48 kHz,        framing)         1/sample_rate)
///                                   negotiated
///                                   layout)
/// ```
///
/// - The resampler is unavoidable: the encoder wants FLTP at one of its
///   supported rates, decoders hand out whatever they like (S32P for the
///   lossless XLL/MLP family, FLTP for Opus/Vorbis, S16 for MP2, …).
/// - The FIFO is unavoidable too: FFmpeg's EAC3 encoder is a fixed-frame-size
///   encoder (1536 samples/frame) with neither `VARIABLE_FRAME_SIZE` nor
///   `SMALL_LAST_FRAME`, and one decoded TrueHD/DTS frame is nothing like 1536
///   samples. Feeding it a short frame is an immediate `EINVAL`, so PCM is
///   accumulated and handed over in exact frames.
/// - Timestamps ride the encoder's own time base (1/sample_rate) and are
///   *anchored on the source*, never counted from zero: the caller rescales the
///   emitted packets onto the output stream. A zero-based audio timeline inside
///   fragments whose video carries real source PTS is the classic way to make
///   AVPlayer accept a playlist and then play nothing.
///
/// Availability: EAC3 needs FFmpeg's `eac3` encoder. The package's own MPVKit
/// dependency (the Wenzlik/MPVKit 1.0.1 fork) compiles it in; stock MPVKit does
/// **not** (it ships the ac3/eac3 *decoders* only), and with it the bridge
/// targets AAC 5.1 instead — see `defaultTargetCodec`. `isEncoderAvailable`
/// reports whether either target exists; when neither does, `HLSRemuxer` falls
/// back to a copyable track (or skips the bridgeable ones) instead of failing
/// the session.
final class AudioBridge {
    private(set) var progress = AudioBridgeProgress()
    var onProgress: ((AudioBridgeProgress) -> Void)?
    /// Refused packets in a row before the bridge gives its track up: about
    /// ten seconds of DTS. A damaged stretch shorter than that costs only
    /// itself, and a skipped packet costs nothing to skip.
    static let corruptPacketLimit = 1_000
    private var corruption = CorruptPacketRun(label: "audio bridge", limit: AudioBridge.corruptPacketLimit)

    enum Failure: Error, CustomStringConvertible {
        /// FFmpeg was built without the bridge's target encoder. Nothing the
        /// host can do at runtime; the build has to enable it (the package's
        /// own MPVKit fork ships `eac3`; stock MPVKit still has `aac`).
        case encoderUnavailable
        /// No decoder for the source codec in this FFmpeg build.
        case decoderUnavailable(String)
        /// The source's channel count is outside what the encoder can express.
        case channelLayoutUnsupported(Int32)
        /// Dialogue boost was asked of a track it can't honestly apply to —
        /// no centre channel to favour (stereo/mono), or a layout `pan` can't
        /// express. The rendition is skipped; the base track is unaffected.
        case dialogueBoostIneligible(String)
        /// The headphone virtualizer was asked of a track it does not place —
        /// not a 5.1 or 7.1 bed — or on a system without `AUSpatialMixer`.
        /// The rendition is skipped; the base track is unaffected.
        case headphonesIneligible(String)
        case allocationFailed(String)

        var description: String {
            switch self {
            case .encoderUnavailable:
                return "FFmpeg build has neither an eac3 nor an aac encoder"
            case .decoderUnavailable(let name):
                return "FFmpeg build has no decoder for \(name)"
            case .channelLayoutUnsupported(let count):
                return "no encoder channel layout fits \(count) source channels"
            case .dialogueBoostIneligible(let why):
                return "dialogue boost is not applicable: \(why)"
            case .headphonesIneligible(let why):
                return "headphone virtualizer is not applicable: \(why)"
            case .allocationFailed(let what):
                return "\(what) allocation failed"
            }
        }
    }

    /// A packet the bridge produced, plus the time base its timestamps are in.
    /// The caller rescales onto its output stream — the bridge deliberately
    /// knows nothing about the muxer.
    typealias Emit = (UnsafeMutablePointer<AVPacket>) throws -> Void

    // MARK: - Codec classification

    /// Codecs worth bridging: everything AVPlayer's fMP4 path can't take by
    /// stream-copy but that we can still decode. Kept explicit rather than
    /// "anything not copyable" so an exotic source (say a codec whose decoder
    /// this build lacks) is diagnosed as unroutable instead of failing halfway
    /// through a session.
    static let bridgeableAudio: Set<AVCodecID> = [
        // LATM/LOAS framing cannot be stream-copied into AVPlayer's fMP4 path.
        AV_CODEC_ID_AAC_LATM,
        AV_CODEC_ID_TRUEHD, AV_CODEC_ID_MLP,
        AV_CODEC_ID_DTS,
        AV_CODEC_ID_MP3, AV_CODEC_ID_MP2,
        AV_CODEC_ID_OPUS, AV_CODEC_ID_VORBIS,
        AV_CODEC_ID_PCM_S16LE, AV_CODEC_ID_PCM_S16BE,
        AV_CODEC_ID_PCM_S24LE, AV_CODEC_ID_PCM_S24BE,
        AV_CODEC_ID_PCM_S32LE, AV_CODEC_ID_PCM_S32BE,
        AV_CODEC_ID_PCM_F32LE, AV_CODEC_ID_PCM_BLURAY, AV_CODEC_ID_PCM_DVD,
    ]

    /// DTS-HD MA / DTS-X are `AV_CODEC_ID_DTS` with a profile, so no separate
    /// entry is needed above — libavcodec's `dca` decoder handles the core plus
    /// the XLL extension substream, and what reaches the encoder is the bed.

    /// Whether FFmpeg in *this* build can encode the bridge's target codec
    /// (`defaultTargetCodec`: EAC3, or AAC without the `eac3` encoder).
    ///
    /// Stock MPVKit's FFmpeg is configured for a player, so its audio encoders
    /// are limited to aac/alac/flac/pcm. The bridge is written against `eac3`
    /// because that's the codec the surround story needs, and the package's own
    /// MPVKit dependency, the Wenzlik/MPVKit 1.0.1 fork, enables it
    /// (`--enable-encoder=eac3`; native FFmpeg code, no external library, no
    /// licensing change). With stock MPVKit the target is AAC 5.1. The gate
    /// matters for a build with neither encoder: there it keeps the remux on
    /// a copyable track instead of turning a playable source into a failed
    /// session.
    static var isEncoderAvailable: Bool {
        findEncoder(defaultTargetCodec) != nil
    }

    /// What the bridge re-encodes to: EAC3 when the build has that encoder, for
    /// the reasons in the type's docs, otherwise AAC, which every FFmpeg build
    /// carries because it is FFmpeg's own code.
    ///
    /// Stock MPVKit ships no `eac3` encoder, and with EAC3 as the only target
    /// every DTS or TrueHD source left the remux path for the software renderer
    /// — which draws its own frames, so on visionOS the film lost docking, the
    /// picker and the theater (Cinema, 2026-09-06). AAC 5.1 keeps the source on
    /// `AVPlayer`: no bitstream passthrough to an AVR, which the headset and
    /// the phone never had, and a bed mix either way. The encoder is asked
    /// through the same negotiation as EAC3 (layouts, rates, FLTP, 1024-sample
    /// frames), so nothing below this line knows which one answered.
    static var defaultTargetCodec: AVCodecID {
        findEncoder(AV_CODEC_ID_EAC3) != nil ? AV_CODEC_ID_EAC3 : AV_CODEC_ID_AAC
    }

    /// FFmpeg's name for `defaultTargetCodec` — what the master playlist's
    /// `CODECS` attribute is derived from before a bridge exists.
    static var defaultTargetCodecName: String {
        avcodec_get_name(defaultTargetCodec).map { String(cString: $0) } ?? "aac"
    }

    /// The encoder a base (non-boost) bridged rendition asks for. A build
    /// without `flac` keeps the compressed target rather than failing the
    /// track: lossless is a preference, not a requirement.
    static func targetCodec(for format: BridgedAudioFormat) -> AVCodecID {
        if format == .lossless, findEncoder(AV_CODEC_ID_FLAC) != nil { return AV_CODEC_ID_FLAC }
        return defaultTargetCodec
    }

    private static func findEncoder(_ codecID: AVCodecID) -> UnsafePointer<AVCodec>? {
        avcodec_find_encoder(codecID)
    }

    /// Can this stream actually be bridged here and now — right class of codec,
    /// decoder present, encoder present?
    static func canBridge(codecID: AVCodecID) -> Bool {
        bridgeableAudio.contains(codecID)
            && avcodec_find_decoder(codecID) != nil
            && isEncoderAvailable
    }

    /// Can this build decode `codecID` and re-encode it — the dialogue-boost
    /// question, which deliberately ignores `bridgeableAudio`: a boost
    /// rendition is derived from tracks that normally *stream-copy* (EAC3,
    /// AC3, AAC, …), and those decoders every player build ships.
    static func canDecodeForBoost(codecID: AVCodecID) -> Bool {
        avcodec_find_decoder(codecID) != nil && isEncoderAvailable
    }

    /// Can this build decode `codecID` and encode the headphone rendition's
    /// AAC — the boost question with the encoder the headphone rendition
    /// actually uses (FFmpeg's native `aac`, in every build).
    static func canDecodeForHeadphones(codecID: AVCodecID) -> Bool {
        avcodec_find_decoder(codecID) != nil && hasAACEncoder
    }

    static var hasAACEncoder: Bool { findEncoder(AV_CODEC_ID_AAC) != nil }

    // MARK: - State

    /// Readable for the tests that check what the decoder was opened with.
    private(set) var decoderCtx: UnsafeMutablePointer<AVCodecContext>?
    private var encoderCtx: UnsafeMutablePointer<AVCodecContext>?
    private var swrCtx: OpaquePointer?
    private var fifo: OpaquePointer?

    private var decodedFrame: UnsafeMutablePointer<AVFrame>?
    private var encoderFrame: UnsafeMutablePointer<AVFrame>?
    private var encodedPacket: UnsafeMutablePointer<AVPacket>?

    /// Scratch for one `swr_convert` output, grown on demand.
    private var convertedData: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?
    private var convertedCapacity: Int32 = 0

    /// The input side the resampler is currently configured for. Re-derived
    /// from every decoded frame rather than trusted from `codecpar`, because
    /// libswresample reads the raw planes according to *its* configuration: a
    /// dca/mlp stream often reports `AV_SAMPLE_FMT_NONE` until a frame has been
    /// decoded, and reading S32P planes as FLTP is loud digital noise, not a
    /// subtle bug.
    private var swrInFormat = AV_SAMPLE_FMT_NONE
    private var swrInRate: Int32 = 0
    private var swrInLayout = AVChannelLayout()

    /// Present only on a dialogue-boost rendition's bridge, or with night mode
    /// on: decoded frames detour through `abuffer → pan/acompressor →
    /// abuffersink` before the resampler.
    private var boostFilter: DialogueBoostFilter?

    /// Present only on a headphone rendition's bridge: the resampler lands
    /// the source's bed (`bedLayout`, FLTP at the encoder's rate) in
    /// `bedData`, the virtualizer renders it into `convertedData` as stereo,
    /// and the FIFO never sees the bed. Same sample count in and out, so the
    /// clock and the FIFO framing are the plain bridge's.
    private var virtualizer: HeadphoneVirtualizer?
    private var bedLayout = AVChannelLayout()
    private var bedData: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?
    private var bedCapacity: Int32 = 0

    private var clock: BridgeClock
    private var chunker: FrameChunker

    /// `avcodec_send_frame(enc, nil)` puts the encoder in a terminal draining
    /// state, so a flushed bridge accepts no more input. Latched so a late
    /// `feed` after EOF is a no-op instead of an error storm.
    private var drained = false
    /// The decoder has been sent its end (`drainInput`), by `padSilence` or `flush`.
    private var inputDrained = false

    private let sourceTimeBase: AVRational

    // MARK: - Lifecycle

    /// Opens decoder and encoder eagerly, because the caller needs
    /// `configure(outputStream:)` to fill in codec parameters *before*
    /// `avformat_write_header` — the muxer writes the audio sample entry from
    /// them.
    ///
    /// - Parameters:
    ///   - codecpar: the source stream's parameters.
    ///   - timeBase: the source stream's time base; packet timestamps arrive in it.
    ///   - globalHeader: set when the output format wants extradata in the
    ///     header (`AVFMT_GLOBALHEADER`). EAC3 has no extradata, but the flag
    ///     is what tells an encoder not to repeat headers in-band, so it is
    ///     passed through rather than assumed.
    ///   - dialogueBoost: when set, decoded frames pass a centre-favouring
    ///     filter graph before re-encoding (see `DialogueBoostFilter`).
    ///     Throws `dialogueBoostIneligible` for a source whose declared layout
    ///     has no centre to favour, so the caller can skip the rendition
    ///     instead of serving a duplicate of the base track.
    ///   - processing: night mode and the channel cap
    ///     (`BridgedAudioProcessing`); the default changes nothing.
    ///   - virtualizesForHeadphones: render the source's 5.1/7.1 bed
    ///     binaurally (`HeadphoneVirtualizer`) and encode stereo. Throws
    ///     `headphonesIneligible` for any other layout, or where the mixer
    ///     is unavailable, so the caller skips the rendition.
    init(
        codecpar: UnsafePointer<AVCodecParameters>,
        timeBase: AVRational,
        globalHeader: Bool,
        dialogueBoost: DialogueBoostLevel? = nil,
        virtualizesForHeadphones: Bool = false,
        targetCodec: AVCodecID = AudioBridge.defaultTargetCodec,
        processing: BridgedAudioProcessing = .init()
    ) throws {
        self.sourceTimeBase = timeBase

        let sourceChannels = codecpar.pointee.ch_layout.nb_channels
        // Shallow value copy so the immutable `codecpar` can be passed to the
        // layout API (which takes non-const pointers); never uninitialized,
        // because a custom-order layout's channel map still belongs to codecpar.
        var sourceParameterLayout = codecpar.pointee.ch_layout
        var sourceLayout = AVChannelLayout()
        defer { av_channel_layout_uninit(&sourceLayout) }
        if sourceChannels > 0, av_channel_layout_check(&sourceParameterLayout) != 0 {
            try FFmpegError.check(
                av_channel_layout_copy(&sourceLayout, &sourceParameterLayout),
                "av_channel_layout_copy(source)"
            )
        } else {
            // TrueHD/DTS can report an unresolved layout before the first frame
            // is decoded. The resampler reconfigures its *input* side per
            // frame, but the encoder's layout is fixed here — and promised in
            // the master's CHANNELS — so the guess is the encoder's width:
            // 5.1 for a compressed target, which cannot carry more anyway;
            // 7.1 for flac, where guessing 5.1 would fold the 7.1 the host
            // asked to keep (a narrower source is upmixed with silent
            // channels, which loses nothing). Its "2.1" for three channels
            // never reaches aac or flac: both key on the channel count alone.
            let guess: Int32 = targetCodec == AV_CODEC_ID_FLAC ? 8 : 6
            av_channel_layout_default(&sourceLayout, sourceChannels > 0 ? sourceChannels : guess)
        }

        var bed: HeadphoneVirtualizer.Bed?
        if virtualizesForHeadphones {
            // A count-only layout names no channels; read it as FFmpeg's
            // default for the count, which is what swresample assumes too.
            if sourceLayout.order == AV_CHANNEL_ORDER_UNSPEC {
                let count = sourceLayout.nb_channels
                av_channel_layout_uninit(&sourceLayout)
                av_channel_layout_default(&sourceLayout, count)
            }
            // Like the boost's, a precheck on the declared layout: decoded
            // frames of another layout are folded into this bed by the
            // resampler rather than failing the rendition.
            // Before any codec context is allocated: a throwing init never
            // reaches `deinit`, so a refusal after them would leak both.
            guard let found = HeadphoneVirtualizer.bed(for: sourceLayout) else {
                throw Failure.headphonesIneligible("\(Self.describe(sourceLayout)) is not a 5.1 or 7.1 bed")
            }
            guard HeadphoneVirtualizer.isAvailable else {
                throw Failure.headphonesIneligible("AUSpatialMixer is not available on this system")
            }
            bed = found
        }

        // Decoder.
        let codecID = codecpar.pointee.codec_id
        guard let decoder = avcodec_find_decoder(codecID) else {
            let name = avcodec_get_name(codecID).map { String(cString: $0) } ?? "unknown"
            throw Failure.decoderUnavailable(name)
        }
        guard let decCtx = avcodec_alloc_context3(decoder) else {
            throw Failure.allocationFailed("decoder context")
        }
        decoderCtx = decCtx
        try FFmpegError.check(
            avcodec_parameters_to_context(decCtx, codecpar),
            "avcodec_parameters_to_context(audio decoder)"
        )
        // Decoded frames get their PTS in this time base — the one packets
        // arrive in — which is what the anchoring math below assumes.
        decCtx.pointee.pkt_timebase = timeBase
        AudioDecoderOptions.apply(to: decCtx)
        try FFmpegError.check(avcodec_open2(decCtx, decoder, nil), "avcodec_open2(audio decoder)")

        // Encoder.
        guard let encoder = Self.findEncoder(targetCodec) else { throw Failure.encoderUnavailable }
        guard let encCtx = avcodec_alloc_context3(encoder) else {
            throw Failure.allocationFailed("encoder context")
        }
        encoderCtx = encCtx

        if let dialogueBoost {
            guard DialogueBoostFilter.isAvailable else {
                throw Failure.dialogueBoostIneligible("this FFmpeg build has no pan filter")
            }
            // The declared layout is a claim (see the guess above), so this is
            // a precheck, not the verdict: the filter re-derives eligibility
            // from every decoded frame and passes through if the claim lied.
            // Refusing here is what keeps a stereo track from paying for a
            // rendition that could only duplicate it.
            guard DialogueBoostFilter.layoutIsEligible(&sourceLayout) else {
                throw Failure.dialogueBoostIneligible(
                    "\(Self.describe(sourceLayout)) has no centre channel to favour"
                )
            }
        }
        // Night mode without the filter is skipped, not fatal: a track that
        // plays uncompressed beats one that does not play.
        let nightMode = processing.nightMode && DialogueBoostFilter.isNightModeAvailable
        if processing.nightMode, !nightMode {
            PrismCoreLog.notice("audio bridge: night mode skipped, this FFmpeg build has no acompressor filter")
        }
        if dialogueBoost != nil || nightMode {
            boostFilter = DialogueBoostFilter(level: dialogueBoost, nightMode: nightMode, timeBase: timeBase)
        }

        // Held locally until `self` is fully initialized (the end of `init`),
        // where it becomes `bedLayout`.
        var bedSource = AVChannelLayout()
        defer { av_channel_layout_uninit(&bedSource) }
        if bed != nil {
            try FFmpegError.check(av_channel_layout_copy(&bedSource, &sourceLayout), "av_channel_layout_copy(bed)")
            // What the encoder is negotiated for: the two ears. The channel
            // cap has nothing left to narrow.
            av_channel_layout_uninit(&sourceLayout)
            av_channel_layout_default(&sourceLayout, 2)
        }

        // The cap narrows what the encoder is negotiated for, after the boost
        // precheck read the real layout: the boost works on decoded frames,
        // and the resampler folds its output down to the capped layout.
        if let cap = processing.maxChannels, cap >= 1, Int(sourceLayout.nb_channels) > cap {
            av_channel_layout_uninit(&sourceLayout)
            av_channel_layout_default(&sourceLayout, Int32(cap))
        }

        var encoderLayout = try Self.negotiateLayout(for: encoder, source: sourceLayout)
        defer { av_channel_layout_uninit(&encoderLayout) }
        try FFmpegError.check(
            av_channel_layout_copy(&encCtx.pointee.ch_layout, &encoderLayout),
            "av_channel_layout_copy(encoder)"
        )

        let channels = encoderLayout.nb_channels
        encCtx.pointee.sample_rate = Self.negotiateSampleRate(
            for: encoder,
            source: codecpar.pointee.sample_rate
        )
        encCtx.pointee.sample_fmt = Self.negotiateSampleFormat(for: encoder)
        // An integer-only encoder (flac, alac) is handed 32-bit samples so
        // TrueHD's and DTS-HD MA's 24 bits survive a 16-bit first choice, and
        // told they are 24: what those decoders produce, and the deepest FLAC
        // FFmpeg writes without `-strict experimental`.
        if [AV_SAMPLE_FMT_S32, AV_SAMPLE_FMT_S32P].contains(encCtx.pointee.sample_fmt) {
            encCtx.pointee.bits_per_raw_sample = 24
        }
        // 128 kbps per channel: 256 stereo, 768 for 5.1 — the rates broadcast
        // EAC3 uses for the same layouts, comfortably transparent for a bed mix
        // and well inside what every HDMI sink accepts. A lossless target
        // ignores it.
        // A lossless encoder ignores it, and a number there would only make
        // `routeDescription` claim a rate the stream does not have.
        if avcodec_descriptor_get(targetCodec).map({ $0.pointee.props & AV_CODEC_PROP_LOSSLESS == 0 }) ?? true {
            encCtx.pointee.bit_rate = Int64(channels) * 128_000
        }
        // Encoder time base is samples: the only tick that can't drift against
        // the sample count the FIFO hands out.
        encCtx.pointee.time_base = AVRational(num: 1, den: encCtx.pointee.sample_rate)
        if globalHeader {
            encCtx.pointee.flags |= AV_CODEC_FLAG_GLOBAL_HEADER
        }
        try FFmpegError.check(avcodec_open2(encCtx, encoder, nil), "avcodec_open2(encoder)")

        // `frame_size` is authoritative only after open (1536 for EAC3). A zero
        // here would mean a variable-frame-size encoder, in which case any
        // chunk is legal and we pick something segment-friendly.
        let frameSize = encCtx.pointee.frame_size > 0 ? Int(encCtx.pointee.frame_size) : 1536
        let capabilities = encoder.pointee.capabilities
        let acceptsShortFrame =
            capabilities & AV_CODEC_CAP_VARIABLE_FRAME_SIZE != 0
            || capabilities & AV_CODEC_CAP_SMALL_LAST_FRAME != 0
        chunker = FrameChunker(frameSize: frameSize, padsFinalFrame: !acceptsShortFrame)
        clock = BridgeClock(
            sampleRate: encCtx.pointee.sample_rate,
            // A tenth of a second: larger than any jitter a container's audio
            // timestamps show, far smaller than a real gap (a missing chunk of
            // audio in a badly muxed MKV, or the seek discontinuity a later
            // phase's demand-driven producer will create).
            gapTolerance: Int64(encCtx.pointee.sample_rate) / 10
        )

        guard let fifo = av_audio_fifo_alloc(encCtx.pointee.sample_fmt, channels, Int32(frameSize * 4)) else {
            throw Failure.allocationFailed("audio FIFO")
        }
        self.fifo = fifo

        decodedFrame = av_frame_alloc()
        encodedPacket = av_packet_alloc()
        guard decodedFrame != nil, encodedPacket != nil else {
            throw Failure.allocationFailed("bridge frame/packet")
        }
        encoderFrame = try Self.makeEncoderFrame(encCtx, frameSize: frameSize)

        if let bed {
            // The renderer writes Float32 planes straight into the FIFO's
            // input; an encoder that wanted anything else would read them as
            // noise. AAC's only format is FLTP, so this guards a future target.
            guard encCtx.pointee.sample_fmt == AV_SAMPLE_FMT_FLTP, channels == 2 else {
                throw Failure.headphonesIneligible("the encoder does not take planar float stereo")
            }
            try FFmpegError.check(av_channel_layout_copy(&bedLayout, &bedSource), "av_channel_layout_copy(bed)")
            virtualizer = try HeadphoneVirtualizer(bed: bed, sampleRate: Double(encCtx.pointee.sample_rate))
        }
    }

    deinit {
        close()
    }

    func close() {
        boostFilter?.close()
        boostFilter = nil
        virtualizer = nil
        av_channel_layout_uninit(&bedLayout)
        if bedData != nil {
            av_freep(&bedData!.pointee)
            av_freep(&bedData)
            bedCapacity = 0
        }
        av_frame_free(&decodedFrame)
        av_frame_free(&encoderFrame)
        av_packet_free(&encodedPacket)
        if let fifo {
            av_audio_fifo_free(fifo)
            self.fifo = nil
        }
        if swrCtx != nil {
            swr_free(&swrCtx)
        }
        av_channel_layout_uninit(&swrInLayout)
        if convertedData != nil {
            av_freep(&convertedData!.pointee)
            av_freep(&convertedData)
            convertedCapacity = 0
        }
        if decoderCtx != nil { avcodec_free_context(&decoderCtx) }
        if encoderCtx != nil { avcodec_free_context(&encoderCtx) }
    }

    /// Re-anchor without rebuilding: the decoder, resampler and filter graph
    /// all survive a demand-driven seek, only their BUFFERED state is stale —
    /// decoder frames from before the jump, PCM in the FIFO, the resampler's
    /// delay line, and the clock's notion of where the next frame should land.
    /// Opening a fresh bridge per seek (decoder open, encoder open, FIFO,
    /// frame allocations — per rendition, per seek) was most of what a scrub
    /// cost on a bridged track; this is the cheap equivalent. The muxer is
    /// still rebuilt by the caller (frag_discont needs a new one for the tfdt).
    ///
    /// The encoder is the one codec context that does NOT simply survive.
    /// EAC3 hands back a packet for every frame it is given, so it holds
    /// nothing — but the native `aac` encoder (the target in every build
    /// without an eac3 encoder, i.e. stock MPVKit) keeps two frames of
    /// look-ahead/overlap, and it has no `AV_CODEC_CAP_ENCODER_FLUSH`, so
    /// `avcodec_flush_buffers` is a no-op on it. Those two frames belong to the
    /// position before the jump: the first packets after a re-anchor to an
    /// EARLIER position were stamped with the old position's times
    /// (`Queue input is backward in time`), and the muxer refused the step
    /// back (`non monotonically increasing dts`, `av_interleaved_write_frame`
    /// -22) — which ended the remux, and with it the playback, a minute after
    /// the seek, when AVPlayer had played out what it had buffered. Such an
    /// encoder is re-opened with the same parameters instead; that is a few
    /// milliseconds, nothing like the cost of a whole new bridge.
    ///
    /// Not after `flush`: EOF put both codec contexts into their terminal
    /// drain state, and while `avcodec_flush_buffers` revives a decoder, an
    /// encoder without `AV_CODEC_CAP_ENCODER_FLUSH` (EAC3's) cannot be
    /// reopened that way — `feed` would return at once and every reproduced
    /// segment would be silent (review finding). `isDrained` tells the
    /// caller to rebuild instead; a re-anchor after EOF is the rarer case.
    var isDrained: Bool { drained }

    func reset() throws {
        progress = AudioBridgeProgress()
        progress.encoderFrameSamples = Int(encoderCtx?.pointee.frame_size ?? 0)
        onProgress?(progress)
        if let decoderCtx { avcodec_flush_buffers(decoderCtx) }
        inputDrained = false
        if let fifo { av_audio_fifo_reset(fifo) }
        // The resampler's delay line belongs to the old position; dropping
        // the context makes `reconfigureResamplerIfNeeded` build a fresh one
        // on the next frame, exactly as for a format change.
        if swrCtx != nil { swr_free(&swrCtx) }
        swrInFormat = AV_SAMPLE_FMT_NONE
        swrInRate = 0
        boostFilter?.reset()
        virtualizer?.reset()
        chunker.reset()
        clock.reset()
        corruption.endRun()
        try reopenEncoderIfItKeepsFrames()
    }

    /// Replaces an encoder that still holds frames of the old position (see
    /// `reset()`) by a freshly opened one with the same parameters. The muxer
    /// the caller builds next reads its stream description from the new
    /// context; it is identical (same layout, rate, bit rate, global header),
    /// so the init segment already served stays valid.
    private func reopenEncoderIfItKeepsFrames() throws {
        guard let old = encoderCtx, let codec = old.pointee.codec else { return }
        let capabilities = codec.pointee.capabilities
        // Only an encoder that delays its output has anything left inside, and
        // only one without ENCODER_FLUSH cannot be emptied in place.
        guard capabilities & AV_CODEC_CAP_DELAY != 0, capabilities & AV_CODEC_CAP_ENCODER_FLUSH == 0 else { return }

        guard let fresh = avcodec_alloc_context3(codec) else {
            throw Failure.allocationFailed("encoder context")
        }
        var candidate: UnsafeMutablePointer<AVCodecContext>? = fresh
        do {
            try FFmpegError.check(
                av_channel_layout_copy(&fresh.pointee.ch_layout, &old.pointee.ch_layout),
                "av_channel_layout_copy(encoder, re-anchor)"
            )
            fresh.pointee.sample_rate = old.pointee.sample_rate
            fresh.pointee.sample_fmt = old.pointee.sample_fmt
            fresh.pointee.bits_per_raw_sample = old.pointee.bits_per_raw_sample
            fresh.pointee.bit_rate = old.pointee.bit_rate
            fresh.pointee.time_base = old.pointee.time_base
            // The only flag `init` sets; the others on `old` may have been
            // changed by the encoder itself when it opened.
            if old.pointee.flags & AV_CODEC_FLAG_GLOBAL_HEADER != 0 {
                fresh.pointee.flags |= AV_CODEC_FLAG_GLOBAL_HEADER
            }
            try FFmpegError.check(avcodec_open2(fresh, codec, nil), "avcodec_open2(encoder, re-anchor)")
        } catch {
            avcodec_free_context(&candidate)
            throw error
        }
        var previous: UnsafeMutablePointer<AVCodecContext>? = old
        encoderCtx = fresh
        avcodec_free_context(&previous)
    }

    // MARK: - Output stream description

    /// Time base of the packets `feed`/`flush` emit (1/sample_rate).
    var timeBase: AVRational {
        encoderCtx?.pointee.time_base ?? AVRational(num: 1, den: 48_000)
    }

    /// FFmpeg's name for the codec this bridge emits (`eac3` or `aac`) — the
    /// honest source of the rendition's `CODECS` tag.
    var outputCodecName: String? {
        guard let encoderCtx else { return nil }
        return avcodec_get_name(encoderCtx.pointee.codec_id).map { String(cString: $0) }
    }

    /// Channels the encoder actually emits — the negotiated layout, not the
    /// source's (FFmpeg's EAC3 encoder caps at 6, so a 7.1 source leaves as
    /// 5.1). This is the honest `CHANNELS` value for the rendition.
    var outputChannelCount: Int? {
        guard let encoderCtx, encoderCtx.pointee.ch_layout.nb_channels > 0 else { return nil }
        return Int(encoderCtx.pointee.ch_layout.nb_channels)
    }

    /// Human-readable "what did we do to this track", for diagnostics and for
    /// the host's track UI (`"TrueHD 7.1 → EAC3 5.1"`).
    var routeDescription: String {
        guard let decoderCtx, let encoderCtx else { return "audio bridge (closed)" }
        let from = avcodec_get_name(decoderCtx.pointee.codec_id).map { String(cString: $0) } ?? "?"
        let to = avcodec_get_name(encoderCtx.pointee.codec_id).map { String(cString: $0) } ?? "?"
        let boost = (boostFilter?.level.map { " + dialogue boost (\($0.rawValue))" } ?? "")
            + (boostFilter?.nightMode == true ? " + night mode" : "")
            + (virtualizer != nil ? " + headphone virtualizer" : "")
        return "\(from) \(Self.describe(decoderCtx.pointee.ch_layout))"
            + " → \(to) \(Self.describe(encoderCtx.pointee.ch_layout))"
            + (encoderCtx.pointee.bit_rate > 0 ? " @ \(encoderCtx.pointee.bit_rate / 1000) kbps" : " lossless")
            + boost
    }

    /// Fill an output stream's `codecpar` from the encoder — the parameters the
    /// muxer needs, taken from the context that will actually produce the
    /// packets (never copied from the source, whose codec no longer applies).
    func configure(outputStream: UnsafeMutablePointer<AVStream>) throws {
        guard let encoderCtx else { throw Failure.encoderUnavailable }
        try FFmpegError.check(
            avcodec_parameters_from_context(outputStream.pointee.codecpar, encoderCtx),
            "avcodec_parameters_from_context(encoder)"
        )
        outputStream.pointee.time_base = encoderCtx.pointee.time_base
    }

    // MARK: - Feeding

    /// Push one compressed source packet through the pipeline, emitting however
    /// many EAC3 packets the accumulated PCM completed (frequently zero, since
    /// input and output framing don't line up).
    func feed(_ packet: UnsafeMutablePointer<AVPacket>, emit: Emit) throws {
        guard !drained, let decoderCtx else { return }
        progress.inputPackets += 1
        progress.encoderFrameSamples = Int(encoderCtx?.pointee.frame_size ?? 0)
        defer { onProgress?(progress) }
        let sendResult = avcodec_send_packet(decoderCtx, packet)
        // `avcodec_send_packet` already decodes, so a corrupt packet is
        // refused here as often as in the drain — and is consumed either way.
        if sendResult < 0, sendResult != swift_AVERROR(EAGAIN) {
            try skipCorruptPacket(sendResult, "avcodec_send_packet(audio)")
        }
        try drainDecoder(emit: emit)
        // EAGAIN means the decoder still holds output; the drain above cleared
        // it, so the packet is safe to re-offer.
        if sendResult == swift_AVERROR(EAGAIN) {
            let retried = avcodec_send_packet(decoderCtx, packet)
            if retried < 0 { try skipCorruptPacket(retried, "avcodec_send_packet(audio, retry)") }
            try drainDecoder(emit: emit)
        }
    }

    /// A packet the decoder refused becomes a hole in this track instead of
    /// the end of it (`CorruptPacketRun`); anything else throws as before.
    private func skipCorruptPacket(_ code: Int32, _ operation: String) throws {
        try corruption.skip(code, operation)
        progress.corruptPackets += 1
        // The audio that did not come out still takes its time. Most lost
        // packets are far shorter than the clock's gap tolerance, so without
        // this each one would pull everything after it earlier for good.
        clock.expectGap()
    }

    /// End of source: drain decoder, resampler, FIFO and encoder in that order.
    /// After this the bridge is spent (see `drained`).
    func flush(emit: Emit) throws {
        guard !drained, let encoderCtx else { return }
        defer { onProgress?(progress) }

        try drainInput(emit: emit)

        // Resampler tail: whatever its internal delay line still holds.
        if swrCtx != nil {
            try convertIntoFIFO(frame: nil)
        }
        try encodeFromFIFO(final: true, emit: emit)

        drained = true
        try FFmpegError.check(avcodec_send_frame(encoderCtx, nil), "avcodec_send_frame(flush)")
        try drainEncoder(emit: emit)
        if progress.inputPackets > 0 && progress.outputPackets == 0 {
            throw AudioBridgeFailure.producedNoAudio(progress)
        }
    }

    /// The decoder's and the boost graph's tails into the FIFO — once: a decoder
    /// drained twice answers EOF as an error.
    private func drainInput(emit: Emit) throws {
        guard !inputDrained, let decoderCtx else { return }
        inputDrained = true
        try FFmpegError.check(
            avcodec_send_packet(decoderCtx, nil),
            "avcodec_send_packet(audio, flush)"
        )
        try drainDecoder(emit: emit)

        // Boost-graph tail before the resampler's: downstream stages drain in
        // pipeline order or the last frames land behind earlier ones.
        if let boostFilter {
            try boostFilter.flush { filtered in
                try self.absorb(filtered)
            }
        }
    }

    /// Silence from where the output stands up to `end` (encoder ticks), for
    /// a planned slot that carried no audio (`AudioRenditionWriter`): a track
    /// that ended before its video, or a gap a whole segment long. `start`
    /// places it when nothing has been heard yet (a rendition armed past its
    /// track's end). `final`: the source has ended, so the decoder's and the
    /// resampler's tails go first; call `flush` after.
    ///
    /// Not the drift `BridgeClock` avoids by re-anchoring: the silence ends on
    /// the slot's boundary, and audio that resumes later re-anchors the clock
    /// on its own timestamp, which lies past it.
    ///
    /// The silence continues the output when it stands within the clock's gap
    /// tolerance of `start`. Further back, the slot before was already cut: the
    /// silence opens a new fragment, so it starts at `start` — continued from
    /// the old position instead, the fragment's `tfdt` would sit seconds before
    /// its slot. What is still buffered of the old audio (a decoder's held
    /// frame, less than one encoder frame in the FIFO: the very end of the
    /// track) is dropped with the old timeline; it belongs to a slot already cut.
    /// Mid-stream, a decoder's held frame is dropped either way: it would come
    /// out after the silence when the audio resumes.
    /// Whether `padSilence(from: start, …)` starts a new timeline (see there): the
    /// muxer has to be told before the first packet (`FMP4SegmentWriter.markDiscontinuity`).
    func padOpensNewTimeline(from start: Int64) -> Bool {
        guard let fifo else { return false }
        return clock.isAnchored && clock.nextPTS + Int64(av_audio_fifo_size(fifo)) < start - clock.gapTolerance
    }

    func padSilence(from start: Int64, until end: Int64, final: Bool, emit: Emit) throws {
        guard !drained, let encoderCtx, let fifo else { return }
        let gap = padOpensNewTimeline(from: start)
        if final, !gap {
            try drainInput(emit: emit)
            if swrCtx != nil {
                try convertIntoFIFO(frame: nil)
            }
        } else {
            if let decoderCtx { avcodec_flush_buffers(decoderCtx) }
            boostFilter?.reset()
            virtualizer?.reset()
            // The end of the source either way: `flush` has nothing left to drain.
            if final { inputDrained = true }
        }
        if gap {
            try restartTimeline()
        }
        let depth = Int64(av_audio_fifo_size(fifo))
        let position = clock.isAnchored ? clock.nextPTS + depth : start
        guard end > position else { return }
        if !clock.isAnchored {
            clock.observe(framePTS: start, frameSamples: Int(end - start), fifoDepth: Int(depth))
        }
        let channels = encoderCtx.pointee.ch_layout.nb_channels
        var remaining = end - position
        while remaining > 0 {
            let samples = Int32(min(remaining, 4_096))
            try growConvertedBuffer(to: samples)
            try FFmpegError.check(
                av_samples_set_silence(convertedData, 0, samples, channels, encoderCtx.pointee.sample_fmt),
                "av_samples_set_silence"
            )
            try FFmpegError.check(
                av_audio_fifo_realloc(fifo, av_audio_fifo_size(fifo) + samples),
                "av_audio_fifo_realloc"
            )
            let planes = UnsafeMutableRawPointer(convertedData!)
                .assumingMemoryBound(to: UnsafeMutableRawPointer?.self)
            try FFmpegError.check(av_audio_fifo_write(fifo, planes, samples), "av_audio_fifo_write")
            chunker.appended(Int(samples))
            remaining -= Int64(samples)
        }
        try encodeFromFIFO(final: false, emit: emit)
    }

    /// Forget the output timeline without touching the decoder: buffered samples,
    /// the resampler's delay line, an encoder that holds frames, the clock.
    private func restartTimeline() throws {
        if let fifo { av_audio_fifo_reset(fifo) }
        if swrCtx != nil { swr_free(&swrCtx) }
        swrInFormat = AV_SAMPLE_FMT_NONE
        swrInRate = 0
        virtualizer?.reset()
        chunker.reset()
        clock.reset()
        try reopenEncoderIfItKeepsFrames()
    }

    private func drainDecoder(emit: Emit) throws {
        guard let decoderCtx, let frame = decodedFrame else { return }
        while true {
            let result = avcodec_receive_frame(decoderCtx, frame)
            if result == swift_AVERROR(EAGAIN) || result == swift_AVERROR_EOF() { return }
            if result < 0 {
                try skipCorruptPacket(result, "avcodec_receive_frame(audio)")
                continue
            }
            corruption.endRun()
            progress.decodedFrames += 1
            defer { av_frame_unref(frame) }

            if let boostFilter {
                // Frames come out of the graph in the same time base with the
                // same sample count, so the clock and FIFO logic in `absorb`
                // don't know the detour happened.
                try boostFilter.push(frame) { filtered in
                    try self.absorb(filtered)
                }
            } else {
                try absorb(frame)
            }
            try encodeFromFIFO(final: false, emit: emit)
        }
    }

    /// One decoded (or filtered) frame into the FIFO, resampler reconfigured
    /// and the clock told first — the invariant order of the ingest side.
    private func absorb(_ frame: UnsafeMutablePointer<AVFrame>) throws {
        try reconfigureResamplerIfNeeded(for: frame)
        noteTimestamps(of: frame)
        try convertIntoFIFO(frame: frame)
    }

    // MARK: - Resampling

    private func reconfigureResamplerIfNeeded(for frame: UnsafeMutablePointer<AVFrame>) throws {
        guard let encoderCtx else { return }
        let frameFormat = AVSampleFormat(rawValue: frame.pointee.format)
        let matches = swrCtx != nil
            && frameFormat == swrInFormat
            && frame.pointee.sample_rate == swrInRate
            && av_channel_layout_compare(&frame.pointee.ch_layout, &swrInLayout) == 0
        if matches { return }

        // A reconfiguration drops whatever the old context buffered. That only
        // happens on the first frame or on a genuine mid-stream format change
        // (a container splicing two encodings), where a sub-millisecond seam is
        // the cheaper outcome than a rebuilt-and-resynced pipeline.
        if swrCtx != nil {
            swr_free(&swrCtx)
        }

        // A headphone bridge resamples into the bed the virtualizer places,
        // not into the encoder's stereo: folded first, there would be nothing
        // left to place.
        let headphones = virtualizer != nil
        var outputLayout = AVChannelLayout()
        defer { av_channel_layout_uninit(&outputLayout) }
        if headphones {
            try FFmpegError.check(av_channel_layout_copy(&outputLayout, &bedLayout), "av_channel_layout_copy(resampler output)")
        } else {
            try FFmpegError.check(
                av_channel_layout_copy(&outputLayout, &encoderCtx.pointee.ch_layout),
                "av_channel_layout_copy(resampler output)"
            )
        }
        var newContext: OpaquePointer?
        try FFmpegError.check(
            swr_alloc_set_opts2(
                &newContext,
                &outputLayout,
                headphones ? AV_SAMPLE_FMT_FLTP : encoderCtx.pointee.sample_fmt,
                encoderCtx.pointee.sample_rate,
                &frame.pointee.ch_layout,
                frameFormat,
                frame.pointee.sample_rate,
                0,
                nil
            ),
            "swr_alloc_set_opts2"
        )
        guard let newContext else { throw Failure.allocationFailed("resampler") }
        try FFmpegError.check(swr_init(newContext), "swr_init")
        swrCtx = newContext

        swrInFormat = frameFormat
        swrInRate = frame.pointee.sample_rate
        av_channel_layout_uninit(&swrInLayout)
        try FFmpegError.check(
            av_channel_layout_copy(&swrInLayout, &frame.pointee.ch_layout),
            "av_channel_layout_copy(resampler input)"
        )
    }

    /// Resample one frame (or `nil` to drain the delay line) and append the
    /// result to the FIFO.
    private func convertIntoFIFO(frame: UnsafeMutablePointer<AVFrame>?) throws {
        // The encoder only has to exist — its context is not read on this path.
        guard encoderCtx != nil, let swr = swrCtx, let fifo else { return }

        let inSamples = frame?.pointee.nb_samples ?? 0
        // Ask the resampler how much it may produce: rate conversion and its
        // own delay both make this larger than the input count.
        let outSamples = Int32(swr_get_out_samples(swr, inSamples))
        guard outSamples > 0 else { return }
        try growConvertedBuffer(to: outSamples)

        let inputPlanes: UnsafeMutablePointer<UnsafePointer<UInt8>?>? = frame.flatMap {
            UnsafeMutableRawPointer($0.pointee.extended_data)?
                .assumingMemoryBound(to: UnsafePointer<UInt8>?.self)
        }
        if virtualizer != nil {
            try growBedBuffer(to: outSamples)
        }
        let produced = swr_convert(swr, virtualizer != nil ? bedData : convertedData, outSamples, inputPlanes, inSamples)
        try FFmpegError.check(produced, "swr_convert")
        guard produced > 0 else { return }
        if let virtualizer, let bedData, let convertedData {
            try virtualizer.render(bedData, into: convertedData, frames: Int(produced))
        }

        try FFmpegError.check(
            av_audio_fifo_realloc(fifo, av_audio_fifo_size(fifo) + produced),
            "av_audio_fifo_realloc"
        )
        let planes = UnsafeMutableRawPointer(convertedData!)
            .assumingMemoryBound(to: UnsafeMutableRawPointer?.self)
        try FFmpegError.check(
            av_audio_fifo_write(fifo, planes, produced),
            "av_audio_fifo_write"
        )
        chunker.appended(Int(produced))
        progress.resampledSamples += Int(produced)
    }

    /// The resampler's output on a headphone bridge: the bed's planes,
    /// FLTP, grown on demand like `convertedData`.
    private func growBedBuffer(to samples: Int32) throws {
        if bedCapacity >= samples, bedData != nil { return }
        if bedData != nil {
            av_freep(&bedData!.pointee)
            av_freep(&bedData)
        }
        try FFmpegError.check(
            av_samples_alloc_array_and_samples(&bedData, nil, bedLayout.nb_channels, samples, AV_SAMPLE_FMT_FLTP, 0),
            "av_samples_alloc_array_and_samples(bed)"
        )
        bedCapacity = samples
    }

    private func growConvertedBuffer(to samples: Int32) throws {
        guard let encoderCtx else { return }
        if convertedCapacity >= samples, convertedData != nil { return }
        if convertedData != nil {
            av_freep(&convertedData!.pointee)
            av_freep(&convertedData)
        }
        try FFmpegError.check(
            av_samples_alloc_array_and_samples(
                &convertedData,
                nil,
                encoderCtx.pointee.ch_layout.nb_channels,
                samples,
                encoderCtx.pointee.sample_fmt,
                0
            ),
            "av_samples_alloc_array_and_samples"
        )
        convertedCapacity = samples
    }

    // MARK: - Timestamps

    /// Convert the frame's source timestamp into encoder ticks and let the
    /// clock decide whether this frame continues the timeline or re-anchors it.
    private func noteTimestamps(of frame: UnsafeMutablePointer<AVFrame>) {
        guard let encoderCtx, let fifo else { return }
        let outRate = Int64(encoderCtx.pointee.sample_rate)
        let raw = frame.pointee.pts != swift_AV_NOPTS_VALUE()
            ? frame.pointee.pts
            : frame.pointee.best_effort_timestamp

        let pts: Int64? = raw != swift_AV_NOPTS_VALUE()
            ? av_rescale_q(raw, sourceTimeBase, encoderCtx.pointee.time_base)
            : nil
        // The frame's duration expressed in output samples, so the clock can
        // predict where the next frame should land regardless of the rate
        // conversion the resampler is doing.
        let sourceRate = Int64(frame.pointee.sample_rate > 0 ? frame.pointee.sample_rate : encoderCtx.pointee.sample_rate)
        let samplesAtOutputRate = Int(av_rescale(Int64(frame.pointee.nb_samples), outRate, sourceRate))

        let depth = Int(av_audio_fifo_size(fifo))
        clock.observe(framePTS: pts, frameSamples: samplesAtOutputRate, fifoDepth: depth)
    }

    // MARK: - Encoding

    private func encodeFromFIFO(final: Bool, emit: Emit) throws {
        guard let encoderCtx, let fifo, let frame = encoderFrame else { return }
        while let chunk = final ? chunker.nextChunkForFlush() : chunker.nextFullChunk() {
            try FFmpegError.check(av_frame_make_writable(frame), "av_frame_make_writable")
            let planes = UnsafeMutableRawPointer(frame.pointee.extended_data)!
                .assumingMemoryBound(to: UnsafeMutableRawPointer?.self)
            let read = av_audio_fifo_read(fifo, planes, Int32(chunk.samples))
            try FFmpegError.check(read, "av_audio_fifo_read")
            guard read > 0 else { break }

            if chunk.silencePadding > 0 {
                // Only ever the last frame at EOF: the encoder's fixed framing
                // has to be satisfied, so the tail gets up to 1535 samples
                // (32 ms) of silence. This is not gap filling — a *gap* inside
                // the stream re-anchors the clock instead, because fabricating
                // PCM to cover it would drift audio against video for the rest
                // of the file.
                av_samples_set_silence(
                    frame.pointee.extended_data,
                    Int32(chunk.samples),
                    Int32(chunk.silencePadding),
                    encoderCtx.pointee.ch_layout.nb_channels,
                    encoderCtx.pointee.sample_fmt
                )
            }
            let frameSamples = chunk.samples + chunk.silencePadding
            frame.pointee.nb_samples = Int32(frameSamples)
            // Advance by the real sample count: padding is a codec framing
            // artefact, not duration the source had.
            let pts = clock.stamp(chunk.samples)
            frame.pointee.pts = pts
            frame.pointee.duration = Int64(frameSamples)

            try FFmpegError.check(avcodec_send_frame(encoderCtx, frame), "avcodec_send_frame(encoder)")
            try drainEncoder(emit: emit)
        }
    }

    private func drainEncoder(emit: Emit) throws {
        guard let encoderCtx, let packet = encodedPacket else { return }
        while true {
            let result = avcodec_receive_packet(encoderCtx, packet)
            if result == swift_AVERROR(EAGAIN) || result == swift_AVERROR_EOF() { return }
            try FFmpegError.check(result, "avcodec_receive_packet(encoder)")
            defer { av_packet_unref(packet) }
            // flac's flush hands back an empty packet whose only content is
            // the final STREAMINFO as side data. The init segment already has
            // the header; an empty sample would only be bumped onto the
            // timeline by the sanitizer and land in the last fragment.
            guard packet.pointee.size > 0 else { continue }
            // EAC3 has no reordering, so dts follows pts; being explicit keeps
            // the muxer from inventing one.
            if packet.pointee.dts == swift_AV_NOPTS_VALUE() {
                packet.pointee.dts = packet.pointee.pts
            }
            packet.pointee.pos = -1
            try emit(packet)
            progress.outputPackets += 1
        }
    }

    // MARK: - Encoder capability negotiation

    /// Pick the encoder layout closest to the source's.
    ///
    /// FFmpeg's EAC3 encoder tops out at 5.1 — it declares mono … 5.1 and
    /// nothing wider — so a 7.1 TrueHD or DTS-HD MA source is downmixed to 5.1
    /// by the resampler rather than refused. Negotiating against the encoder's
    /// declared list instead of hardcoding that keeps the code honest if a
    /// build ever ships a wider EAC3 encoder (or a different target codec).
    private static func negotiateLayout(
        for encoder: UnsafePointer<AVCodec>,
        source: AVChannelLayout
    ) throws -> AVChannelLayout {
        var source = source
        var result = AVChannelLayout()

        // FLAC fixes the meaning of each channel count (RFC 9639 §9.1.3) and,
        // like aac, publishes no list — so the any-layout branch below would
        // copy a "2.1" (FL FR LFE) straight through, and the decoder would
        // read it as FL FR FC: the LFE in the centre speaker. Its own layout
        // for the count instead, and the resampler moves the channels.
        if encoder.pointee.id == AV_CODEC_ID_FLAC, source.nb_channels > 0 {
            return try flacLayout(channels: source.nb_channels)
        }

        var raw: UnsafeRawPointer?
        var count: Int32 = 0
        let query = avcodec_get_supported_config(
            nil, encoder, AV_CODEC_CONFIG_CHANNEL_LAYOUT, 0, &raw, &count
        )
        // No list means "anything goes" — keep the source layout. This is the
        // branch FFmpeg's `aac` encoder actually takes (it publishes no
        // supported-layout list), so the standardization below — not the
        // list-driven cap after the guard — is what an AAC target sees.
        guard query >= 0, let raw, count > 0 else {
            // A source like "5.1(side)" (surround at the side positions,
            // rather than the standard "5.1(back)") has no match in the
            // implicit MPEG-4 channel-configuration table, so FFmpeg's aac
            // encoder falls back to an explicit Program Config Element to
            // describe it — and Apple's AudioToolbox AAC decoder does not
            // reliably parse PCE-only channel configs, which silently fails
            // AVPlayer's asset validation for the whole HLS master (no
            // errorLog/accessLog detail).
            // `aacLayout` picks the standard "back"-surround layout for a
            // channel count instead, which always has a plain implicit
            // channelConfiguration and decodes normally — trading side/back
            // positional fidelity AVPlayer couldn't render anyway for a
            // rendition that actually plays.
            let encoderName = avcodec_get_name(encoder.pointee.id).map { String(cString: $0) } ?? "?"
            if encoderName == "aac", source.nb_channels > 0 {
                return try aacLayout(channels: source.nb_channels)
            }
            try FFmpegError.check(
                av_channel_layout_copy(&result, &source),
                "av_channel_layout_copy(any-layout encoder)"
            )
            return result
        }

        let supported = raw.assumingMemoryBound(to: AVChannelLayout.self)
        var exact: AVChannelLayout?
        var widestFit: AVChannelLayout?
        for index in 0..<Int(count) {
            var candidate = supported[index]
            guard candidate.nb_channels > 0 else { break }
            if av_channel_layout_compare(&candidate, &source) == 0 {
                exact = candidate
                break
            }
            // Otherwise: the most channels that don't exceed the source, so a
            // 7.1 source lands on 5.1 and a mono source stays mono.
            if candidate.nb_channels <= source.nb_channels,
               candidate.nb_channels > (widestFit?.nb_channels ?? 0) {
                widestFit = candidate
            }
        }
        guard var chosen = exact ?? widestFit else {
            throw Failure.channelLayoutUnsupported(source.nb_channels)
        }
        // Same reasoning as the any-layout branch above, for a build whose
        // aac encoder does publish a supported-layout list: don't hand it a
        // positional (e.g. side-surround) layout it would need a PCE to
        // describe.
        let encoderName = avcodec_get_name(encoder.pointee.id).map { String(cString: $0) } ?? "?"
        if encoderName == "aac" {
            return try aacLayout(channels: chosen.nb_channels)
        }
        try FFmpegError.check(
            av_channel_layout_copy(&result, &chosen),
            "av_channel_layout_copy(negotiated)"
        )
        return result
    }

    /// The aac encoder's layout for a channel count: one of the layouts it
    /// signals with an implicit channelConfiguration (`aac_normal_chan_layouts`
    /// in libavcodec), never one that needs a PCE.
    ///
    /// Not `av_channel_layout_default`: its 3-channel answer is "2.1" (FL FR
    /// LFE), which has no channelConfiguration, so the encoder writes a PCE
    /// and Apple's decoder rejects the rendition — the same failure the
    /// side-surround standardization above exists to avoid. The other
    /// defaults happen to be normal layouts, but naming every count keeps one
    /// FFmpeg table from deciding playability. The resampler routes a
    /// side-surround source's SL/SR into BL/BR by itself; no reorder here.
    private static func aacLayout(channels: Int32) throws -> AVChannelLayout {
        let name = switch channels {
        case ...1: "mono"
        case 2: "stereo"
        case 3: "3.0"
        case 4: "4.0"
        case 5: "5.0"
        default: "5.1"
        }
        var layout = AVChannelLayout()
        try FFmpegError.check(
            av_channel_layout_from_string(&layout, name),
            "av_channel_layout_from_string(\(name))"
        )
        return layout
    }

    /// FLAC's channel assignment for a count, as libavcodec's flac decoder
    /// reads it back out of an MP4 (no channel-mask tag there: five and six
    /// channels come back as the SIDE variants); wider than 8 is folded to
    /// 7.1, the most FLAC carries.
    private static func flacLayout(channels: Int32) throws -> AVChannelLayout {
        let name = switch channels {
        case ...1: "mono"
        case 2: "stereo"
        case 3: "3.0"
        case 4: "quad"
        case 5: "5.0(side)"
        case 6: "5.1(side)"
        case 7: "6.1"
        default: "7.1"
        }
        var layout = AVChannelLayout()
        try FFmpegError.check(
            av_channel_layout_from_string(&layout, name),
            "av_channel_layout_from_string(\(name))"
        )
        return layout
    }

    /// 48 kHz unless the source already sits on another rate the encoder
    /// supports — resampling rate is avoidable work and a small quality loss.
    private static func negotiateSampleRate(for encoder: UnsafePointer<AVCodec>, source: Int32) -> Int32 {
        var raw: UnsafeRawPointer?
        var count: Int32 = 0
        let query = avcodec_get_supported_config(
            nil, encoder, AV_CODEC_CONFIG_SAMPLE_RATE, 0, &raw, &count
        )
        guard query >= 0, let raw, count > 0 else { return source > 0 ? source : 48_000 }
        let rates = raw.assumingMemoryBound(to: Int32.self)
        var supported: [Int32] = []
        for index in 0..<Int(count) where rates[index] > 0 {
            supported.append(rates[index])
        }
        if supported.contains(source) { return source }
        if supported.contains(48_000) { return 48_000 }
        return supported.max() ?? 48_000
    }

    /// EAC3 and AAC are FLTP-only. A lossless encoder lists integer formats,
    /// 16-bit first — taking the first would truncate a 24-bit source to 16,
    /// so the widest one wins there.
    private static func negotiateSampleFormat(for encoder: UnsafePointer<AVCodec>) -> AVSampleFormat {
        var raw: UnsafeRawPointer?
        var count: Int32 = 0
        let query = avcodec_get_supported_config(
            nil, encoder, AV_CODEC_CONFIG_SAMPLE_FORMAT, 0, &raw, &count
        )
        guard query >= 0, let raw, count > 0 else { return AV_SAMPLE_FMT_FLTP }
        let buffer = UnsafeBufferPointer(start: raw.assumingMemoryBound(to: AVSampleFormat.self), count: Int(count))
        let formats = buffer.prefix { $0 != AV_SAMPLE_FMT_NONE }
        for preferred in [AV_SAMPLE_FMT_FLTP, AV_SAMPLE_FMT_S32, AV_SAMPLE_FMT_S32P] where formats.contains(preferred) {
            return preferred
        }
        return formats.first ?? AV_SAMPLE_FMT_FLTP
    }

    private static func makeEncoderFrame(
        _ encoderCtx: UnsafeMutablePointer<AVCodecContext>,
        frameSize: Int
    ) throws -> UnsafeMutablePointer<AVFrame> {
        guard let frame = av_frame_alloc() else {
            throw Failure.allocationFailed("encoder frame")
        }
        frame.pointee.nb_samples = Int32(frameSize)
        frame.pointee.format = encoderCtx.pointee.sample_fmt.rawValue
        frame.pointee.sample_rate = encoderCtx.pointee.sample_rate
        try FFmpegError.check(
            av_channel_layout_copy(&frame.pointee.ch_layout, &encoderCtx.pointee.ch_layout),
            "av_channel_layout_copy(encoder frame)"
        )
        try FFmpegError.check(av_frame_get_buffer(frame, 0), "av_frame_get_buffer(audio)")
        return frame
    }

    private static func describe(_ layout: AVChannelLayout) -> String {
        var layout = layout
        var buffer = [CChar](repeating: 0, count: 64)
        guard av_channel_layout_describe(&layout, &buffer, buffer.count) > 0 else {
            return "\(layout.nb_channels)ch"
        }
        return String(cString: buffer)
    }
}

// MARK: - Pure helpers

/// Turns "however many samples the resampler just produced" into the exact
/// frames a fixed-frame-size encoder accepts.
///
/// Split out from the bridge because the arithmetic is where an off-by-one
/// silently becomes a click every 32 ms, and it's testable without media: it
/// only tracks a sample count that mirrors the C FIFO's depth.
struct FrameChunker {
    /// Samples per encoder frame (1536 for EAC3).
    let frameSize: Int
    /// Whether a short final frame has to be padded with silence. False for
    /// encoders advertising `SMALL_LAST_FRAME`/`VARIABLE_FRAME_SIZE`.
    let padsFinalFrame: Bool

    /// Samples believed to be sitting in the FIFO.
    private(set) var pending = 0

    init(frameSize: Int, padsFinalFrame: Bool) {
        self.frameSize = max(1, frameSize)
        self.padsFinalFrame = padsFinalFrame
    }

    struct Chunk: Equatable {
        /// Real samples to read out of the FIFO.
        let samples: Int
        /// Silence appended to reach `frameSize`; only ever non-zero on the
        /// final chunk of a flush.
        let silencePadding: Int
    }

    mutating func appended(_ samples: Int) {
        pending += max(0, samples)
    }

    /// Forget the samples believed buffered — paired with a FIFO reset.
    mutating func reset() { pending = 0 }

    /// One full frame, or nil while the FIFO is short. Mid-stream this is the
    /// only accessor used — a partial frame stays buffered for the next packet.
    mutating func nextFullChunk() -> Chunk? {
        guard pending >= frameSize else { return nil }
        pending -= frameSize
        return Chunk(samples: frameSize, silencePadding: 0)
    }

    /// Full frames first, then the tail. At EOF nothing may stay behind, so the
    /// remainder is emitted either short (capable encoder) or padded.
    mutating func nextChunkForFlush() -> Chunk? {
        if let full = nextFullChunk() { return full }
        guard pending > 0 else { return nil }
        let tail = pending
        pending = 0
        return Chunk(samples: tail, silencePadding: padsFinalFrame ? frameSize - tail : 0)
    }
}

/// PTS bookkeeping for the encoder side, in encoder ticks (1 tick = 1 sample).
///
/// Two jobs, both about staying glued to the source timeline:
///
/// 1. **Anchor, don't count from zero.** The first frame's own timestamp sets
///    the counter, so bridged audio shares the video's timeline — including a
///    producer that starts mid-file, where a zero-based audio track would sit a
///    whole start-offset away from the video inside the same fragments and
///    AVPlayer would just play nothing.
/// 2. **Re-anchor across gaps.** When input timestamps jump further than
///    tolerance, the counter jumps with them instead of fabricating PCM to
///    bridge the hole: silence inserted to "fill" a gap makes every later frame
///    late by the gap's length, which is drift you can hear.
///
/// Pure and independently testable — it never touches libav* state.
struct BridgeClock {
    let sampleRate: Int32
    let gapTolerance: Int64

    /// PTS to stamp the next encoder frame with.
    private(set) var nextPTS: Int64 = 0
    private var anchored = false
    var isAnchored: Bool { anchored }
    /// Where the next input frame is expected to start, if the stream is
    /// continuous.
    private var expectedInputPTS: Int64?

    /// Spelled out rather than left to the memberwise initializer.
    ///
    /// A struct with `private` stored properties gets a `private` memberwise
    /// init, and `private` means *this declaration's scope* — not the file. So
    /// `AudioBridge`, a different type a few hundred lines up in this same file,
    /// could not call it. Xcode 26.6 rejects that outright; a newer Swift lets it
    /// through, which is how it reached a release: every local build here runs on
    /// the beta toolchain, and Xcode Cloud — on the stable one — failed the
    /// archive (Aether build 358).
    init(sampleRate: Int32, gapTolerance: Int64) {
        self.sampleRate = sampleRate
        self.gapTolerance = gapTolerance
    }

    /// Record a decoded frame *before* its samples enter the FIFO.
    ///
    /// - Parameters:
    ///   - framePTS: the frame's timestamp in encoder ticks, or nil when the
    ///     source has none (then the counter simply keeps running).
    ///   - frameSamples: the frame's length in encoder ticks.
    ///   - fifoDepth: samples already buffered. Those belong *before* this
    ///     frame, so an anchor has to reach back past them or their packets
    ///     would be stamped with this frame's time.
    mutating func observe(framePTS: Int64?, frameSamples: Int, fifoDepth: Int) {
        guard let framePTS else {
            // Unknown timestamp: a re-anchor here would be a guess. Keep
            // counting, and don't let the next frame look like a gap.
            expectedInputPTS = nil
            return
        }
        let previousExpectation = expectedInputPTS
        expectedInputPTS = framePTS + Int64(frameSamples)

        let isDiscontinuous = previousExpectation.map { abs(framePTS - $0) > gapTolerance } ?? true
        if !anchored || isDiscontinuous {
            nextPTS = framePTS - Int64(fifoDepth)
            anchored = true
        }
    }

    /// Input was lost: the next frame's own timestamp re-anchors the counter,
    /// however short the hole. The position stays known meanwhile, unlike
    /// after `reset()` — silence may still have to continue from it.
    mutating func expectGap() { expectedInputPTS = nil }

    /// Forget the anchor: the next frame's own timestamp re-anchors the
    /// counter, exactly as the first frame did — what a re-anchored producer
    /// needs, since the next frame comes from wherever the seek landed.
    mutating func reset() {
        anchored = false
        expectedInputPTS = nil
    }

    /// Take the PTS for a frame carrying `samples` of real audio.
    mutating func stamp(_ samples: Int) -> Int64 {
        defer { nextPTS += Int64(samples) }
        return nextPTS
    }
}

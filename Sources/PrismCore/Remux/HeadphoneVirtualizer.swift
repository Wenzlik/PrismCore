import AudioToolbox
// `UnsafeMutableAudioBufferListPointer` lives in the CoreAudio overlay, which
// AudioToolbox does not re-export on every platform.
import CoreAudio
import Foundation
import Libavutil

/// One produced headphone (binaural virtual surround) rendition, as the
/// session reports it to the host: the exact `NAME` the master declares —
/// the `displayName` of the matching `AVMediaSelectionOption` — and the
/// source stream it is rendered from (the DEFAULT track's).
///
/// The rendition is `AUTOSELECT=NO` and carries no characteristic, so
/// AVFoundation never picks it by itself: binaural stereo is wrong on
/// speakers, and on AirPods with Spatial Audio it would be spatialized a
/// second time. The host selects it for a plain headphone route and keeps
/// `AVPlayerItem.allowedAudioSpatializationFormats` at `.multichannel`
/// (no stereo) while it plays.
public struct HeadphoneRendition: Sendable, Equatable {
    /// `AudioTrackInfo.streamIndex` of the track the rendition renders.
    public let streamIndex: Int
    public let name: String

    /// What the rendition's `NAME` appends to the base track's name, as the
    /// dialogue-boost levels do. User-facing in AVKit's own picker; a host
    /// building its own UI should match `name` from
    /// `PrismCoreSession.headphoneRenditions` instead of parsing it.
    public static let nameSuffix = "Headphones / Virtual Surround"
}

/// Renders a 5.1 or 7.1 bed binaurally — every channel a virtual speaker
/// around the listener, heard through headphones — with Apple's
/// `AUSpatialMixer`, driven offline from the producer thread.
///
/// Why the mixer directly and not `AVAudioEngine`: in `AmbienceBed` mode the
/// mixer takes the whole bed on ONE input bus and places each channel by its
/// Core Audio label, so there is no player node per channel to schedule and
/// position by hand, and a render callback pulled synchronously by
/// `AudioUnitRender` is deterministic — no realtime thread, no engine graph,
/// no manual-rendering mode with its own threading rules. The output has
/// exactly as many frames as the input, which is what lets `AudioBridge`'s
/// clock keep counting samples as if nothing were in the path.
///
/// The LFE does not go through the mixer: it is silenced on the mixer's bus
/// and added to both ears here, low-passed (`LowPass`). An omnidirectional
/// channel has no position for an HRTF to apply, and whether `AmbienceBed`
/// keeps, drops or places it is not documented — doing it ourselves gives the
/// same bass whatever the OS does, and both ears get the same signal, so it
/// cannot pull the image sideways.
final class HeadphoneVirtualizer {

    enum Failure: Error, CustomStringConvertible {
        case unavailable
        case coreAudio(String, OSStatus)

        var description: String {
            switch self {
            case .unavailable: return "AUSpatialMixer is not available on this system"
            case .coreAudio(let call, let status): return "\(call) failed (OSStatus \(status))"
            }
        }
    }

    /// How a source's channels feed the mixer's one input bus.
    struct Bed: Equatable {
        /// The bus's layout: `AudioUnit_5_1` (L R C LFE Ls Rs) or
        /// `AudioUnit_7_1` (L R C LFE Ls Rs Rls Rrs) — the mixer's own
        /// canonical orders, rather than a tag that happens to match FFmpeg's
        /// order and that the mixer may not list.
        let layoutTag: AudioChannelLayoutTag
        /// The Core Audio label of each bus channel, in the tag's order.
        let labels: [AudioChannelLabel]
        /// The source (FFmpeg-order) plane each bus channel reads. Planar
        /// buffers make the reorder free: it is a pointer choice, not a copy.
        let busChannelSources: [Int]
        /// The source plane carrying the LFE.
        let lfeSource: Int

        var channelCount: Int { labels.count }
    }

    /// The bed for a source's channels, or `nil` when it is not one this
    /// renderer places: exactly 5.1 (side or back surrounds) or 7.1, in any
    /// order. Everything else is left alone for now — a 6.1, a 4.0 or a
    /// 7.1.4 would need channels folded or invented before the mixer, and a
    /// guessed fold in a rendition named "virtual surround" is worse than no
    /// rendition (the base track still plays).
    ///
    /// FFmpeg's "5.1" is the BACK pair (BL/BR) and "5.1(side)" the side pair;
    /// both are the same five-speaker bed, whose surrounds sit beside and
    /// slightly behind the listener. Labelling a lone back pair as rear
    /// surrounds (Rls/Rrs) would put a 5.1 mix's surrounds directly behind
    /// the head — so in a six-channel bed whichever pair is present is Ls/Rs.
    /// Only 7.1, which has both, keeps BL/BR as the rear pair.
    static func bed(for channels: [AVChannel]) -> Bed? {
        let front = [AV_CHAN_FRONT_LEFT, AV_CHAN_FRONT_RIGHT, AV_CHAN_FRONT_CENTER, AV_CHAN_LOW_FREQUENCY]
        let frontLabels = [kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center,
                           kAudioChannelLabel_LFEScreen]
        let surroundLabels = [kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround]
        let wanted: [AVChannel]
        let tag: AudioChannelLayoutTag
        let labels: [AudioChannelLabel]
        switch channels.count {
        case 6:
            let pair = channels.contains(AV_CHAN_SIDE_LEFT)
                ? [AV_CHAN_SIDE_LEFT, AV_CHAN_SIDE_RIGHT] : [AV_CHAN_BACK_LEFT, AV_CHAN_BACK_RIGHT]
            wanted = front + pair
            tag = kAudioChannelLayoutTag_AudioUnit_5_1
            labels = frontLabels + surroundLabels
        case 8:
            wanted = front + [AV_CHAN_SIDE_LEFT, AV_CHAN_SIDE_RIGHT, AV_CHAN_BACK_LEFT, AV_CHAN_BACK_RIGHT]
            tag = kAudioChannelLayoutTag_AudioUnit_7_1
            labels = frontLabels + surroundLabels
                + [kAudioChannelLabel_RearSurroundLeft, kAudioChannelLabel_RearSurroundRight]
        default:
            return nil
        }
        // Every wanted channel present, and as many channels as wanted ones:
        // the mapping is then a bijection (a duplicated channel in a custom
        // order leaves some wanted one missing and lands here as nil).
        let sources = wanted.compactMap { channels.firstIndex(of: $0) }
        guard sources.count == wanted.count else { return nil }
        return Bed(layoutTag: tag, labels: labels, busChannelSources: sources, lfeSource: sources[3])
    }

    /// The bed for an FFmpeg layout (see `bed(for:)` on channels). An
    /// unspecified-order layout names no channels and yields `nil`; the
    /// caller reads it as FFmpeg's default for its count first, as
    /// swresample would.
    static func bed(for layout: AVChannelLayout) -> Bed? {
        var layout = layout
        let channels = (0..<max(0, Int(layout.nb_channels))).map {
            av_channel_layout_channel_from_index(&layout, UInt32($0))
        }
        return bed(for: channels)
    }

    /// Whether this system can build the renderer at all: the component
    /// exists and initializes with a 5.1 bed at 48 kHz. Read once — the
    /// answer cannot change while the process runs. Where it is `false` no
    /// headphone rendition is declared.
    static let isAvailable: Bool = {
        guard let bed = HeadphoneVirtualizer.bed(for: [AV_CHAN_FRONT_LEFT, AV_CHAN_FRONT_RIGHT, AV_CHAN_FRONT_CENTER,
                                  AV_CHAN_LOW_FREQUENCY, AV_CHAN_SIDE_LEFT, AV_CHAN_SIDE_RIGHT])
        else { return false }
        return (try? HeadphoneVirtualizer(bed: bed, sampleRate: 48_000)) != nil
    }()

    /// −3 dB on the whole output. Folding a bed into two ears sums channels
    /// that each could already sit near full scale; this is the headroom
    /// that keeps the AAC encoder from clipping a loud film.
    static let trim: Float = 0.707_946
    /// The LFE goes into each ear at the channel's own level (before the
    /// trim). Not the +10 dB its speaker would play it at: on headphones that
    /// buries dialogue under every explosion. The level is a judgement, kept
    /// in one place so a later option can expose it.
    static let lfeGain: Float = 1
    /// Above anything an LFE channel should carry, below where it would
    /// start to colour the voices it is mixed in with.
    static let lfeCutoffHz = 120.0
    /// The most frames one `AudioUnitRender` asks for; longer buffers are
    /// rendered in slices. Larger than any decoded frame FFmpeg hands out
    /// (EAC3 1536, DTS 512–4096), so slicing is rare.
    static let maxFramesPerSlice = 4096

    let bed: Bed
    private let unit: AudioUnit
    private let feed: Feed
    private let output: UnsafeMutableAudioBufferListPointer
    private var lowPass: LowPass
    /// Advanced by every render: the mixer is told a continuous timeline.
    private var sampleTime: Float64 = 0

    /// The input side of a render: where the callback copies the bed from.
    /// A class so the C callback can reach it through its refCon.
    private final class Feed {
        let busChannelSources: [Int]
        let lfeSource: Int
        var planes: UnsafePointer<UnsafeMutablePointer<UInt8>?>?
        var offset = 0

        init(busChannelSources: [Int], lfeSource: Int) {
            self.busChannelSources = busChannelSources
            self.lfeSource = lfeSource
        }
    }

    /// - Parameter sampleRate: of both the bed and the stereo output — the
    ///   renderer does not resample (the caller's resampler already did).
    init(bed: Bed, sampleRate: Double) throws {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Mixer,
            componentSubType: kAudioUnitSubType_SpatialMixer,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &description) else { throw Failure.unavailable }
        var instance: AudioUnit?
        let created = AudioComponentInstanceNew(component, &instance)
        guard created == noErr, let instance else {
            throw Failure.coreAudio("AudioComponentInstanceNew", created)
        }
        self.bed = bed
        self.unit = instance
        self.feed = Feed(busChannelSources: bed.busChannelSources, lfeSource: bed.lfeSource)
        self.output = AudioBufferList.allocate(maximumBuffers: 2)
        self.lowPass = LowPass(cutoff: Self.lfeCutoffHz, sampleRate: sampleRate)
        // Fully initialized from here: a throw below runs `deinit`, which
        // disposes the unit and frees the buffer list.
        try configure(sampleRate: sampleRate)
    }

    deinit {
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        free(output.unsafeMutablePointer)
    }

    private func configure(sampleRate: Double) throws {
        // Raw values, named after the header's constants: their Swift import
        // (enum cases or globals) differs between SDKs, the numbers do not.
        let outputTypeHeadphones: UInt32 = 1       // kSpatialMixerOutputType_Headphones
        let algorithmUseOutputType: UInt32 = 7     // kSpatializationAlgorithm_UseOutputType
        let sourceModeAmbienceBed: UInt32 = 3      // kSpatialMixerSourceMode_AmbienceBed
        let personalizedHRTFAuto: UInt32 = 2       // kSpatialMixerPersonalizedHRTFMode_Auto

        try set(kAudioUnitProperty_ElementCount, kAudioUnitScope_Input, UInt32(1), "input bus count")
        try set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input,
                Self.planarFloat(channels: bed.channelCount, sampleRate: sampleRate), "input format")
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = bed.layoutTag
        try set(kAudioUnitProperty_AudioChannelLayout, kAudioUnitScope_Input, layout, "input layout")
        try set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output,
                Self.planarFloat(channels: 2, sampleRate: sampleRate), "output format")
        try set(kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global,
                UInt32(Self.maxFramesPerSlice), "maximum frames per slice")
        // UseOutputType + Headphones rather than HRTFHQ by name: Apple's
        // docs give HRTFHQ no tvOS availability, and this pair is what picks
        // the best headphone renderer each OS has.
        try set(kAudioUnitProperty_SpatialMixerOutputType, kAudioUnitScope_Global, outputTypeHeadphones,
                "output type")
        try set(kAudioUnitProperty_SpatializationAlgorithm, kAudioUnitScope_Input, algorithmUseOutputType,
                "spatialization algorithm")
        try set(kAudioUnitProperty_SpatialMixerSourceMode, kAudioUnitScope_Input, sourceModeAmbienceBed,
                "source mode")
        // A film mix carries its own room; the mixer's reverb would smear
        // dialogue and add a tail the source never had. Best effort: a unit
        // that refuses the property renders the bed either way.
        try? set(kAudioUnitProperty_UsesInternalReverb, kAudioUnitScope_Global, UInt32(0), "reverb")
        #if !os(visionOS)
        // The rendition is a file: a listener's head movement at render time
        // (on a producer thread, possibly minutes ahead of playback) has no
        // meaning for it. Off by default as far as the docs say; set anyway.
        if #available(iOS 18.0, tvOS 18.0, *) {
            try? set(kAudioUnitProperty_SpatialMixerEnableHeadTracking, kAudioUnitScope_Global, UInt32(0),
                     "head tracking")
        }
        #endif
        // The listener's own ear scan when the system has one, the generic
        // HRTF otherwise — `Auto` is exactly that choice. Best effort: older
        // systems have only the generic one.
        if #available(iOS 18.0, tvOS 18.0, visionOS 2.0, *) {
            try? set(kAudioUnitProperty_SpatialMixerPersonalizedHRTFMode, kAudioUnitScope_Global,
                     personalizedHRTFAuto, "personalized HRTF")
        }
        var callback = AURenderCallbackStruct(
            inputProc: { refCon, _, _, _, frameCount, ioData in
                let feed = Unmanaged<Feed>.fromOpaque(refCon).takeUnretainedValue()
                guard let ioData else { return kAudio_ParamError }
                let bytes = Int(frameCount) * MemoryLayout<Float>.size
                for (bus, buffer) in UnsafeMutableAudioBufferListPointer(ioData).enumerated() {
                    guard let destination = buffer.mData else { continue }
                    let source = bus < feed.busChannelSources.count ? feed.busChannelSources[bus] : -1
                    // The LFE is mixed in after the render (see the type's
                    // docs); a bus channel without a source is silence too.
                    guard source >= 0, source != feed.lfeSource, let plane = feed.planes?[source] else {
                        memset(destination, 0, bytes)
                        continue
                    }
                    memcpy(destination, plane + feed.offset * MemoryLayout<Float>.size, bytes)
                }
                return noErr
            },
            inputProcRefCon: Unmanaged.passUnretained(feed).toOpaque()
        )
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                       &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)),
                  "render callback")
        try check(AudioUnitInitialize(unit), "AudioUnitInitialize")
    }

    /// Renders `frames` samples of the bed in `input` (one Float32 plane per
    /// source channel, FFmpeg order) into the two Float32 planes of `output`
    /// (left, right). Exactly `frames` out for `frames` in.
    func render(
        _ input: UnsafePointer<UnsafeMutablePointer<UInt8>?>,
        into outputPlanes: UnsafePointer<UnsafeMutablePointer<UInt8>?>,
        frames: Int
    ) throws {
        guard frames > 0, let leftPlane = outputPlanes[0], let rightPlane = outputPlanes[1],
              let lfePlane = input[bed.lfeSource] else { return }
        feed.planes = input
        defer { feed.planes = nil }
        var done = 0
        while done < frames {
            let slice = min(frames - done, Self.maxFramesPerSlice)
            let bytes = slice * MemoryLayout<Float>.size
            let targets = [leftPlane, rightPlane].map {
                UnsafeMutableRawPointer($0 + done * MemoryLayout<Float>.size)
            }
            for (ear, target) in targets.enumerated() {
                output[ear] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(bytes), mData: target)
            }
            feed.offset = done
            var flags = AudioUnitRenderActionFlags()
            var stamp = AudioTimeStamp()
            stamp.mSampleTime = sampleTime
            stamp.mFlags = .sampleTimeValid
            try check(AudioUnitRender(unit, &flags, &stamp, 0, UInt32(slice), output.unsafeMutablePointer),
                      "AudioUnitRender")
            // A unit may answer with its own buffer instead of filling ours.
            for (ear, target) in targets.enumerated() {
                if let rendered = output[ear].mData, rendered != target { memcpy(target, rendered, bytes) }
            }
            sampleTime += Float64(slice)
            done += slice
        }
        let left = UnsafeMutableRawPointer(leftPlane).assumingMemoryBound(to: Float.self)
        let right = UnsafeMutableRawPointer(rightPlane).assumingMemoryBound(to: Float.self)
        let lfe = UnsafeRawPointer(lfePlane).assumingMemoryBound(to: Float.self)
        for index in 0..<frames {
            let bass = Self.lfeGain * lowPass.process(lfe[index])
            left[index] = Self.trim * (left[index] + bass)
            right[index] = Self.trim * (right[index] + bass)
        }
    }

    /// Forget the old position: the mixer's HRTF convolution tails and the
    /// LFE filter's state belong to audio before a seek, and would otherwise
    /// ring into the first milliseconds after it.
    func reset() {
        AudioUnitReset(unit, kAudioUnitScope_Global, 0)
        lowPass.reset()
    }

    private func set<Value: BitwiseCopyable>(
        _ property: AudioUnitPropertyID, _ scope: AudioUnitScope, _ value: Value, _ what: String
    ) throws {
        var value = value
        try check(AudioUnitSetProperty(unit, property, scope, 0, &value, UInt32(MemoryLayout<Value>.size)), what)
    }

    private func check(_ status: OSStatus, _ what: String) throws {
        guard status == noErr else { throw Failure.coreAudio(what, status) }
    }

    private static func planarFloat(channels: Int, sampleRate: Double) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32,
            mReserved: 0
        )
    }

    /// Second-order Butterworth low-pass (RBJ biquad), for the LFE.
    struct LowPass {
        private let b0, b1, b2, a1, a2: Double
        private var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0

        init(cutoff: Double, sampleRate: Double) {
            let w0 = 2 * Double.pi * cutoff / sampleRate
            let q = 1 / 2.0.squareRoot()
            let alpha = sin(w0) / (2 * q)
            let a0 = 1 + alpha
            b0 = (1 - cos(w0)) / 2 / a0
            b1 = (1 - cos(w0)) / a0
            b2 = b0
            a1 = -2 * cos(w0) / a0
            a2 = (1 - alpha) / a0
        }

        mutating func process(_ sample: Float) -> Float {
            let x = Double(sample)
            let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = x
            y2 = y1; y1 = y
            return Float(y)
        }

        mutating func reset() {
            x1 = 0; x2 = 0; y1 = 0; y2 = 0
        }
    }
}

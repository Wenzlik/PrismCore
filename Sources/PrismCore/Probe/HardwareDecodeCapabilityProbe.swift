import Foundation
#if canImport(VideoToolbox)
import CoreMedia
import VideoToolbox
#endif

/// Whether *this* device decodes a video stream's exact format in hardware — the
/// question that decides whether the remux path can show a picture at all.
///
/// The codec alone does not answer it. `AVPlayer` opens an H.264 High 10 (the
/// usual anime encode), an H.264 4:2:2/4:4:4, an HEVC Rext or a non-Main AV1
/// stream without complaint, reaches `readyToPlay`, and then plays the sound
/// over a black picture, because the hardware decoder behind it never accepted
/// the format. The software path decodes every one of them.
public enum HardwareDecodeVerdict: Sendable, Equatable {
    /// The remux path's hardware decode takes it — or the format is one every
    /// device PrismCore runs on decodes, so nothing needed asking.
    case native
    /// The device refused the format; the software path plays it instead.
    case software(reason: String)
    /// Nothing reliable to decide on (no configuration record, a temporary
    /// VideoToolbox refusal, no VideoToolbox). Routed as before — natively —
    /// because evicting on a guess would move ordinary content off hardware.
    case unclassified(reason: String)

    public var routesToSoftware: Bool {
        if case .software = self { return true }
        return false
    }
}

/// Classifies a stream's format against the device's decoder, asking the device
/// rather than a table of chips: the same binary runs on an A12 and an M4, and a
/// table goes stale the day a chip ships.
enum HardwareDecodeCapabilityProbe {

    enum Codec: String, Sendable {
        case h264, hevc, av1
    }

    /// What VideoToolbox said about one format.
    enum DeviceAnswer: Sendable, Equatable {
        case accepted
        /// A refusal that is about the format, not the moment.
        case rejected(status: Int32)
        /// Anything else, including a refusal that may be temporary.
        case undetermined(String)
    }

    /// The device query, injectable so the routing rules run on any host.
    typealias DeviceQuery = @Sendable (
        _ codec: Codec, _ configuration: Data, _ width: Int, _ height: Int
    ) -> DeviceAnswer

    /// The fields of a configuration record that decide hardware decodability.
    /// `nil` means the record does not say.
    struct FormatSummary: Sendable, Hashable {
        let profile: UInt8
        let chromaFormat: UInt8?
        let lumaBitDepth: UInt8?
        let chromaBitDepth: UInt8?
    }

    /// Process-wide memo of definite device answers, keyed by the format's
    /// deciding fields rather than the record bytes: two encodes of the same
    /// profile/chroma/depth/size class get the same answer, and a library of
    /// Hi10P episodes asks the device once.
    // Safety: `answers` is read and written only under `lock`. NSLock rather
    // than `OSAllocatedUnfairLock`: the `os` module does not exist on Linux,
    // and this cache is part of the logic the pure tests run there.
    final class Cache: @unchecked Sendable {
        struct Key: Hashable, Sendable {
            let codec: Codec
            let format: FormatSummary
            /// Coarse size bucket: a decoder may take 1080p and refuse 8K of the
            /// same profile.
            let sizeClass: Int
        }

        static let shared = Cache()

        private let lock = NSLock()
        private var answers: [Key: DeviceAnswer] = [:]

        func answer(for key: Key) -> DeviceAnswer? { lock.withLock { answers[key] } }

        // Two first probes of the same format may both ask the device; that is
        // two short sessions, cheaper than holding a lock across VideoToolbox.
        func store(_ answer: DeviceAnswer, for key: Key) {
            lock.withLock { answers[key] = answer }
        }
    }

    static func verdict(
        codec: Codec,
        configuration: Data?,
        width: Int,
        height: Int,
        isAV1HardwareSupported: Bool = HardwareDecodeSupport.isAV1Supported,
        deviceQuery: DeviceQuery = Self.videoToolboxQuery,
        cache: Cache = .shared
    ) -> HardwareDecodeVerdict {
        if codec == .av1 {
            return av1Verdict(configuration: configuration, isSupported: isAV1HardwareSupported)
        }
        guard let configuration, !configuration.isEmpty else {
            return .unclassified(reason: "no configuration record")
        }
        let bytes = [UInt8](configuration)
        let parsed = codec == .h264 ? avcSummary(bytes) : hevcSummary(bytes)
        guard let format = parsed else {
            // Annex-B extradata (MPEG-TS) or a garbled record: the parameter
            // sets are in band, and parsing them is not worth a guess here.
            return .unclassified(reason: "no parseable \(codec == .h264 ? "avcC" : "hvcC") record")
        }
        // The common formats never reach the device: every Apple decoder
        // PrismCore runs on takes them, and a query can only add a false
        // negative there.
        guard isSuspicious(codec: codec, format) else { return .native }

        let key = Cache.Key(codec: codec, format: format, sizeClass: sizeClass(width: width, height: height))
        let answer: DeviceAnswer
        if let cached = cache.answer(for: key) {
            answer = cached
        } else {
            answer = deviceQuery(codec, configuration, width, height)
            switch answer {
            case .accepted, .rejected: cache.store(answer, for: key)
            // A temporary refusal must be asked again next time, not remembered.
            case .undetermined: break
            }
        }
        switch answer {
        case .accepted:
            return .native
        case .rejected(let status):
            return .software(reason: "\(describe(codec: codec, format)) has no hardware decoder on this device (VideoToolbox \(status))")
        case .undetermined(let why):
            return .unclassified(reason: "\(describe(codec: codec, format)): \(why)")
        }
    }

    // MARK: - AV1

    /// AV1 needs no device session: the hardware decoders Apple ships take Main
    /// profile only (8/10-bit 4:2:0 and monochrome), and High (4:4:4) and
    /// Professional (4:2:2, 12-bit) have none. 12-bit needs no check of its own —
    /// it exists only in Professional.
    private static func av1Verdict(configuration: Data?, isSupported: Bool) -> HardwareDecodeVerdict {
        guard isSupported else {
            return .software(reason: "no AV1 hardware decoder on this device")
        }
        guard let configuration, let record = AV1ConfigurationRecord.parse(av1C: configuration) else {
            // Without av1C only the codec gate applies, as before this check.
            return .unclassified(reason: "no av1C record")
        }
        // seq_profile 3–7 are reserved: that is a garbled record, not a format
        // known to lack hardware, so it keeps the codec-only gate.
        guard record.profile <= 2 else {
            return .unclassified(reason: "reserved AV1 profile \(record.profile)")
        }
        guard record.profile == 0 else {
            let name = record.profile == 1 ? "High" : "Professional"
            return .software(reason: "AV1 \(name) profile has no hardware decoder")
        }
        return .native
    }

    // MARK: - Configuration records

    /// `AVCDecoderConfigurationRecord`. The chroma/bit-depth extension trails
    /// the parameter-set arrays and exists only for profiles above Main/Extended
    /// — and plenty of muxers leave it out even there, so the profile has to
    /// carry the decision when it is missing.
    static func avcSummary(_ bytes: [UInt8]) -> FormatSummary? {
        guard bytes.count >= 7, bytes[0] == 1 else { return nil }
        let profile = bytes[1]
        var offset = 6
        func skipParameterSets(count: Int, nalType: UInt8) -> Bool {
            for _ in 0..<count {
                guard offset + 2 <= bytes.count else { return false }
                let length = Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
                // An empty entry is no parameter set at all; counting it would
                // let a record with no SPS bytes pass as one that has an SPS.
                guard length > 0, offset + 2 + length <= bytes.count else { return false }
                // Nor is an entry whose NAL header names another unit: a "SPS"
                // that is really a PPS leaves nothing for VideoToolbox to judge
                // and would still share the intact record's cache key.
                guard bytes[offset + 2] & 0x1F == nalType else { return false }
                offset += 2 + length
            }
            return offset <= bytes.count
        }
        // No SPS (or only empty ones): nothing for VideoToolbox to judge, and
        // its refusal would be cached for every real record of the same
        // profile (see hevcSummary).
        let spsCount = Int(bytes[5] & 0x1F)
        guard spsCount > 0, skipParameterSets(count: spsCount, nalType: 7), offset < bytes.count else { return nil }
        // The record must carry at least one PPS too: without it the summary is
        // the same as the whole record's (PPS are not in the cache key), so a
        // damaged record would take — or plant — the real format's refusal.
        let ppsCount = Int(bytes[offset])
        offset += 1
        guard ppsCount > 0, skipParameterSets(count: ppsCount, nalType: 8) else { return nil }

        guard ![66, 77, 88].contains(profile), offset < bytes.count else {
            return FormatSummary(profile: profile, chromaFormat: nil, lumaBitDepth: nil, chromaBitDepth: nil)
        }
        // An extension that is there must be whole: the three format bytes,
        // numOfSequenceParameterSetExt and every entry it declares. A cut-off
        // one would otherwise summarise to the same cache key as the intact
        // record and take over its cached refusal.
        let extensionStart = offset
        guard offset + 4 <= bytes.count else { return nil }
        let spsExtCount = Int(bytes[offset + 3])
        offset += 4
        guard skipParameterSets(count: spsExtCount, nalType: 13) else { return nil }
        return FormatSummary(
            profile: profile,
            chromaFormat: bytes[extensionStart] & 0x03,
            lumaBitDepth: (bytes[extensionStart + 1] & 0x07) + 8,
            chromaBitDepth: (bytes[extensionStart + 2] & 0x07) + 8
        )
    }

    /// `HEVCDecoderConfigurationRecord`: chroma format and bit depths sit at
    /// fixed offsets 16–18 of the 23-byte header.
    ///
    /// The parameter-set arrays after the header must be all there, with no
    /// empty entries and a non-empty VPS, SPS and PPS among them. The cache is
    /// keyed by the header fields, so a record cut short (or missing a
    /// parameter set VideoToolbox needs to judge it) that still parsed would
    /// inherit the real format's cached refusal — or plant its own refusal for
    /// the real format — and corrupt extradata would force software where the
    /// rule is to keep the native path when unsure. Sets that arrive only in
    /// band leave the record unclassified for the same reason.
    static func hevcSummary(_ bytes: [UInt8]) -> FormatSummary? {
        guard bytes.count >= 23, bytes[0] == 1 else { return nil }
        var offset = 23
        // VPS (32), SPS (33) and PPS (34) seen with at least one entry.
        var parameterSets: Set<UInt8> = []
        for _ in 0..<Int(bytes[22]) {
            guard offset + 3 <= bytes.count else { return nil }
            let nalCount = Int(bytes[offset + 1]) << 8 | Int(bytes[offset + 2])
            let arrayType = bytes[offset] & 0x3F
            if nalCount > 0 { parameterSets.insert(arrayType) }
            offset += 3
            for _ in 0..<nalCount {
                guard offset + 2 <= bytes.count else { return nil }
                let length = Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
                // A zero-length entry carries no NAL, so an SPS array made of
                // one would otherwise count as an SPS VideoToolbox never sees.
                guard length > 0 else { return nil }
                // A VPS/SPS/PPS array entry must be that unit (two-byte NAL
                // header, type in bits 1–6 of the first byte); an SPS array
                // holding a PPS would count as an SPS VideoToolbox never sees.
                if (32...34).contains(arrayType) {
                    guard length >= 2, offset + 2 + length <= bytes.count,
                          (bytes[offset + 2] >> 1) & 0x3F == arrayType else { return nil }
                }
                offset += 2 + length
            }
        }
        guard parameterSets.isSuperset(of: [32, 33, 34]), offset <= bytes.count else { return nil }
        let compatibility = (UInt32(bytes[2]) << 24) | (UInt32(bytes[3]) << 16)
            | (UInt32(bytes[4]) << 8) | UInt32(bytes[5])
        var profile = bytes[1] & 0x1F
        // A record with profile_idc 0 still names its profile through the
        // compatibility flags (stored order: profile j is bit 31 - j).
        if profile == 0 {
            profile = (1...3).first { compatibility & (1 << (31 - $0)) != 0 }.map { UInt8($0) } ?? 0
        }
        return FormatSummary(
            profile: profile,
            chromaFormat: bytes[16] & 0x03,
            lumaBitDepth: (bytes[17] & 0x07) + 8,
            chromaBitDepth: (bytes[18] & 0x07) + 8
        )
    }

    /// Formats worth asking the device about. Everything else is the 8-bit
    /// 4:2:0 H.264 and Main/Main10 4:2:0 HEVC that every supported device
    /// decodes in hardware.
    static func isSuspicious(codec: Codec, _ format: FormatSummary) -> Bool {
        switch codec {
        case .h264:
            // High 10, High 4:2:2, High 4:4:4 Predictive, CAVLC 4:4:4 Intra.
            if [110, 122, 244, 44].contains(format.profile) { return true }
            if let chroma = format.chromaFormat, chroma != 1 { return true }
            return (format.lumaBitDepth ?? 8) > 8 || (format.chromaBitDepth ?? 8) > 8
        case .hevc:
            // Main, Main 10, Main Still Picture. Rext (4) and everything past it
            // is what some chips decode and others do not.
            guard (1...3).contains(format.profile) else { return true }
            return format.chromaFormat != 1
                || (format.lumaBitDepth ?? 8) > 10 || (format.chromaBitDepth ?? 8) > 10
        case .av1:
            return false
        }
    }

    private static func sizeClass(width: Int, height: Int) -> Int {
        let pixels = width * height
        if pixels <= 1920 * 1088 { return 0 }
        if pixels <= 4096 * 2304 { return 1 }
        return 2
    }

    private static func describe(codec: Codec, _ format: FormatSummary) -> String {
        let chroma = format.chromaFormat.map { ["4:0:0", "4:2:0", "4:2:2", "4:4:4"][Int($0)] } ?? "chroma ?"
        let depth = format.lumaBitDepth.map { "\($0)-bit" } ?? "depth ?"
        let name = codec == .h264 ? "H.264" : "HEVC"
        return "\(name) profile \(format.profile) \(chroma) \(depth)"
    }

    // MARK: - VideoToolbox

    #if canImport(VideoToolbox)
    /// A decompression session that must be hardware is created and torn down
    /// at once. The session is the cheapest thing that makes VideoToolbox read
    /// the actual parameter sets; `VTIsHardwareDecodeSupported` answers per
    /// codec only, which is exactly the question that was too coarse.
    static let videoToolboxQuery: DeviceQuery = { codec, configuration, width, height in
        // The require-hardware key arrived in iOS 17; on iOS 16 there is no way
        // to ask, so the format stays where it was.
        guard #available(iOS 17, *) else { return .undetermined("iOS 16 cannot require hardware") }
        let (codecType, atom): (CMVideoCodecType, String) = codec == .h264
            ? (kCMVideoCodecType_H264, "avcC") : (kCMVideoCodecType_HEVC, "hvcC")
        let extensions: [CFString: Any] = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: [atom: configuration as CFData],
        ]
        var format: CMVideoFormatDescription?
        let formatStatus = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: codecType,
            width: Int32(clamping: width),
            height: Int32(clamping: height),
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &format
        )
        guard formatStatus == noErr, let format else {
            PrismCoreLog.notice("hardware decode of \(codec.rawValue) not checked: format description \(formatStatus); keeping the native path")
            return .undetermined("format description failed (\(formatStatus))")
        }
        let specification: [CFString: Any] = [
            kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true,
        ]
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: format,
            decoderSpecification: specification as CFDictionary,
            imageBufferAttributes: nil,
            outputCallback: nil,
            decompressionSessionOut: &session
        )
        if let session { VTDecompressionSessionInvalidate(session) }
        switch status {
        case noErr:
            return .accepted
        case kVTCouldNotFindVideoDecoderErr, kVTVideoDecoderUnsupportedDataFormatErr:
            return .rejected(status: status)
        default:
            // kVTVideoDecoderNotAvailableNowErr above all: a backgrounded app or
            // a session limit says nothing about the format. Nor does a
            // malfunction or a record VideoToolbox could not read.
            //
            // Logged here, at the real device, and not for a missing record:
            // every MPEG-TS source has none, and a notice per probe is noise.
            PrismCoreLog.notice("hardware decode of \(codec.rawValue) not checked: VideoToolbox \(status); keeping the native path")
            return .undetermined("VideoToolbox \(status)")
        }
    }
    #else
    // No VideoToolbox to ask (a Linux host running the pure-logic tests).
    static let videoToolboxQuery: DeviceQuery = { _, _, _, _ in .undetermined("no VideoToolbox") }
    #endif
}

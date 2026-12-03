import Testing
import Foundation
#if canImport(VideoToolbox)
import CoreMedia
import VideoToolbox
#endif
@testable import PrismCore

/// The per-format hardware gate. The device query is injected everywhere except
/// one gated test, so what is asserted is the routing rule — which formats are
/// asked about, and what each answer turns into — on any host.
@Suite("Hardware decode capability")
struct HardwareDecodeCapabilityProbeTests {

    typealias Probe = HardwareDecodeCapabilityProbe

    /// Counts device queries and gives one fixed answer.
    // Safety: `calls` is read and written only under `lock` (NSLock, not `os`,
    // so these tests build where `os` does not exist).
    private final class Device: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        let answer: Probe.DeviceAnswer
        init(_ answer: Probe.DeviceAnswer) { self.answer = answer }
        var queries: Int { lock.withLock { calls } }
        var query: Probe.DeviceQuery {
            { [self] _, _, _, _ in
                lock.withLock { calls += 1 }
                return answer
            }
        }
    }

    private func verdict(
        _ codec: Probe.Codec,
        _ bytes: [UInt8]?,
        device: Device = Device(.accepted),
        av1Supported: Bool = true,
        cache: Probe.Cache = .init()
    ) -> HardwareDecodeVerdict {
        Probe.verdict(
            codec: codec, configuration: bytes.map { Data($0) }, width: 1920, height: 1080,
            isAV1HardwareSupported: av1Supported, deviceQuery: device.query, cache: cache
        )
    }

    // MARK: - Records

    /// The `avcC` of the `h264_aac.mkv` fixture: x264 High, 8-bit 4:2:0, with
    /// the chroma/bit-depth extension (`FD F8 F8 00`).
    static let realHighAVCC: [UInt8] = [
        0x01, 0x64, 0x00, 0x0C, 0xFF, 0xE1, 0x00, 0x1A, 0x67, 0x64, 0x00, 0x0C, 0xAC, 0xD9,
        0x41, 0x41, 0x9F, 0x9F, 0x01, 0x10, 0x00, 0x00, 0x03, 0x00, 0x10, 0x00, 0x00, 0x03,
        0x03, 0x00, 0xF1, 0x42, 0x99, 0x60, 0x01, 0x00, 0x06, 0x68, 0xEB, 0xE3, 0xCB, 0x22,
        0xC0, 0xFD, 0xF8, 0xF8, 0x00,
    ]

    /// One SPS, one PPS, optionally the High-profile extension.
    private func avcC(profile: UInt8, chroma: UInt8 = 1, depth: UInt8 = 8, extended: Bool = true) -> [UInt8] {
        var bytes: [UInt8] = [
            0x01, profile, 0x00, 0x1F, 0xFF, 0xE1,
            0x00, 0x04, 0x67, profile, 0x00, 0x1F,
            0x01, 0x00, 0x02, 0x68, 0xEB,
        ]
        if extended {
            bytes += [0xFC | chroma, 0xF8 | (depth - 8), 0xF8 | (depth - 8), 0x00]
        }
        return bytes
    }

    /// Header plus VPS/SPS/PPS arrays of one stub NAL each — the arrays must
    /// be present and complete for the record to classify at all.
    private func hvcC(profile: UInt8, chroma: UInt8 = 1, depth: UInt8 = 10) -> [UInt8] {
        let compatibility = UInt32(1) << (31 - UInt32(profile))
        return [
            0x01, profile,
            UInt8(compatibility >> 24), UInt8((compatibility >> 16) & 0xFF),
            UInt8((compatibility >> 8) & 0xFF), UInt8(compatibility & 0xFF),
            0x90, 0x00, 0x00, 0x00, 0x00, 0x00,  // constraint flags
            120,                                 // level 4.0
            0xF0, 0x00, 0xFC,
            0xFC | chroma, 0xF8 | (depth - 8), 0xF8 | (depth - 8),
            0x00, 0x00, 0x0F, 0x03,              // 4-byte lengths, 3 arrays
            0xA0, 0x00, 0x01, 0x00, 0x02, 0x40, 0x01,  // VPS
            0xA1, 0x00, 0x01, 0x00, 0x02, 0x42, 0x01,  // SPS
            0xA2, 0x00, 0x01, 0x00, 0x02, 0x44, 0x01,  // PPS
        ]
    }

    private func av1C(profile: UInt8, highBitDepth: Bool = false) -> [UInt8] {
        [0x81, (profile << 5) | 8, highBitDepth ? 0x40 : 0x00, 0x00]
    }

    // MARK: - H.264

    @Test("H.264 High 8-bit 4:2:0 is native without asking the device")
    func h264HighSkipsTheDevice() {
        let device = Device(.rejected(status: -12906))
        #expect(verdict(.h264, Self.realHighAVCC, device: device) == .native)
        // Even a device that would refuse is never asked: a false negative on
        // ordinary content would move it off hardware.
        #expect(device.queries == 0)
        #expect(verdict(.h264, avcC(profile: 100, extended: false), device: device) == .native)
        #expect(verdict(.h264, avcC(profile: 77, extended: false), device: device) == .native)
        #expect(device.queries == 0)
    }

    @Test("H.264 High 10 is asked about; the device's answer decides")
    func h264High10AsksTheDevice() {
        let accepting = Device(.accepted)
        #expect(verdict(.h264, avcC(profile: 110, depth: 10), device: accepting) == .native)
        #expect(accepting.queries == 1)

        let refusing = Device(.rejected(status: -12906))
        let refused = verdict(.h264, avcC(profile: 110, depth: 10), device: refusing)
        #expect(refused.routesToSoftware)
        #expect(refusing.queries == 1)
    }

    @Test("High 4:2:2 and 4:4:4, by profile or by the extension alone, are asked about")
    func h264ChromaAsksTheDevice() {
        for record in [
            avcC(profile: 122, chroma: 2), avcC(profile: 244, chroma: 3), avcC(profile: 44, chroma: 3),
            avcC(profile: 122, extended: false),
            // A High profile record whose extension says 4:2:2.
            avcC(profile: 100, chroma: 2),
        ] {
            #expect(verdict(.h264, record, device: Device(.rejected(status: -12910))).routesToSoftware)
        }
    }

    @Test("a temporary VideoToolbox refusal keeps the native path")
    func notAvailableNowStaysNative() {
        let result = verdict(
            .h264, avcC(profile: 110, depth: 10), device: Device(.undetermined("VideoToolbox -12913"))
        )
        guard case .unclassified = result else {
            Issue.record("expected unclassified, got \(result)")
            return
        }
        #expect(!result.routesToSoftware)
    }

    // MARK: - HEVC

    @Test("HEVC Main and Main 10 4:2:0 are native without asking the device")
    func hevcMainSkipsTheDevice() {
        let device = Device(.rejected(status: -12906))
        #expect(verdict(.hevc, hvcC(profile: 2), device: device) == .native)
        #expect(verdict(.hevc, hvcC(profile: 1, depth: 8), device: device) == .native)
        #expect(device.queries == 0)
    }

    @Test("HEVC Rext 4:2:2 is asked about and goes to software when refused")
    func hevcRextAsksTheDevice() {
        let refusing = Device(.rejected(status: -12906))
        #expect(verdict(.hevc, hvcC(profile: 4, chroma: 2), device: refusing).routesToSoftware)
        #expect(refusing.queries == 1)
        // 12-bit 4:2:0 is Rext too.
        #expect(verdict(.hevc, hvcC(profile: 4, depth: 12), device: refusing).routesToSoftware)

        let accepting = Device(.accepted)
        #expect(verdict(.hevc, hvcC(profile: 4, chroma: 3), device: accepting) == .native)
        #expect(accepting.queries == 1)
    }

    // MARK: - AV1

    @Test("AV1 Main is native where the hardware is; High and Professional never are")
    func av1Profiles() {
        #expect(verdict(.av1, av1C(profile: 0)) == .native)
        #expect(verdict(.av1, av1C(profile: 0, highBitDepth: true)) == .native)
        #expect(verdict(.av1, av1C(profile: 1)).routesToSoftware)
        #expect(verdict(.av1, av1C(profile: 2, highBitDepth: true)).routesToSoftware)
        #expect(verdict(.av1, av1C(profile: 0), av1Supported: false).routesToSoftware)
    }

    @Test("AV1 without av1C keeps the codec-only gate")
    func av1WithoutRecord() {
        #expect(!verdict(.av1, nil, av1Supported: true).routesToSoftware)
        #expect(verdict(.av1, nil, av1Supported: false).routesToSoftware)
    }

    // MARK: - Unclassifiable records

    @Test("Annex-B, empty, missing and truncated records stay native and never reach the device")
    func unclassifiableStaysNative() {
        let device = Device(.rejected(status: -12906))
        for codec in [Probe.Codec.h264, .hevc] {
            for bytes: [UInt8]? in [
                [0x00, 0x00, 0x00, 0x01, 0x67, 0x6E, 0x00, 0x1F],  // Annex-B start code
                [0x00, 0x00, 0x01, 0x67, 0x6E, 0x00, 0x1F],
                [],
                nil,
                Array(Self.realHighAVCC.prefix(10)),  // SPS length overruns the record
                Array(hvcC(profile: 4).prefix(20)),
            ] {
                let result = verdict(codec, bytes, device: device)
                guard case .unclassified = result else {
                    Issue.record("\(codec) \(String(describing: bytes)): expected unclassified, got \(result)")
                    continue
                }
            }
        }
        #expect(device.queries == 0)
    }

    @Test("a record cut short or missing a parameter set never classifies, even against a filled cache")
    func damagedRecordsStayUnclassified() {
        let cache = Probe.Cache()
        let refusing = Device(.rejected(status: -12906))
        let rext = hvcC(profile: 4, chroma: 2)
        #expect(verdict(.hevc, rext, device: refusing, cache: cache).routesToSoftware)
        #expect(refusing.queries == 1)
        let high10 = avcC(profile: 110, depth: 10)
        #expect(verdict(.h264, high10, device: refusing, cache: cache).routesToSoftware)
        #expect(refusing.queries == 2)

        var noSPS = Array(rext.prefix(23))
        noSPS[22] = 0x02
        noSPS += [0xA0, 0x00, 0x01, 0x00, 0x02, 0x40, 0x01, 0xA2, 0x00, 0x01, 0x00, 0x02, 0x44, 0x01]
        // The PPS array (the last 7 bytes) dropped and numOfArrays lowered to
        // match, so the array loop ends exactly at the end of the record.
        var noPPS = Array(rext.dropLast(7))
        noPPS[22] = 0x02
        // Likewise without the VPS array: header, then the SPS and PPS arrays.
        let noVPS = Array(rext.prefix(22)) + [0x02] + Array(rext.suffix(14))
        let damaged: [(Probe.Codec, [UInt8])] = [
            // The header alone, still announcing three arrays: same cache key
            // as the refused Rext record above, so a parse would take `.rejected`.
            (.hevc, Array(rext.prefix(23))),
            (.hevc, Array(rext.dropLast(1))),  // last PPS byte missing
            (.hevc, noSPS),
            // Same key as the refused Rext record above, SPS intact.
            (.hevc, noPPS),
            (.hevc, noVPS),
            // An SPS array whose only entry is zero bytes long: same key as Rext.
            (.hevc, Array(rext.prefix(22)) + [0x01, 0xA1, 0x00, 0x01, 0x00, 0x00]),
            // avcC with zero SPS.
            (.h264, [0x01, 110, 0x00, 0x1F, 0xFF, 0xE0, 0x00]),
            // avcC announcing one SPS of length 0, then the High10 4:2:0
            // extension: same key as the refused High10 record above.
            (.h264, [0x01, 110, 0x00, 0x1F, 0xFF, 0xE1, 0x00, 0x00, 0x00, 0xFD, 0xFA, 0xFA, 0x00]),
            // High10 header and SPS, numOfPictureParameterSets = 0, then the
            // same extension: same key as the refused High10 record above.
            (.h264, Array(high10.prefix(12)) + [0x00] + Array(high10.suffix(4))),
            // High10 with numOfSequenceParameterSetExt = 1 but no entry after it.
            (.h264, Array(high10.dropLast(1)) + [0x01]),
            // High10 extension cut short: three, two and one bytes left.
            (.h264, Array(high10.dropLast(1))),
            (.h264, Array(high10.dropLast(2))),
            (.h264, Array(high10.dropLast(3))),
        ]
                var spsIsPPS = high10
        spsIsPPS[8] = 0x68  // the SPS entry's NAL header names a PPS
        var hevcSPSIsPPS = rext
        hevcSPSIsPPS[35] = 0x44  // SPS array whose entry is a PPS
        var mislabelled: [(Probe.Codec, [UInt8])] = [(.h264, spsIsPPS), (.hevc, hevcSPSIsPPS)]
        mislabelled.insert(contentsOf: damaged, at: 0)
        for (codec, bytes) in mislabelled {
            let result = verdict(codec, bytes, device: refusing, cache: cache)
            guard case .unclassified = result else {
                Issue.record("\(codec) \(bytes): expected unclassified, got \(result)")
                continue
            }
        }
        // The same High10 with one whole SPS extension entry is intact and
        // takes the cached refusal without a new query.
        let withSPSExt = Array(high10.dropLast(1)) + [0x01, 0x00, 0x01, 0x6D]
        #expect(verdict(.h264, withSPSExt, device: refusing, cache: cache).routesToSoftware)
        #expect(refusing.queries == 2)
    }

    @Test("a reserved AV1 profile keeps the codec-only gate")
    func av1ReservedProfileIsUnclassified() {
        for profile: UInt8 in [3, 7] {
            let result = verdict(.av1, av1C(profile: profile))
            guard case .unclassified = result else {
                Issue.record("profile \(profile): expected unclassified, got \(result)")
                continue
            }
        }
        // The exact record from review: marker+version, seq_profile 7.
        #expect(!verdict(.av1, [0x81, 0xE8, 0x00, 0x00]).routesToSoftware)
    }

    // MARK: - Cache

    @Test("the device is asked once per format; a temporary refusal is asked again")
    func cachesDefiniteAnswers() {
        let cache = Probe.Cache()
        let refusing = Device(.rejected(status: -12906))
        #expect(verdict(.h264, avcC(profile: 110, depth: 10), device: refusing, cache: cache).routesToSoftware)
        #expect(verdict(.h264, avcC(profile: 110, depth: 10), device: refusing, cache: cache).routesToSoftware)
        #expect(refusing.queries == 1)

        let busy = Device(.undetermined("VideoToolbox -12913"))
        _ = verdict(.hevc, hvcC(profile: 4, chroma: 2), device: busy, cache: cache)
        _ = verdict(.hevc, hvcC(profile: 4, chroma: 2), device: busy, cache: cache)
        #expect(busy.queries == 2)
    }

    // MARK: - Routing

    @Test("a software verdict routes H.264 to the software path with the reason")
    func softwareVerdictRoutes() throws {
        let refusal = HardwareDecodeVerdict.software(reason: "H.264 profile 110 4:2:0 10-bit has no hardware decoder")
        let info = SourceInfo(
            formatName: "matroska",
            duration: 60,
            video: VideoTrackInfo(
                streamIndex: 0, codecName: "h264", profileName: "High 10", profile: 110, level: 41,
                width: 1920, height: 1080, sampleAspectRatio: nil, bitDepth: 10,
                colorPrimariesName: nil, colorTransferName: nil, colorSpaceName: nil, isBT2020: false,
                frameRate: 23.976, frameRateSource: .averageFrameRate, fieldOrder: .progressive,
                hevcConfiguration: nil, avcConfiguration: nil, av1Configuration: nil,
                nalUnitLengthSize: 4, dolbyVision: nil, dynamicRange: .sdr,
                copyability: .unsupported, hardwareDecode: refusal
            ),
            audioTracks: []
        )
        let decision = try PrismCoreEngine.decide(for: info)
        #expect(decision.engine == .software)
        #expect(decision.reason.contains("no hardware decoder"))
    }

    @Test("the H.264 fixture probes native without a device query")
    func fixtureIsNative() throws {
        let url = try #require(Bundle.module.url(forResource: "Fixtures/h264_aac.mkv", withExtension: nil))
        let info = try SourceProbe.probe(url: url)
        #expect(info.video?.hardwareDecode == .native)
        #expect(info.video?.copyability == .streamCopy)
    }

    #if canImport(VideoToolbox)
    /// iOS 16 has no require-hardware key, so the query answers
    /// `.undetermined` there by design.
    static var canRequireHardware: Bool {
        if #available(iOS 17, *) { return true }
        return false
    }

    /// Opt-in (`PRISMCORE_HW_DECODE=1`) for a named device run: the shared
    /// hardware decoder can be busy or missing on a CI host, and the routing
    /// rules are already pinned on the injected device above.
    @Test(
        "the real device accepts H.264 High 8-bit",
        .enabled(if: ProcessInfo.processInfo.environment["PRISMCORE_HW_DECODE"] == "1"),
        .enabled(if: HardwareDecodeCapabilityProbeTests.canRequireHardware),
        // A virtualised Mac may have no hardware H.264 at all.
        .enabled(if: VTIsHardwareDecodeSupported(kCMVideoCodecType_H264))
    )
    func realDeviceAcceptsHigh() {
        let answer = Probe.videoToolboxQuery(.h264, Data(Self.realHighAVCC), 320, 180)
        switch answer {
        case .accepted:
            break
        case .undetermined(let why) where why == "VideoToolbox \(kVTVideoDecoderNotAvailableNowErr)":
            // Hardware busy right now (another session, a backgrounded app):
            // production keeps the native path on this, and it says nothing
            // about the format, so it is no failure here either.
            break
        default:
            Issue.record("expected the hardware decoder to accept H.264 High 8-bit, got \(answer)")
        }
    }
    #endif
}

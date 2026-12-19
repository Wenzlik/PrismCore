import Testing
import Libavutil
@testable import PrismCore

/// Half-tagged SDR BT.709 encodes leave `color_trc` unspecified; served that
/// way AVPlayer picks its own curve and the picture is washed out.
@Suite("SDR BT.709 transfer fallback")
struct SDRTransferFallbackTests {

    private func transfer(
        _ primaries: AVColorPrimaries,
        _ trc: AVColorTransferCharacteristic,
        _ matrix: AVColorSpace,
        hlg: Bool = false,
        dolbyVision: Bool = false
    ) -> AVColorTransferCharacteristic {
        HLSRemuxer.sdrTransfer(
            primaries: primaries, transfer: trc, matrix: matrix,
            servesHLGTransfer: hlg, dolbyVision: dolbyVision
        )
    }

    @Test("half-tagged BT.709 gets the BT.709 transfer")
    func halfTaggedBT709IsFilled() {
        #expect(transfer(AVCOL_PRI_BT709, AVCOL_TRC_UNSPECIFIED, AVCOL_SPC_BT709) == AVCOL_TRC_BT709)
        #expect(transfer(AVCOL_PRI_BT709, AVCOL_TRC_UNSPECIFIED, AVCOL_SPC_UNSPECIFIED) == AVCOL_TRC_BT709)
        #expect(transfer(AVCOL_PRI_UNSPECIFIED, AVCOL_TRC_UNSPECIFIED, AVCOL_SPC_BT709) == AVCOL_TRC_BT709)
        #expect(HLSRemuxer.colrDescription(
            primaries: AVCOL_PRI_BT709,
            transfer: transfer(AVCOL_PRI_BT709, AVCOL_TRC_UNSPECIFIED, AVCOL_SPC_BT709),
            matrix: AVCOL_SPC_BT709, range: AVCOL_RANGE_MPEG
        ) == "nclx 1/1/1 limited")
    }

    @Test("an explicit transfer is never replaced")
    func explicitTransferIsKept() {
        for trc in [AVCOL_TRC_BT709, AVCOL_TRC_SMPTE170M, AVCOL_TRC_IEC61966_2_1,
                    AVCOL_TRC_SMPTE2084, AVCOL_TRC_ARIB_STD_B67] {
            #expect(transfer(AVCOL_PRI_BT709, trc, AVCOL_SPC_BT709) == trc)
        }
    }

    @Test("HLG served as HLG and Dolby Vision are left alone")
    func hlgAndDolbyVisionAreExcluded() {
        #expect(transfer(AVCOL_PRI_BT709, AVCOL_TRC_UNSPECIFIED, AVCOL_SPC_BT709, hlg: true)
            == AVCOL_TRC_UNSPECIFIED)
        // P5 and P8.1 alike: any declared Dolby Vision configuration.
        #expect(transfer(AVCOL_PRI_BT709, AVCOL_TRC_UNSPECIFIED, AVCOL_SPC_BT709, dolbyVision: true)
            == AVCOL_TRC_UNSPECIFIED)
        #expect(transfer(AVCOL_PRI_UNSPECIFIED, AVCOL_TRC_UNSPECIFIED, AVCOL_SPC_BT709, dolbyVision: true)
            == AVCOL_TRC_UNSPECIFIED)
    }

    @Test("BT.601, BT.2020, untagged and conflicting tags are left alone")
    func nonBT709IsLeftAlone() {
        let cases: [(AVColorPrimaries, AVColorSpace)] = [
            (AVCOL_PRI_BT470BG, AVCOL_SPC_BT470BG),
            (AVCOL_PRI_SMPTE170M, AVCOL_SPC_SMPTE170M),
            (AVCOL_PRI_UNSPECIFIED, AVCOL_SPC_BT470BG),
            (AVCOL_PRI_SMPTE170M, AVCOL_SPC_UNSPECIFIED),
            (AVCOL_PRI_BT2020, AVCOL_SPC_BT2020_NCL),
            (AVCOL_PRI_BT2020, AVCOL_SPC_UNSPECIFIED),
            (AVCOL_PRI_UNSPECIFIED, AVCOL_SPC_BT2020_CL),
            (AVCOL_PRI_UNSPECIFIED, AVCOL_SPC_UNSPECIFIED),
            (AVCOL_PRI_BT709, AVCOL_SPC_BT470BG),
            (AVCOL_PRI_BT709, AVCOL_SPC_SMPTE170M),
            (AVCOL_PRI_BT709, AVCOL_SPC_BT2020_NCL),
            (AVCOL_PRI_BT470BG, AVCOL_SPC_BT709),
            (AVCOL_PRI_SMPTE170M, AVCOL_SPC_BT709),
            (AVCOL_PRI_BT2020, AVCOL_SPC_BT709),
        ]
        for (primaries, matrix) in cases {
            #expect(transfer(primaries, AVCOL_TRC_UNSPECIFIED, matrix) == AVCOL_TRC_UNSPECIFIED,
                    "primaries \(primaries.rawValue) matrix \(matrix.rawValue)")
        }
    }
}

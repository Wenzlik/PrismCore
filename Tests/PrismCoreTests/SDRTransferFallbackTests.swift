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
        range: DynamicRange = .sdr,
        declared: DolbyVisionConfiguration? = nil,
        strips: Bool = false
    ) -> AVColorTransferCharacteristic {
        HLSRemuxer.sdrTransfer(
            primaries: primaries, transfer: trc, matrix: matrix,
            dynamicRange: range, declaredDolbyVision: declared, stripsDolbyVisionRecord: strips
        )
    }

    private func dolbyVision(profile: UInt8, compat: UInt8) -> DolbyVisionConfiguration {
        DolbyVisionConfiguration(
            versionMajor: 1, versionMinor: 0, profile: profile, level: 6,
            rpuPresent: true, enhancementLayerPresent: false,
            baseLayerPresent: profile != 5, baseLayerSignalCompatibilityID: compat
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

    @Test("HLG and PQ output are left alone, with or without Dolby Vision")
    func nonSDRRangeIsExcluded() {
        // HLG served as HLG (broadcast SEI or 8.4) and PQ alike: a BT.709
        // transfer would contradict the manifest's VIDEO-RANGE.
        for range in [DynamicRange.hlg, .pq] {
            #expect(transfer(AVCOL_PRI_BT709, AVCOL_TRC_UNSPECIFIED, AVCOL_SPC_BT709, range: range)
                == AVCOL_TRC_UNSPECIFIED)
        }
    }

    @Test("Dolby Vision served as Dolby Vision is left alone")
    func activeDolbyVisionIsExcluded() {
        // P5 and P8.1 kept on a DV display: the record decides the picture.
        for dv in [dolbyVision(profile: 5, compat: 0), dolbyVision(profile: 8, compat: 1)] {
            #expect(transfer(AVCOL_PRI_BT709, AVCOL_TRC_UNSPECIFIED, AVCOL_SPC_BT709, declared: dv)
                == AVCOL_TRC_UNSPECIFIED)
        }
    }

    @Test("Profile 8.2 with its record stripped is plain SDR and gets BT.709")
    func profile82StrippedIsFilled() {
        // Regression: "any DV declaration" used to exclude 8.2, which is
        // declared but served as plain SDR `hvc1` without its record.
        for dvDisplay in [false, true] {
            let serving = HLSRemuxer.dolbyVisionServing(
                source: dolbyVision(profile: 8, compat: 2), converting: false,
                presentsBaseLayer: false, displayIsDolbyVisionCapable: dvDisplay
            )
            #expect(serving.declared != nil)
            #expect(serving.stripsRecord)
            #expect(transfer(AVCOL_PRI_BT709, AVCOL_TRC_UNSPECIFIED, AVCOL_SPC_BT709,
                             declared: serving.declared, strips: serving.stripsRecord)
                == AVCOL_TRC_BT709)
        }
    }

    @Test("base layer presented alone as PQ does not get BT.709")
    func baseLayerOnlyPQIsExcluded() {
        // Regression: `baseLayerOnly` declares nothing, so "no DV declared"
        // let a PQ-served base layer with a BT.709 VUI get a BT.709 `colr`.
        let serving = HLSRemuxer.dolbyVisionServing(
            source: dolbyVision(profile: 8, compat: 1), converting: false,
            presentsBaseLayer: true, displayIsDolbyVisionCapable: false
        )
        #expect(serving.declared == nil)
        #expect(transfer(AVCOL_PRI_BT709, AVCOL_TRC_UNSPECIFIED, AVCOL_SPC_BT709, range: .pq,
                         declared: serving.declared, strips: serving.stripsRecord)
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

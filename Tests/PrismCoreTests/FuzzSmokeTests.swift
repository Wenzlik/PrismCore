import Testing
import Foundation
@testable import PrismCore

/// The always-on half of the fuzz harness: every `FuzzTargets` entry, driven
/// with deterministic pseudo-random inputs on every test run.
///
/// This is not coverage-guided fuzzing — deep runs are the `prismcore-fuzz`
/// executable's job, run deliberately and for minutes-to-hours (AGENTS.md
/// "Fuzzing"). What this buys is cheaper and runs in CI: no parser regression
/// can ship that crashes or violates its invariants on the first few thousand
/// inputs a mutator derives from known-valid seeds. Deterministic by
/// construction — a failure names the exact `(target, seed)` and reproduces
/// forever, which a seeded-by-time fuzz test does not.
@Suite("Fuzz smoke")
struct FuzzSmokeTests {

    /// Iterations per target per shape (random / mutated). The whole suite has
    /// to stay a sub-second line item of the test run; depth is the
    /// executable's business.
    private static let iterations = 3_000

    /// Per-name seed from the UTF-8 sum, not `hashValue` — that one is
    /// process-seeded, and this suite's value is that a failure reproduces.
    private static func seed(_ base: UInt64, _ name: String) -> UInt64 {
        base &+ UInt64(name.utf8.reduce(0) { $0 + Int($1) })
    }

    @Test("Every target survives raw random bytes", arguments: FuzzTargets.all.keys.sorted())
    func randomBytes(targetName: String) {
        let target = FuzzTargets.all[targetName]!
        var rng = SplitMix64(seed: Self.seed(0x5EED_0000, targetName))
        for _ in 0..<Self.iterations {
            target(rng.bytes(count: Int(rng.next() % 512)))
        }
    }

    @Test(
        "Every target survives mutations of valid seeds",
        arguments: FuzzTargets.all.keys.sorted()
    )
    func mutatedSeeds(targetName: String) {
        let target = FuzzTargets.all[targetName]!
        let seeds = FuzzSeeds.corpus[targetName] ?? []
        #expect(!seeds.isEmpty, "target \(targetName) has no seed corpus")
        var rng = SplitMix64(seed: Self.seed(0xC0FFEE, targetName))
        for iteration in 0..<Self.iterations {
            target(rng.mutate(seeds[iteration % seeds.count]))
        }
    }

    /// The seeds must be *accepted* by their parsers — a corpus of inputs the
    /// parser rejects at the first field exercises nothing. This is the
    /// assertion that keeps the corpus honest as parsers evolve.
    @Test("Seed corpus reaches the deep paths")
    func seedsAreAccepted() throws {
        #expect(EAC3Configuration.parse(dec3: FuzzSeeds.dec3Payload)?.declaresAtmos == true)
        #expect(
            EAC3Syncframe.atmosComplexityIndex(in: FuzzSeeds.eac3LikeFrame) == 16,
            "the syncframe seed must walk all the way to its addbsi"
        )
        #expect(ISOBMFFPatch.locate("dec3", in: Data(FuzzSeeds.audioInitSegment)) != nil)
        #expect(
            TrueHDMajorSync.carriesObjectAudio(in: FuzzSeeds.trueHDAtmosUnits) == true,
            "the TrueHD seed must step over its first unit and read Atmos off the second"
        )
        #expect(
            FuzzSeeds.flacMatroskaPrivate.withUnsafeBufferPointer { FLACStreamInfo.blockSizes(extradata: $0) }?.min == 128,
            "the FLAC seed must pass the fLaC header and reach the STREAMINFO"
        )
        #expect(ISOBMFFPatch.locate("hvcC", in: Data(FuzzSeeds.videoInitSegment)) != nil)
        #expect(HEVCNALUnits.units(in: FuzzSeeds.hevcPacket, lengthSize: 4)?.count == 3)
        // The hvcC seed needs normalizing (array_completeness = 0, SEI array,
        // PPS before SPS), so the idempotence invariant's interesting branch
        // actually runs.
        #expect(HVCCNormalizer.normalize(hvcC: Data(FuzzSeeds.hvcCRecord)) != nil)
        #expect(!TextSubtitleConverter.cues(fromSRT: FuzzSeeds.srtText).isEmpty)
        // The VTT seed's `line:85%` must survive to the settings, or the
        // settings-safety invariant never runs on a mutation of it.
        #expect(TextSubtitleConverter.cues(fromWebVTT: FuzzSeeds.vttText).first?.settings == "line:85%")
        // The ASS seed must reach the override translation: tag, alignment
        // and a normalized anchor all present.
        let ass = TextSubtitleConverter.convert(
            Data(FuzzSeeds.assEvent.utf8), kind: .ass,
            playResolution: .init(width: 8, height: 10)
        )
        #expect(ass?.text == "<i>Hi</i>\nthere")
        #expect(ass?.placement == TextCuePlacement(alignment: 8, anchor: .init(x: 0.5, y: 0.5)))
        #expect(
            TextSubtitleConverter.cueText(from: Data(FuzzSeeds.tx3gSample), kind: .movText)
                == "Sample"
        )
        // The styled seeds must reach the style lookup, the drawing skip and
        // the styl entries, or the styled-runs invariants never run deep.
        let script = TextSubtitleConverter.cues(fromASS: FuzzSeeds.assScript)
        #expect(script.first?.styled?.plainText == "Red sign")
        #expect(script.first?.styled?.runs.first?.color == SubtitleColor(red: 255, green: 0, blue: 0))
        #expect(script.first?.styled?.runs.last?.isBold == true)
        #expect(script.first?.styled?.placement?.alignment == 8)
        #expect(TextSubtitleConverter.movTextStyled(Data(FuzzSeeds.tx3gStyledSample))?.runs.first?.isBold == true)
        // The caption seed must reach the terminal, not merely the SEI walk: a
        // flipped-and-erased pop-on caption is the whole path in one packet.
        let captionReader = ClosedCaptionReader(framing: .annexB, codec: .h264)
        FuzzSeeds.captionedAccessUnit.withUnsafeBufferPointer {
            captionReader.ingest($0, presentationSeconds: 1)
        }
        #expect(captionReader.flush(at: 2).first?.cue.text == "HI♪")
        // The XDS seed must reach the packet state machine, not merely the SEI
        // walk: exactly the caption survives, and neither half of the programme
        // name it is interleaved with does.
        let xdsReader = ClosedCaptionReader(framing: .annexB, codec: .h264)
        FuzzSeeds.xdsAccessUnit.withUnsafeBufferPointer {
            xdsReader.ingest($0, presentationSeconds: 1)
        }
        let xdsCues = xdsReader.flush(at: 2)
        #expect(xdsCues.map(\.channel) == [3])
        #expect(xdsCues.map(\.cue.text) == ["HI"])

        // The layout seeds must reach the verdicts, not merely the first
        // element: a seed the walk abandons at byte 0 exercises nothing a
        // mutation of it could then break.
        func layout(_ seed: [UInt8], _ format: String) -> ContainerLayoutScanner.Layout {
            let data = Data(seed)
            return ContainerLayoutScanner.scan(formatName: format, byteSize: Int64(seed.count)) {
                offset, count in
                guard offset >= 0, count > 0, let start = Int(exactly: offset),
                      start + count <= data.count else { return nil }
                return Data(data[start..<(start + count)])
            }
        }
        let matroska = layout(FuzzSeeds.matroskaHead, "matroska,webm")
        #expect(matroska.firstMediaOffset != nil, "the Matroska seed never reached a Cluster")
        #expect(matroska.indexLocation == .tail, "the Matroska seed's SeekHead never resolved its Cues")
        let mp4 = layout(FuzzSeeds.faststartMP4Head, "mov,mp4,m4a,3gp,3g2,mj2")
        #expect(mp4.headerBytes != nil, "the MP4 seed never reached mdat")
        #expect(mp4.indexLocation == .head)

        // The HDR10+ seeds must get past both decoys to the real message in
        // each carriage — a seed the walk gives up on at the banner, or
        // mistakes the caption message for, exercises neither test.
        for (seed, framing) in [
            (FuzzSeeds.hdr10PlusAccessUnit(annexB: false), HEVCNALUnits.Framing.lengthPrefixed(4)),
            (FuzzSeeds.hdr10PlusAccessUnit(annexB: true), .annexB),
        ] {
            let version = seed.withUnsafeBufferPointer {
                HDR10PlusScout.applicationVersion(inPacket: $0, framing: framing, codec: .hevc)
            }
            #expect(version == 1, "the HDR10+ seed never reached its message (\(framing))")
        }

        // The alternative-transfer seeds must step over the decoy message and
        // read the HLG code point in both carriages.
        for (seed, framing) in [
            (FuzzSeeds.alternativeTransferUnit, HEVCNALUnits.Framing.lengthPrefixed(4)),
            ([0, 0, 0, 1] + FuzzSeeds.alternativeTransferNAL, .annexB),
        ] {
            let transfer = seed.withUnsafeBufferPointer {
                AlternativeTransferSEI.preferredTransfer(inPacket: $0, framing: framing, codec: .hevc)
            }
            #expect(transfer == 18, "the alternative-transfer seed never reached its message (\(framing))")
        }

        // The FEL peak-align seed must be escaped (so the escape round-trip
        // runs), pass the CRC proof, find the DM block and both ext blocks
        // past the L2 it steps over, and actually lower — the whole rewrite.
        typealias Aligner = DolbyVisionRPUPeakAligner
        let nal = FuzzSeeds.doviRPUNAL
        let reported = FuzzSeeds.doviRPUReported
        let rpu = Aligner.unescape(Array(nal[2...]))
        #expect(rpu.count < nal.count - 2, "the peak-align seed carries no emulation-prevention byte")
        let layout = Aligner.locate(in: rpu, reported: reported)
        #expect(layout?.level1 != nil && layout?.level6 != nil, "the peak-align seed never reached its ext blocks")
        let target = try #require(Aligner.target(for: reported, elType: "FEL", baseLayerPeakNits: 1000))
        let aligned = Aligner.rewrite(nal, reported: reported, target: target)
        #expect(aligned != nil && aligned != nal, "the peak-align seed was not rewritten")
        // A mutation is only worth anything past the CRC proof: one flipped
        // header bit is refused as-is and accepted once the target repairs it.
        var mutated = nal
        mutated[3] ^= 0x01
        #expect(Aligner.rewrite(mutated, reported: reported, target: target) == nil)
        #expect(FuzzTargets.repairingRPUCRC(mutated).flatMap {
            Aligner.rewrite($0, reported: reported, target: target)
        } != nil, "a CRC-repaired mutation never reaches the rewrite")

        // The RPU-carry seeds must reach the append in their own carriage —
        // the packet untouched, the primer framed behind it — and the
        // RPU-bearing one must replace the remembered RPU, or mutations never
        // exercise the append, its framing or the state it keeps.
        for (seed, framing) in [
            (FuzzSeeds.doviCarryAnnexB, HEVCNALUnits.Framing.annexB),
            (FuzzSeeds.doviCarryLengthPrefixed, .lengthPrefixed(4)),
        ] {
            let carry = try #require(DolbyVisionRPUCarryForward(framing: framing))
            let primer = FuzzTargets.doviCarryFramed(FuzzTargets.doviCarryPrimer, framing)
            #expect(carry.process(packet: FuzzTargets.doviCarryFramed(FuzzTargets.doviCarrySlice, framing) + primer) == nil)
            #expect(carry.process(packet: seed) == seed + primer, "the carry seed never got the RPU (\(framing))")
        }
        let replacing = try #require(DolbyVisionRPUCarryForward(framing: .annexB))
        let probe = FuzzTargets.doviCarryFramed(FuzzTargets.doviCarrySlice, .annexB)
        _ = replacing.process(packet: probe + FuzzTargets.doviCarryFramed(FuzzTargets.doviCarryPrimer, .annexB))
        #expect(replacing.process(packet: FuzzSeeds.doviCarryAnnexBWithRPU) == nil)
        #expect(
            replacing.process(packet: probe) == probe + [0x00, 0x00, 0x00, 0x01, 0x7C, 0x01, 0x22, 0x33, 0x80],
            "the RPU-bearing carry seed did not replace the remembered RPU"
        )
    }
}

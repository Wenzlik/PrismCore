import Testing
import Foundation
@testable import PrismCore

/// The silent-JOC probe: AudioToolbox renders some E-AC-3 JOC streams as
/// all-zero PCM once `dec3` declares the TS 103 420 extension, while FFmpeg's
/// core decode of the same frames is ordinary 5.1. What is pinned here is the
/// decision (both decoders scripted, so no device is needed) and the `dec3`
/// rewrite the fallback serves. The invariant above all: a **silent source**
/// — a film opening on silence — must never cost a track its Atmos.
@Suite("Silent E-AC-3 JOC probe")
struct SilentJOCProbeTests {

    // MARK: - Scripted decoders

    private struct Boom: Error {}

    /// Answers peaks in call order; `nil` past the script (priming / no PCM).
    private final class ScriptedDecoder: SilentJOCProbe.PeakDecoder {
        let peaks: [Float?]
        let failAt: Int?
        private(set) var calls = 0

        init(_ peaks: [Float?], failAt: Int? = nil) {
            self.peaks = peaks
            self.failAt = failAt
        }

        func peak(of packet: UnsafeBufferPointer<UInt8>) throws -> Float? {
            defer { calls += 1 }
            if calls == failAt { throw Boom() }
            return calls < peaks.count ? peaks[calls] : nil
        }
    }

    /// A probe over two scripted decoders, counting how often each was built
    /// and what cookie AudioToolbox's stand-in was handed.
    private final class Harness {
        let core: ScriptedDecoder
        let apple: ScriptedDecoder
        var coreBuilds = 0
        var appleBuilds = 0
        var cookie: [UInt8]?
        var probe: SilentJOCProbe!

        init(
            core: [Float?], apple: [Float?], budget: Int = SilentJOCProbe.packetBudget,
            coreFails: Bool = false, appleFails: Bool = false, appleFailsAt: Int? = nil
        ) {
            self.core = ScriptedDecoder(core)
            self.apple = ScriptedDecoder(apple, failAt: appleFailsAt)
            probe = SilentJOCProbe(
                budget: budget,
                makeCore: { [unowned self] in
                    self.coreBuilds += 1
                    if coreFails { throw Boom() }
                    return self.core
                },
                makeApple: { [unowned self] cookie in
                    self.appleBuilds += 1
                    self.cookie = cookie
                    if appleFails { throw Boom() }
                    return self.apple
                }
            )
        }

        func feed(_ count: Int) {
            for index in 0..<count {
                let packet: [UInt8] = [0x0B, 0x77, UInt8(truncatingIfNeeded: index)]
                packet.withUnsafeBufferPointer { probe.collect($0) }
            }
        }
    }

    private static let audible: Float = 0.25
    private static let required = SilentJOCProbe.requiredAudibleFrames
    private static let cookie: [UInt8] = [0x01, 0x02]

    // MARK: - a) A silent intro keeps JOC

    @Test("silent core and silent AudioToolbox (a silent intro) never fall back")
    func silentIntroKeepsJOC() {
        let n = SilentJOCProbe.packetBudget
        let harness = Harness(core: Array(repeating: 0, count: n), apple: Array(repeating: 0, count: n))
        harness.feed(n)
        #expect(harness.probe.decide(cookie: Self.cookie) == .keepJOC(.inconclusive))
        #expect(harness.apple.calls == n, "every collected packet was put on trial")
    }

    @Test("dither below -80 dBFS is not audible core; the threshold is strict")
    func ditherIsNotAudible() {
        let n = 40
        let quiet = SilentJOCProbe.audibleThreshold
        let harness = Harness(core: Array(repeating: quiet, count: n), apple: Array(repeating: 0, count: n))
        harness.feed(n)
        #expect(harness.probe.decide(cookie: Self.cookie) == .keepJOC(.inconclusive))
    }

    @Test("one stray audible core frame in a silent stretch is not enough")
    func strayTransientIsNotEnough() {
        let n = 40
        var core: [Float?] = Array(repeating: 0, count: n)
        core[3] = Self.audible
        let harness = Harness(core: core, apple: Array(repeating: 0, count: n))
        harness.feed(n)
        #expect(harness.probe.decide(cookie: Self.cookie) == .keepJOC(.inconclusive))
    }

    // MARK: - b) Audible core, silent AudioToolbox → the 5.1 core

    @Test("audible core over silent AudioToolbox falls back to the core")
    func silentAppleOverAudibleCoreFallsBack() {
        let n = 30
        let harness = Harness(core: Array(repeating: Self.audible, count: n), apple: Array(repeating: 0, count: n))
        harness.feed(n)
        #expect(harness.probe.decide(cookie: Self.cookie) == .fallbackToCore)
        // Decided as soon as the evidence was in, not at the end of the budget.
        #expect(harness.apple.calls == Self.required)
        // AudioToolbox was given exactly the declaration on trial.
        #expect(harness.cookie == Self.cookie)
    }

    @Test("AudioToolbox priming (no PCM yet) does not count as silence")
    func applePrimingIsNotSilence() {
        let n = 30
        // AudioToolbox delays its output by two packets.
        let apple: [Float?] = [nil, nil] + Array(repeating: 0, count: n - 2)
        let harness = Harness(core: Array(repeating: Self.audible, count: n), apple: apple)
        harness.feed(n)
        #expect(harness.probe.decide(cookie: Self.cookie) == .fallbackToCore)
        #expect(harness.apple.calls == Self.required + 2)
    }

    @Test("AudioToolbox never producing PCM proves nothing")
    func appleNoOutputIsInconclusive() {
        let n = 30
        let harness = Harness(core: Array(repeating: Self.audible, count: n), apple: Array(repeating: nil, count: n))
        harness.feed(n)
        #expect(harness.probe.decide(cookie: Self.cookie) == .keepJOC(.inconclusive))
    }

    @Test("a core packet FFmpeg cannot decode answers nothing rather than 'silent'")
    func undecodableCorePacketsDoNotCount() {
        let n = 30
        let harness = Harness(core: Array(repeating: nil, count: n), apple: Array(repeating: 0, count: n))
        harness.feed(n)
        #expect(harness.probe.decide(cookie: Self.cookie) == .keepJOC(.inconclusive))
    }

    // MARK: - c) Both audible → native JOC

    @Test("audible AudioToolbox output keeps native JOC")
    func audibleAppleKeepsJOC() {
        let n = 30
        let harness = Harness(core: Array(repeating: Self.audible, count: n), apple: Array(repeating: Self.audible, count: n))
        harness.feed(n)
        #expect(harness.probe.decide(cookie: Self.cookie) == .keepJOC(.appleAudible))
        #expect(harness.apple.calls == 1, "the first audible output settles it")
    }

    @Test("audible AudioToolbox after a silent stretch still keeps JOC")
    func lateAudibleAppleKeepsJOC() {
        let n = 30
        // Silent intro on both sides, then the programme starts — and AudioToolbox plays it.
        let core: [Float?] = Array(repeating: 0, count: 5) + Array(repeating: Self.audible, count: n - 5)
        let apple: [Float?] = Array(repeating: 0, count: 6) + Array(repeating: Self.audible, count: n - 6)
        let harness = Harness(core: core, apple: apple)
        harness.feed(n)
        #expect(harness.probe.decide(cookie: Self.cookie) == .keepJOC(.appleAudible))
    }

    // MARK: - d) Budget and cache

    @Test("audible core arriving after a silent intro, within the budget, still decides")
    func audibleWithinBudget() {
        let budget = 20
        let silent = budget - Self.required
        let core: [Float?] = Array(repeating: 0, count: silent) + Array(repeating: Self.audible, count: Self.required)
        let harness = Harness(core: core, apple: Array(repeating: 0, count: budget), budget: budget)
        harness.feed(budget)
        #expect(harness.probe.decide(cookie: Self.cookie) == .fallbackToCore)
    }

    @Test("packets past the budget are not collected; an unfinished case stays inconclusive")
    func budgetExhausted() {
        let budget = 20
        // The audible stretch starts one frame too late to complete inside the budget.
        let silent = budget - Self.required + 1
        let core: [Float?] = Array(repeating: 0, count: silent) + Array(repeating: Self.audible, count: 50)
        let harness = Harness(core: core, apple: Array(repeating: 0, count: 100), budget: budget)
        harness.feed(100)
        #expect(harness.probe.decide(cookie: Self.cookie) == .keepJOC(.inconclusive))
        #expect(harness.core.calls == budget)
        #expect(harness.apple.calls == budget)
    }

    @Test("the verdict is decided once and cached for the track")
    func verdictIsCached() {
        let n = 30
        let harness = Harness(core: Array(repeating: Self.audible, count: n), apple: Array(repeating: 0, count: n))
        harness.feed(n)
        #expect(harness.probe.verdict == nil)
        #expect(harness.probe.decide(cookie: Self.cookie) == .fallbackToCore)
        let appleCalls = harness.apple.calls
        harness.feed(n)   // later packets are ignored
        #expect(harness.probe.decide(cookie: [0xFF]) == .fallbackToCore)
        #expect(harness.probe.verdict == .fallbackToCore)
        #expect(harness.coreBuilds == 1 && harness.appleBuilds == 1)
        #expect(harness.apple.calls == appleCalls)
        #expect(harness.cookie == Self.cookie)
    }

    @Test("an inconclusive verdict is cached too — later segments never re-probe")
    func inconclusiveIsCached() {
        let harness = Harness(core: Array(repeating: 0, count: 10), apple: Array(repeating: 0, count: 10))
        harness.feed(10)
        #expect(harness.probe.decide(cookie: Self.cookie) == .keepJOC(.inconclusive))
        #expect(harness.probe.decide(cookie: Self.cookie) == .keepJOC(.inconclusive))
        #expect(harness.appleBuilds == 1)
    }

    @Test("nothing collected: keep JOC without building a decoder")
    func noPackets() {
        let harness = Harness(core: [], apple: [])
        #expect(harness.probe.decide(cookie: Self.cookie) == .keepJOC(.noPackets))
        #expect(harness.coreBuilds == 0 && harness.appleBuilds == 0)
    }

    // MARK: - e) Failures never fall back

    @Test("AudioToolbox failing to initialise is a broken probe, not a silent decode")
    func appleInitFailureKeepsJOC() {
        let n = 30
        let harness = Harness(
            core: Array(repeating: Self.audible, count: n), apple: Array(repeating: 0, count: n), appleFails: true
        )
        harness.feed(n)
        #expect(harness.probe.decide(cookie: Self.cookie) == .keepJOC(.appleFailed))
        #expect(harness.probe.decide(cookie: Self.cookie) == .keepJOC(.appleFailed), "cached, not retried")
        #expect(harness.appleBuilds == 1)
    }

    @Test("AudioToolbox erroring mid-decode keeps JOC, even after silent outputs")
    func appleDecodeErrorKeepsJOC() {
        let n = 30
        let harness = Harness(
            core: Array(repeating: Self.audible, count: n), apple: Array(repeating: 0, count: n),
            appleFailsAt: Self.required - 1
        )
        harness.feed(n)
        #expect(harness.probe.decide(cookie: Self.cookie) == .keepJOC(.appleFailed))
    }

    @Test("no FFmpeg reference: keep JOC")
    func coreInitFailureKeepsJOC() {
        let harness = Harness(core: [], apple: Array(repeating: 0, count: 30), coreFails: true)
        harness.feed(30)
        #expect(harness.probe.decide(cookie: Self.cookie) == .keepJOC(.coreFailed))
    }

    // MARK: - The decision rule on its own

    @Test("Tally: AudioToolbox outputs before the core gets audible do not count")
    func tallyCountsOnlyAfterAudible() {
        var tally = SilentJOCProbe.Tally()
        for _ in 0..<20 { #expect(tally.note(core: 0, apple: 0) == nil) }
        for _ in 0..<(Self.required - 1) { #expect(tally.note(core: Self.audible, apple: 0) == nil) }
        #expect(tally.note(core: Self.audible, apple: 0) == .fallbackToCore)
    }

    // MARK: - f) dec3: withdrawing the declaration

    /// MSB-first bit writer for hand-built `dec3` payloads.
    private struct Bits {
        var bytes: [UInt8] = []
        private var count = 0
        mutating func write(_ value: Int, _ width: Int) {
            for shift in stride(from: width - 1, through: 0, by: -1) {
                if count % 8 == 0 { bytes.append(0) }
                bytes[bytes.count - 1] |= UInt8((value >> shift) & 1) << (7 - UInt8(count % 8))
                count += 1
            }
        }
    }

    /// A 5.1 `dec3`; each entry of `dependents` is one independent substream.
    private static func dec3(dependents: [Int] = [0], joc: Int? = nil) -> [UInt8] {
        var bits = Bits()
        bits.write(768, 13); bits.write(dependents.count - 1, 3)
        for deps in dependents {
            bits.write(0, 2); bits.write(16, 5); bits.write(0, 1); bits.write(0, 1)
            bits.write(0, 3); bits.write(7, 3); bits.write(1, 1); bits.write(0, 3)
            bits.write(deps, 4)
            if deps == 0 { bits.write(0, 1) } else { bits.write(0x100, 9) }
        }
        if let joc { bits.write(0, 7); bits.write(1, 1); bits.write(joc, 8) }
        return bits.bytes
    }

    private static func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
        let size = UInt32(payload.count + 8)
        return [UInt8(size >> 24), UInt8((size >> 16) & 0xFF), UInt8((size >> 8) & 0xFF), UInt8(size & 0xFF)]
            + Array(type.utf8) + payload
    }

    /// `ftyp` + `moov/trak/mdia/minf/stbl/stsd/ec-3/dec3`, the shape `movenc` writes.
    private static func initSegment(dec3 payload: [UInt8]) -> Data {
        let entry = box("ec-3", Array(repeating: 0, count: 28) + box("dec3", payload))
        let stsd = box("stsd", [0, 0, 0, 0, 0, 0, 0, 1] + entry)
        let moov = box("moov", box("trak", box("mdia", box("minf", box("stbl", stsd)))))
        return Data(box("ftyp", Array("iso5".utf8)) + moov)
    }

    /// Every box on the path to `dec3` still parses — sizes were kept honest.
    private static func declaredDEC3(in data: Data) throws -> EAC3Configuration {
        let payload = try #require(EAC3Configuration.dec3Payload(in: data))
        return try #require(EAC3Configuration.parse(dec3: payload))
    }

    @Test("stripping removes the JOC extension and leaves a readable 5.1 core")
    func stripRemovesJOC() throws {
        let declared = Self.initSegment(dec3: Self.dec3(joc: 16))
        #expect(try Self.declaredDEC3(in: declared).declaresAtmos)
        let core = try #require(EAC3Configuration.strippingAtmos(initSegment: declared))
        #expect(core.count == declared.count - 2)
        let config = try Self.declaredDEC3(in: core)
        #expect(config.declaresAtmos == false)
        #expect(config.channelCount == 6)
        #expect(config.dataRate == 768)
        // Exactly the box the muxer would have written without JOC.
        #expect(core == Self.initSegment(dec3: Self.dec3()))
    }

    @Test("patch then strip round-trips the muxer's plain dec3")
    func patchStripRoundTrip() throws {
        let plain = Self.initSegment(dec3: Self.dec3())
        let patched = try #require(EAC3Configuration.patch(initSegment: plain, atmosComplexityIndex: 12))
        #expect(EAC3Configuration.strippingAtmos(initSegment: patched) == plain)
    }

    @Test("stripping walks every substream, including chan_loc for dependents")
    func stripWalksAllSubstreams() throws {
        let layouts: [[Int]] = [[1], [0, 0], [0, 2]]
        for dependents in layouts {
            let declared = Self.initSegment(dec3: Self.dec3(dependents: dependents, joc: 16))
            let core = try #require(EAC3Configuration.strippingAtmos(initSegment: declared), "\(dependents)")
            #expect(core == Self.initSegment(dec3: Self.dec3(dependents: dependents)), "\(dependents)")
        }
    }

    @Test("nothing to strip: plain DD+, no dec3, or a truncated box")
    func stripRefusesWhatItCannotRead() {
        #expect(EAC3Configuration.strippingAtmos(initSegment: Self.initSegment(dec3: Self.dec3())) == nil)
        #expect(EAC3Configuration.strippingAtmos(initSegment: Data(Self.box("ftyp", Array("iso5".utf8)))) == nil)
        #expect(EAC3Configuration.strippingAtmos(initSegment: Self.initSegment(dec3: [0x30, 0x00])) == nil)
    }

    // MARK: - The served init, both output shapes

    @Test("served init: no JOC in the source means no probe and no patch")
    func servedInitWithoutJOC() {
        let plain = Self.initSegment(dec3: Self.dec3())
        let harness = Harness(core: [Self.audible], apple: [0])
        harness.feed(1)
        let served = SilentJOCProbe.servedInit(plain, atmosComplexityIndex: nil, probe: harness.probe, label: "test")
        #expect(served.bytes == plain && served.fellBackToCore == false)
        #expect(harness.coreBuilds == 0 && harness.appleBuilds == 0, "a non-JOC track is never decoded")
    }

    @Test("served init: JOC declared when AudioToolbox plays it, or when there is no probe")
    func servedInitKeepsJOC() throws {
        let plain = Self.initSegment(dec3: Self.dec3())
        let harness = Harness(core: [Self.audible], apple: [Self.audible])
        harness.feed(1)
        let served = SilentJOCProbe.servedInit(plain, atmosComplexityIndex: 16, probe: harness.probe, label: "test")
        #expect(served.fellBackToCore == false)
        #expect(try Self.declaredDEC3(in: served.bytes).atmosComplexityIndex == 16)

        let unprobed = SilentJOCProbe.servedInit(plain, atmosComplexityIndex: 16, probe: nil, label: "test")
        #expect(unprobed.fellBackToCore == false)
        #expect(try Self.declaredDEC3(in: unprobed.bytes).atmosComplexityIndex == 16)
    }

    @Test("served init: silent AudioToolbox serves the core, having tried the JOC dec3")
    func servedInitFallsBack() throws {
        let plain = Self.initSegment(dec3: Self.dec3())
        let n = Self.required
        let harness = Harness(core: Array(repeating: Self.audible, count: n), apple: Array(repeating: 0, count: n))
        harness.feed(n)
        let served = SilentJOCProbe.servedInit(plain, atmosComplexityIndex: 16, probe: harness.probe, label: "test")
        #expect(served.fellBackToCore)
        #expect(served.bytes == plain)
        #expect(try Self.declaredDEC3(in: served.bytes).declaresAtmos == false)
        // The cookie on trial was the JOC declaration, not the muxer's plain box.
        let cookie = try #require(harness.cookie)
        #expect(EAC3Configuration.parse(dec3: cookie)?.atmosComplexityIndex == 16)
    }

    @Test("served init: a silent intro serves JOC")
    func servedInitSilentIntroKeepsJOC() throws {
        let plain = Self.initSegment(dec3: Self.dec3())
        let harness = Harness(core: Array(repeating: 0, count: 50), apple: Array(repeating: 0, count: 50))
        harness.feed(50)
        let served = SilentJOCProbe.servedInit(plain, atmosComplexityIndex: 16, probe: harness.probe, label: "test")
        #expect(served.fellBackToCore == false)
        #expect(try Self.declaredDEC3(in: served.bytes).declaresAtmos)
    }

    // MARK: - The real reference decoder

    @Test("FFmpeg's eac3 decoder builds, and a non-frame is never audible")
    func ffmpegReferenceBuilds() throws {
        let decoder = try FFmpegEAC3PeakDecoder()
        let garbage: [UInt8] = [0x00, 0x01, 0x02, 0x03]
        let peak = try garbage.withUnsafeBufferPointer { try decoder.peak(of: $0) }
        // Garbage must never read as audible core; `nil` or 0 are both "no evidence".
        #expect((peak ?? 0) <= SilentJOCProbe.audibleThreshold)
        let empty: [UInt8] = []
        #expect(try empty.withUnsafeBufferPointer { try decoder.peak(of: $0) } == nil)
    }
}

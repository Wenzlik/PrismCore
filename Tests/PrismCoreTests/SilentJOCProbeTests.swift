import Testing
import Foundation
import Libavcodec
import Libavformat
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
        /// Packets handed out past the collected ones.
        var readAhead = 0
        var probe: SilentJOCProbe!

        init(
            core: [Float?], apple: [Float?], budget: Int = SilentJOCProbe.packetBudget,
            coreFails: Bool = false, appleFails: Bool = false, appleFailsAt: Int? = nil,
            ahead: Int = 0
        ) {
            self.core = ScriptedDecoder(core)
            self.apple = ScriptedDecoder(apple, failAt: appleFailsAt)
            probe = SilentJOCProbe(
                budget: budget,
                lookahead: { [unowned self] in
                    guard self.readAhead < ahead else { return nil }
                    self.readAhead += 1
                    return [0x0B, 0x77, 0xFF]
                },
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

    // MARK: - Silent intros longer than the head segment

    /// What a 2 s head segment hands the probe before the init is written.
    private static let head = 62
    /// Frames of 32 ms in `seconds`.
    private static func frames(_ seconds: Double) -> Int { Int(seconds / 0.032) }

    /// `seconds` of silence, then programme for as long as anyone reads.
    private static func intro(_ seconds: Double, then peak: Float) -> [Float?] {
        Array(repeating: 0, count: frames(seconds)) + Array(repeating: peak, count: 1000)
    }

    @Test("programme after a silent intro that AudioToolbox renders as silence falls back", arguments: [2.0, 5.0, 10.0, 15.0])
    func silentIntroThenSilentAppleFallsBack(seconds: Double) {
        let harness = Harness(
            core: Self.intro(seconds, then: Self.audible), apple: Array(repeating: 0, count: 2000), ahead: 2000
        )
        harness.feed(Self.head)
        #expect(harness.probe.decide(cookie: Self.cookie) == .fallbackToCore)
        // Read exactly as far as the evidence, not to the cap.
        #expect(harness.readAhead == Self.frames(seconds) + Self.required - Self.head)
        #expect(harness.coreBuilds == 1 && harness.appleBuilds == 1, "one decoder pair across head and lookahead")
    }

    @Test("programme after a silent intro that AudioToolbox plays keeps JOC", arguments: [2.0, 5.0, 10.0, 15.0])
    func silentIntroThenAudibleAppleKeepsJOC(seconds: Double) {
        // AudioToolbox runs two packets behind the core.
        let apple: [Float?] = [nil, nil] + Self.intro(seconds, then: Self.audible)
        let harness = Harness(core: Self.intro(seconds, then: Self.audible), apple: apple, ahead: 2000)
        harness.feed(Self.head)
        #expect(harness.probe.decide(cookie: Self.cookie) == .keepJOC(.appleAudible))
        #expect(harness.readAhead == Self.frames(seconds) + 3 - Self.head)
    }

    @Test("a source silent past the cap stays inconclusive, and the cap holds")
    func silentSourceStopsAtTheCap() {
        let silence: [Float?] = Array(repeating: 0, count: 2000)
        let harness = Harness(core: silence, apple: silence, ahead: 2000)
        harness.feed(Self.head)
        #expect(harness.probe.decide(cookie: Self.cookie) == .keepJOC(.inconclusive))
        #expect(harness.readAhead == SilentJOCProbe.packetBudget - Self.head)
        #expect(harness.apple.calls == SilentJOCProbe.packetBudget)
        // Cached: the next cut neither reads nor decodes again.
        #expect(harness.probe.decide(cookie: Self.cookie) == .keepJOC(.inconclusive))
        #expect(harness.readAhead == SilentJOCProbe.packetBudget - Self.head)
        #expect(harness.appleBuilds == 1)
    }

    @Test("a source that ends (or runs out of budget) before the programme stays inconclusive")
    func lookaheadRunningDry() {
        let harness = Harness(
            core: Self.intro(5, then: Self.audible), apple: Array(repeating: 0, count: 2000), ahead: 20
        )
        harness.feed(Self.head)
        #expect(harness.probe.decide(cookie: Self.cookie) == .keepJOC(.inconclusive))
        #expect(harness.readAhead == 20)
    }

    @Test("a track the head segment settles reads nothing ahead", arguments: [Float(0), 0.25])
    func audibleHeadReadsNothingAhead(applePeak: Float) {
        let harness = Harness(
            core: Array(repeating: Self.audible, count: 2000), apple: Array(repeating: applePeak, count: 2000), ahead: 2000
        )
        harness.feed(Self.head)
        let expected: SilentJOCProbe.Verdict = applePeak == 0 ? .fallbackToCore : .keepJOC(.appleAudible)
        #expect(harness.probe.decide(cookie: Self.cookie) == expected)
        #expect(harness.readAhead == 0)
    }

    @Test("a decoder that cannot be built reads nothing ahead")
    func failedDecodersReadNothingAhead() {
        let cases: [(coreFails: Bool, reason: SilentJOCProbe.Reason)] = [(true, .coreFailed), (false, .appleFailed)]
        for (coreFails, reason) in cases {
            let harness = Harness(
                core: Self.intro(5, then: Self.audible), apple: Array(repeating: 0, count: 2000),
                coreFails: coreFails, appleFails: !coreFails, ahead: 2000
            )
            harness.feed(Self.head)
            #expect(harness.probe.decide(cookie: Self.cookie) == .keepJOC(reason))
            #expect(harness.readAhead == 0)
        }
    }

    @Test("AudioToolbox erroring in the lookahead keeps JOC and stops reading")
    func appleErrorInLookahead() {
        let harness = Harness(
            core: Self.intro(5, then: Self.audible), apple: Array(repeating: 0, count: 2000),
            appleFailsAt: Self.head + 10, ahead: 2000
        )
        harness.feed(Self.head)
        #expect(harness.probe.decide(cookie: Self.cookie) == .keepJOC(.appleFailed))
        #expect(harness.readAhead == 11)
    }

    @Test("a programme AudioToolbox never answers is not chased to the cap")
    func unansweredProgrammeStopsEarly() {
        // Audible from the start, no PCM ever: the head already is ~1 s of it.
        let audible = Harness(core: Array(repeating: Self.audible, count: 2000), apple: [], ahead: 2000)
        audible.feed(Self.head)
        #expect(audible.probe.decide(cookie: Self.cookie) == .keepJOC(.inconclusive))
        #expect(audible.readAhead == 0)

        let afterIntro = Harness(core: Self.intro(5, then: Self.audible), apple: [], ahead: 2000)
        afterIntro.feed(Self.head)
        #expect(afterIntro.probe.decide(cookie: Self.cookie) == .keepJOC(.inconclusive))
        #expect(afterIntro.readAhead == Self.frames(5) + SilentJOCProbe.unansweredAudibleFrames - Self.head)
    }

    @Test("a slow fade-in AudioToolbox plays a few dB quieter is not its silence")
    func quietAppleDuringFadeInIsNotSilence() {
        // The core sits just over the audible line while AudioToolbox, alive
        // but attenuated, is just under it; then the programme gets loud.
        let fade = 20
        let threshold = SilentJOCProbe.audibleThreshold
        let core = Self.intro(5, then: threshold * 1.2)
        let apple: [Float?] = Array(repeating: 0, count: Self.frames(5))
            + Array(repeating: threshold * 0.7, count: fade) + Array(repeating: Self.audible, count: 1000)
        let harness = Harness(core: core, apple: apple, ahead: 2000)
        harness.feed(Self.head)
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

    @Test("served init: a silent intro over a broken JOC decode serves the core")
    func servedInitFallsBackAfterSilentIntro() throws {
        let plain = Self.initSegment(dec3: Self.dec3())
        let harness = Harness(
            core: Self.intro(5, then: Self.audible), apple: Array(repeating: 0, count: 2000), ahead: 2000
        )
        harness.feed(Self.head)
        let served = SilentJOCProbe.servedInit(plain, atmosComplexityIndex: 16, probe: harness.probe, label: "test")
        #expect(served.fellBackToCore)
        #expect(served.bytes == plain)
    }

    // MARK: - PacketLookahead: held packets reach the copy loop unchanged

    /// What identifies a packet, payload included.
    private struct Seen: Equatable {
        let stream: Int32
        let pts: Int64
        let dts: Int64
        let flags: Int32
        let payload: [UInt8]
    }

    /// hevc_eac3.mkv: video on 0, E-AC-3 on 1.
    private static let audioStream = 1

    private func withFixture(_ body: (UnsafeMutablePointer<AVFormatContext>) throws -> Void) throws {
        let url = try #require(
            Bundle.module.url(forResource: "Fixtures/hevc_eac3.mkv", withExtension: nil)
                ?? Bundle.module.url(forResource: "hevc_eac3.mkv", withExtension: nil, subdirectory: "Fixtures")
        )
        var input: UnsafeMutablePointer<AVFormatContext>?
        try FFmpegError.check(avformat_open_input(&input, url.path, nil, nil), "avformat_open_input")
        defer { avformat_close_input(&input) }
        let context = try #require(input)
        try FFmpegError.check(avformat_find_stream_info(context, nil), "avformat_find_stream_info")
        try body(context)
    }

    /// Up to `limit` packets as the copy loop would take them, and the result
    /// code that ended the run, if one did.
    ///
    /// Call it outside `#expect`: a closure is inferred `throws` before macros
    /// expand, so a `try` found only inside one does not compile.
    private func take(
        _ lookahead: PacketLookahead, _ input: UnsafeMutablePointer<AVFormatContext>, limit: Int = .max
    ) throws -> (packets: [Seen], end: Int32?) {
        var owned = av_packet_alloc()
        defer { av_packet_free(&owned) }
        let packet = try #require(owned)
        var seen: [Seen] = []
        while seen.count < limit {
            let read = lookahead.read(from: input, into: packet)
            guard read.result >= 0 else { return (seen, read.result) }
            seen.append(Seen(
                stream: packet.pointee.stream_index, pts: packet.pointee.pts, dts: packet.pointee.dts,
                flags: packet.pointee.flags,
                payload: Array(UnsafeBufferPointer(start: packet.pointee.data, count: Int(packet.pointee.size)))
            ))
            av_packet_unref(packet)
        }
        return (seen, nil)
    }

    private func plainRead() throws -> [Seen] {
        var all: [Seen] = []
        try withFixture { input in
            let run = try take(PacketLookahead(), input)
            #expect(run.end == swift_AVERROR_EOF())
            all = run.packets
        }
        try #require(all.count > 100)
        return all
    }

    @Test("looking ahead neither loses, repeats nor reorders a packet, and EOF arrives in its place")
    func lookaheadPreservesTheStream() throws {
        let plain = try plainRead()
        try withFixture { input in
            let lookahead = PacketLookahead()
            let head = try take(lookahead, input, limit: 20).packets
            var cursor = 0
            var ahead: [[UInt8]] = []
            while let payload = lookahead.nextPayload(ofStream: Self.audioStream, cursor: &cursor, from: input) {
                ahead.append(payload)
            }
            let later = Array(plain.dropFirst(20))
            #expect(ahead == later.filter { $0.stream == 1 }.map(\.payload))
            // A second track's probe walks the same held packets, read once.
            var other = 0
            let firstVideo = lookahead.nextPayload(ofStream: 0, cursor: &other, from: input)
            #expect(firstVideo == later.first(where: { $0.stream == 0 })?.payload)
            let rest = try take(lookahead, input)
            #expect(head + rest.packets == plain)
            #expect(rest.end == swift_AVERROR_EOF())
        }
    }

    @Test("every budget, and a cancel, stops the reading without costing a packet")
    func lookaheadBudgets() throws {
        let plain = try plainRead()
        let stopped: [PacketLookahead] = [
            PacketLookahead(byteBudget: 0), PacketLookahead(packetBudget: 0),
            PacketLookahead(timeBudget: .zero), PacketLookahead(isCancelled: { true }),
        ]
        for lookahead in stopped {
            try withFixture { input in
                var cursor = 0
                #expect(lookahead.nextPayload(ofStream: Self.audioStream, cursor: &cursor, from: input) == nil)
                let rest = try take(lookahead, input).packets
                #expect(rest == plain)
            }
        }
        try withFixture { input in
            // Asks for a stream that does not exist, so only the budget ends it.
            let lookahead = PacketLookahead(packetBudget: 10)
            var cursor = 0
            #expect(lookahead.nextPayload(ofStream: 99, cursor: &cursor, from: input) == nil)
            #expect(cursor == 10)
            let rest = try take(lookahead, input).packets
            #expect(rest == plain)
        }
    }

    @Test("a seek after discard reads from the target, even once the lookahead met EOF")
    func discardBeforeSeek() throws {
        let plain = try plainRead()
        try withFixture { input in
            let lookahead = PacketLookahead()
            var cursor = 0
            while lookahead.nextPayload(ofStream: Self.audioStream, cursor: &cursor, from: input) != nil {}
            lookahead.discard()
            try FFmpegError.check(av_seek_frame(input, -1, 0, AVSEEK_FLAG_BACKWARD), "av_seek_frame")
            var again = 0
            let first = lookahead.nextPayload(ofStream: Self.audioStream, cursor: &again, from: input)
            #expect(first == plain.first(where: { $0.stream == 1 })?.payload)
            // Payloads only: libavformat derives the first DTS afresh after a seek.
            #expect(try take(lookahead, input).packets.map(\.payload) == plain.map(\.payload))
        }
    }

    // MARK: - PacketLookahead: past what memory may hold

    @Test("payloads past the memory budget go to disk and come back unchanged", arguments: [0, 4096])
    func lookaheadSpills(memoryBudget: Int) throws {
        let plain = try plainRead()
        let largest = try #require(plain.map(\.payload.count).max())
        try withFixture { input in
            let lookahead = PacketLookahead(memoryBudget: memoryBudget)
            let head = try take(lookahead, input, limit: 20).packets
            let later = Array(plain.dropFirst(20))
            // Twice: a second track's probe reads the same spilled packets.
            for _ in 0..<2 {
                var cursor = 0
                var ahead: [[UInt8]] = []
                while let payload = lookahead.nextPayload(ofStream: Self.audioStream, cursor: &cursor, from: input) {
                    ahead.append(payload)
                }
                #expect(ahead == later.filter { $0.stream == 1 }.map(\.payload))
            }
            #expect(lookahead.residentBytes < memoryBudget + largest)
            let rest = try take(lookahead, input)
            #expect(head + rest.packets == plain)
            #expect(rest.end == swift_AVERROR_EOF())
            #expect(lookahead.residentBytes == 0)
        }
    }

    @Test("a disk that takes nothing ends the lookahead at the memory budget, without costing a packet")
    func lookaheadWithoutDisk() throws {
        let plain = try plainRead()
        let largest = try #require(plain.map(\.payload.count).max())
        try withFixture { input in
            let lookahead = PacketLookahead(
                memoryBudget: 4096, spillDirectory: URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)")
            )
            var cursor = 0
            while lookahead.nextPayload(ofStream: Self.audioStream, cursor: &cursor, from: input) != nil {}
            #expect(cursor < plain.count)
            // The packet that found the disk missing is kept on top.
            #expect(lookahead.residentBytes < 4096 + 2 * largest)
            let rest = try take(lookahead, input).packets
            #expect(rest == plain)
        }
    }

    /// The peak a packet of `writeRemux`'s audio stands for: its first byte.
    private final class FirstByteDecoder: SilentJOCProbe.PeakDecoder {
        func peak(of packet: UnsafeBufferPointer<UInt8>) throws -> Float? {
            packet.first.map { Float($0) / 255 }
        }
    }

    /// A Matroska file of 32 ms clusters, each one constant-bitrate video block
    /// on stream 0 and one audio block on stream 1: zeros for `silence` seconds,
    /// then 2 s of 0x40. The codecs are ones libavformat hands through unparsed;
    /// `FirstByteDecoder` stands in for both E-AC-3 decoders.
    private static func writeRemux(to url: URL, megabitsPerSecond: Int, silence: Double) throws {
        func element(_ id: [UInt8], _ parts: Data...) -> Data {
            let count = parts.reduce(0) { $0 + $1.count }
            var bytes = Data(id)
            bytes.append(0x01)   // the length follows in 7 bytes
            for shift in stride(from: 48, through: 0, by: -8) { bytes.append(UInt8(truncatingIfNeeded: count >> shift)) }
            for part in parts { bytes.append(part) }
            return bytes
        }
        func number(_ id: [UInt8], _ value: Int) -> Data {
            var body = Data()
            for shift in stride(from: 24, through: 0, by: -8) { body.append(UInt8(truncatingIfNeeded: value >> shift)) }
            return element(id, body)
        }
        func text(_ id: [UInt8], _ value: String) -> Data { element(id, Data(value.utf8)) }
        /// A keyframe SimpleBlock at its cluster's own timestamp.
        func block(track: UInt8, _ byte: UInt8, count: Int) -> Data {
            element([0xA3], Data([0x80 | track, 0, 0, 0x80]), Data(repeating: byte, count: count))
        }

        let video = element(
            [0xAE], number([0xD7], 1), number([0x73, 0xC5], 1), number([0x83], 1), text([0x86], "V_UNCOMPRESSED"),
            element([0xE0], number([0xB0], 3840), number([0xBA], 2160))
        )
        let audio = element(
            [0xAE], number([0xD7], 2), number([0x73, 0xC5], 2), number([0x83], 2), text([0x86], "A_PCM/INT/LIT"),
            element([0xE1], number([0x9F], 1), number([0x62, 0x64], 16))
        )
        var header = element(
            [0x1A, 0x45, 0xDF, 0xA3], text([0x42, 0x82], "matroska"), number([0x42, 0x87], 4), number([0x42, 0x85], 2)
        )
        // A segment of unknown length: it runs to the end of the file.
        header.append(Data([0x18, 0x53, 0x80, 0x67, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]))
        header.append(element([0x15, 0x49, 0xA9, 0x66], number([0x2A, 0xD7, 0xB1], 1_000_000)))
        header.append(element([0x16, 0x54, 0xAE, 0x6B], video, audio))

        try header.write(to: url)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.seekToEnd()
        let silent = frames(silence)
        let videoBytes = megabitsPerSecond * 4000   // 32 ms of it
        for index in 0..<(silent + frames(2)) {
            try autoreleasepool {
                let cluster = element(
                    [0x1F, 0x43, 0xB6, 0x75], number([0xE7], index * 32),
                    block(track: 1, UInt8(truncatingIfNeeded: index), count: videoBytes),
                    block(track: 2, index < silent ? 0 : 0x40, count: 64)
                )
                try file.write(contentsOf: cluster)
            }
        }
    }

    /// The scripted tests above hand the probe packets from nowhere; here they
    /// come through the real lookahead at its production byte budgets. With 64 MiB
    /// for everything, video included, it stopped ~9 s in, still in the silence,
    /// and the film played mute to its end.
    @Test("a silent intro under full-bitrate UHD video is seen past", arguments: [(60, 12.0), (80, 15.0)])
    func silentIntroUnderFullBitrateVideo(megabitsPerSecond: Int, seconds: Double) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lookahead-\(UUID().uuidString).mkv")
        defer { try? FileManager.default.removeItem(at: url) }
        try Self.writeRemux(to: url, megabitsPerSecond: megabitsPerSecond, silence: seconds)

        var opened: UnsafeMutablePointer<AVFormatContext>?
        try FFmpegError.check(avformat_open_input(&opened, url.path, nil, nil), "avformat_open_input")
        defer { avformat_close_input(&opened) }
        let input = try #require(opened)
        var owned = av_packet_alloc()
        defer { av_packet_free(&owned) }
        let packet = try #require(owned)

        // Bytes are what is on trial, so a slow test machine must not end it.
        let lookahead = PacketLookahead(timeBudget: .seconds(120))
        var cursor = 0
        let probe = SilentJOCProbe(
            lookahead: { lookahead.nextPayload(ofStream: 1, cursor: &cursor, from: input) },
            makeCore: { FirstByteDecoder() },
            makeApple: { _ in ScriptedDecoder(Array(repeating: 0, count: 2000)) }
        )

        /// The copy loop's next packet is the file's `index`th, payload intact.
        func isNext(_ index: Int) -> Bool {
            guard lookahead.read(from: input, into: packet).result >= 0 else { return false }
            defer { av_packet_unref(packet) }
            let frame = index / 2
            let isVideo = index % 2 == 0
            let sound: UInt8 = frame < Self.frames(seconds) ? 0 : 0x40
            let byte = isVideo ? UInt8(truncatingIfNeeded: frame) : sound
            let count = isVideo ? megabitsPerSecond * 4000 : 64
            let expected = [UInt8](repeating: byte, count: count)
            let payload = UnsafeBufferPointer(start: packet.pointee.data, count: Int(packet.pointee.size))
            if !isVideo { probe.collect(payload) }
            return Int(packet.pointee.stream_index) == index % 2 && packet.pointee.pts == Int64(frame * 32)
                && payload.count == count && memcmp(payload.baseAddress, expected, count) == 0
        }

        let total = 2 * (Self.frames(seconds) + Self.frames(2))
        let head = 2 * Self.head
        let headIntact = (0..<head).allSatisfy(isNext)
        #expect(headIntact)
        #expect(probe.decide(cookie: Self.cookie) == .fallbackToCore)
        // Everything read ahead still reaches the copy loop, in its place.
        let restIntact = (head..<total).allSatisfy(isNext)
        #expect(restIntact)
        #expect(lookahead.read(from: input, into: packet).result < 0, "nothing past the last packet")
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

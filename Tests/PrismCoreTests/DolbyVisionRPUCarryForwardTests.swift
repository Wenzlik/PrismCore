import Testing
@testable import PrismCore

// Synthetic access units: no fixture has a Dolby Vision stream with missing
// RPUs, and only the framing matters here — the carry never parses an RPU.

/// One NAL: a two-byte header for `type` on layer 0, then `payload`.
private func nal(_ type: UInt8, _ payload: [UInt8]) -> [UInt8] {
    [type << 1, 0x01] + payload
}

/// Length-prefix each NAL with `lengthSize` big-endian bytes.
private func accessUnit(_ nals: [[UInt8]], lengthSize: Int = 4) -> [UInt8] {
    var bytes: [UInt8] = []
    for unit in nals {
        for shift in stride(from: (lengthSize - 1) * 8, through: 0, by: -8) {
            bytes.append(UInt8((unit.count >> shift) & 0xFF))
        }
        bytes += unit
    }
    return bytes
}

/// Start-code each NAL, the MPEG-TS shape: four-byte codes by default, the
/// three-byte form where `short` says so.
private func annexB(_ nals: [[UInt8]], short: Set<Int> = []) -> [UInt8] {
    var bytes: [UInt8] = []
    for (index, unit) in nals.enumerated() {
        let startCode: [UInt8] = short.contains(index) ? [0x00, 0x00, 0x01] : [0x00, 0x00, 0x00, 0x01]
        bytes += startCode + unit
    }
    return bytes
}

private let idr: UInt8 = 19       // IDR_W_RADL
private let cra: UInt8 = 21

private func dv(profile: UInt8, rpu: Bool = true) -> DolbyVisionConfiguration {
    DolbyVisionConfiguration(
        versionMajor: 1, versionMinor: 0, profile: profile, level: 6,
        rpuPresent: rpu, enhancementLayerPresent: false, baseLayerPresent: true,
        baseLayerSignalCompatibilityID: profile == 5 ? 0 : 1
    )
}

@Suite("Dolby Vision RPU carry-forward")
struct DolbyVisionRPUCarryForwardTests {

    let rpuA = nal(62, [0x19, 0x08, 0xAA, 0xBB, 0xCC, 0x80])
    let rpuB = nal(62, [0x19, 0x08, 0x11, 0x22, 0x80])
    let slice = nal(1, [0x55, 0x66, 0x77])

    @Test func accessUnitWithRPUPassesUnchanged() throws {
        let carry = try #require(DolbyVisionRPUCarryForward(framing: .lengthPrefixed(4)))
        #expect(carry.process(packet: accessUnit([slice, rpuA])) == nil)
        #expect(carry.carriedRPUs == 0)
    }

    @Test func missingRPUGetsTheLastOneAppended() throws {
        let carry = try #require(DolbyVisionRPUCarryForward(framing: .lengthPrefixed(4)))
        _ = carry.process(packet: accessUnit([slice, rpuA]))
        let bare = accessUnit([slice])
        #expect(carry.process(packet: bare) == accessUnit([slice, rpuA]))
        #expect(carry.process(packet: bare) == accessUnit([slice, rpuA]))
        #expect(carry.carriedRPUs == 2)
    }

    @Test func twoByteLengthPrefix() throws {
        let carry = try #require(DolbyVisionRPUCarryForward(framing: .lengthPrefixed(2)))
        _ = carry.process(packet: accessUnit([slice, rpuA], lengthSize: 2))
        #expect(carry.process(packet: accessUnit([slice], lengthSize: 2)) == accessUnit([slice, rpuA], lengthSize: 2))
    }

    @Test func nothingIsCarriedBeforeTheFirstRPU() throws {
        let carry = try #require(DolbyVisionRPUCarryForward(framing: .lengthPrefixed(4)))
        #expect(carry.process(packet: accessUnit([slice])) == nil)
        #expect(carry.carriedRPUs == 0)
    }

    @Test func resetForgetsTheRPU() throws {
        let carry = try #require(DolbyVisionRPUCarryForward(framing: .lengthPrefixed(4)))
        _ = carry.process(packet: accessUnit([slice, rpuA]))
        carry.reset()
        #expect(carry.process(packet: accessUnit([slice])) == nil)
    }

    @Test func irapWithoutRPUEndsTheCarry() throws {
        let carry = try #require(DolbyVisionRPUCarryForward(framing: .lengthPrefixed(4)))
        for irap in [idr, cra] {
            _ = carry.process(packet: accessUnit([slice, rpuA]))
            #expect(carry.process(packet: accessUnit([nal(irap, [0x01, 0x02])])) == nil)
            #expect(carry.process(packet: accessUnit([slice])) == nil)
        }
        #expect(carry.carriedRPUs == 0)
    }

    @Test func irapWithRPUIsRemembered() throws {
        let carry = try #require(DolbyVisionRPUCarryForward(framing: .lengthPrefixed(4)))
        let keyframe = nal(idr, [0x01, 0x02])
        #expect(carry.process(packet: accessUnit([keyframe, rpuA])) == nil)
        #expect(carry.process(packet: accessUnit([slice])) == accessUnit([slice, rpuA]))
    }

    @Test func newRPUReplacesTheRemembered() throws {
        let carry = try #require(DolbyVisionRPUCarryForward(framing: .lengthPrefixed(4)))
        _ = carry.process(packet: accessUnit([slice, rpuA]))
        _ = carry.process(packet: accessUnit([slice]))
        #expect(carry.process(packet: accessUnit([slice, rpuB])) == nil)
        #expect(carry.process(packet: accessUnit([slice])) == accessUnit([slice, rpuB]))
        #expect(carry.carriedRPUs == 2)
    }

    @Test func unframedPacketIsLeftAlone() throws {
        let carry = try #require(DolbyVisionRPUCarryForward(framing: .lengthPrefixed(4)))
        _ = carry.process(packet: accessUnit([slice, rpuA]))
        #expect(carry.process(packet: [0x00, 0x00, 0x00, 0x09, 0x02]) == nil)
        // and the RPU is still in force
        #expect(carry.process(packet: accessUnit([slice])) == accessUnit([slice, rpuA]))
    }

    @Test func annexBMissingRPUGetsTheLastOneWithAStartCode() throws {
        // What the session builds for an MPEG-TS Profile 8: no `hvcC`, so no
        // prefix width.
        let carry = try #require(DolbyVisionRPUCarryForward.forSession(
            declared: dv(profile: 8), stripsRecord: false, isHEVC: true, lengthSize: nil
        ))
        #expect(carry.process(packet: annexB([slice, rpuA], short: [1])) == nil)
        #expect(carry.process(packet: annexB([slice])) == annexB([slice, rpuA]))
        // `trailing_zero_8bits` after the last unit stay where they were, and
        // the appended RPU follows them.
        #expect(carry.process(packet: annexB([slice]) + [0x00, 0x00]) == annexB([slice]) + [0x00, 0x00] + annexB([rpuA]))
        #expect(carry.carriedRPUs == 2)
    }

    @Test func annexBRPUIsRememberedWithoutTrailingZeros() throws {
        let carry = try #require(DolbyVisionRPUCarryForward(framing: .annexB))
        // The RPU is the last unit, followed by zeros that are not part of it.
        _ = carry.process(packet: annexB([slice, rpuA]) + [0x00, 0x00, 0x00])
        #expect(carry.process(packet: annexB([slice])) == annexB([slice, rpuA]))
    }

    @Test func annexBIRAPWithoutRPUEndsTheCarry() throws {
        let carry = try #require(DolbyVisionRPUCarryForward(framing: .annexB))
        _ = carry.process(packet: annexB([slice, rpuA]))
        #expect(carry.process(packet: annexB([nal(cra, [0x01, 0x02])])) == nil)
        #expect(carry.process(packet: annexB([slice])) == nil)
    }

    @Test func annexBRefusesALengthPrefixedPacket() throws {
        // A length-prefixed packet reaching the Annex-B walk (an `hvcC` that
        // failed to parse) must not get a start code spliced into it.
        let carry = try #require(DolbyVisionRPUCarryForward(framing: .annexB))
        _ = carry.process(packet: annexB([slice, rpuA]))
        #expect(carry.process(packet: accessUnit([slice])) == nil)
        // A start code followed by an invalid header (temporal id 0) too.
        #expect(carry.process(packet: [0x00, 0x00, 0x01, 0x02, 0x00, 0x55]) == nil)
        #expect(carry.carriedRPUs == 0)
    }

    @Test func annexBRefusesADanglingStartCode() throws {
        // A start code with no unit behind it: appending after it would read
        // back as an empty NAL, not as the RPU.
        let carry = try #require(DolbyVisionRPUCarryForward(framing: .annexB))
        _ = carry.process(packet: annexB([slice, rpuA]))
        #expect(carry.process(packet: annexB([slice]) + [0x00, 0x00, 0x01]) == nil)
        #expect(carry.process(packet: annexB([slice]) + [0x00, 0x00, 0x00, 0x01]) == nil)
        #expect(carry.process(packet: [0x00, 0x00, 0x00, 0x01]) == nil)
        #expect(carry.carriedRPUs == 0)
        // and the RPU is still in force
        #expect(carry.process(packet: annexB([slice])) == annexB([slice, rpuA]))
    }

    @Test func runsOnlyWhereTheDecoderRunsDolbyVision() {
        // Dolby Vision declared and its record served: 8.1, 8.4, 5, converted 7.
        #expect(DolbyVisionRPUCarryForward.forSession(declared: dv(profile: 8), stripsRecord: false, isHEVC: true, lengthSize: 4) != nil)
        #expect(DolbyVisionRPUCarryForward.forSession(declared: dv(profile: 5), stripsRecord: false, isHEVC: true, lengthSize: 4) != nil)
        // No prefix width is MPEG-TS: Annex-B, carried all the same.
        #expect(DolbyVisionRPUCarryForward.forSession(declared: dv(profile: 8), stripsRecord: false, isHEVC: true, lengthSize: nil) != nil)
        // Plain HEVC, a base layer presented alone (declared nil), a stripped
        // record, a stream without RPUs, a non-HEVC carriage.
        #expect(DolbyVisionRPUCarryForward.forSession(declared: nil, stripsRecord: false, isHEVC: true, lengthSize: 4) == nil)
        #expect(DolbyVisionRPUCarryForward.forSession(declared: dv(profile: 8), stripsRecord: true, isHEVC: true, lengthSize: 4) == nil)
        #expect(DolbyVisionRPUCarryForward.forSession(declared: dv(profile: 8, rpu: false), stripsRecord: false, isHEVC: true, lengthSize: 4) == nil)
        #expect(DolbyVisionRPUCarryForward.forSession(declared: dv(profile: 8), stripsRecord: false, isHEVC: false, lengthSize: 4) == nil)
    }
}

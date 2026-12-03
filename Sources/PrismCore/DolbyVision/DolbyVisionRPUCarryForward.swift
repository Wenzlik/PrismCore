import Foundation

/// Gives a Dolby Vision access unit that arrived WITHOUT an RPU a copy of the
/// last RPU the stream carried.
///
/// Some UHD Blu-ray remuxes carry the RPU (NAL type 62) on only part of their
/// pictures. Apple's Dolby Vision decoder does not reuse the previous frame's
/// metadata the way a display chain would: it discards an access unit that has
/// none — and with it every picture that references that one. The measured
/// symptom was a native-path session producing 28 frames in 30 s instead of
/// ~700, which plays as about one frame per second.
///
/// The repair is the one a decoder that tolerates the gap would do implicitly:
/// the last RPU stays in force until the stream sends the next one. It is kept
/// as it went OUT — after any P7 → 8.1 conversion and peak alignment — so a
/// carried copy is never converted or aligned twice.
///
/// Deliberately conservative about where it stops:
/// - nothing is carried before the stream's first RPU (there is nothing true to
///   carry);
/// - an IRAP picture (BLA / IDR / CRA) without an RPU ends the carry: a random
///   access point is where a cut or a splice lands, and the previous shot's
///   tone mapping must not be painted over the next one;
/// - `reset()` forgets it, called wherever the demuxer jumps (a re-anchor, and
///   the re-open recovery that goes through it).
///
/// Profile 5 is included: its picture is IPT, and an access unit with no RPU
/// has no correct rendering at all — the previous RPU of the same coded video
/// sequence is the only metadata that can describe it, and the IRAP rule keeps
/// that inside one sequence.
///
/// Both carriages: length-prefixed (what the mov and matroska demuxers
/// deliver, prefix width from the `hvcC`) and Annex-B start codes (MPEG-TS,
/// which has no `hvcC`). A Profile 8 transport stream is served with its record
/// as readily as a Matroska one, so its decoder drops RPU-less access units
/// just the same; that the P7 converter needs an `hvcC` is no reason to leave
/// a native 8.1 TS broken.
final class DolbyVisionRPUCarryForward {

    /// HEVC `unspec62`, the NAL Dolby Vision carries its RPU in.
    private static let rpuNALType: UInt8 = 62

    /// `BLA_W_LP` ... `RSV_IRAP_VCL23`: every IRAP picture type.
    private static let irapNALTypes: ClosedRange<UInt8> = 16...23

    private let framing: HEVCNALUnits.Framing

    /// The last RPU NAL written out, header included, prefix / start code
    /// excluded.
    private var lastRPU: [UInt8]?

    /// Access units that went out with a carried RPU, over the whole session
    /// (resets included). Zero on a source that carries an RPU on every
    /// picture, which is every well-formed one.
    private(set) var carriedRPUs = 0

    /// `nil` for a prefix width no packet can be walked with.
    init?(framing: HEVCNALUnits.Framing) {
        if case .lengthPrefixed(let lengthSize) = framing, !(1...4).contains(lengthSize) { return nil }
        self.framing = framing
    }

    /// The carry for a session, or `nil` where it must not run.
    ///
    /// Only where the served sample entry carries the record, i.e. where the
    /// decoder actually runs Dolby Vision: that decoder is what drops an
    /// access unit missing its RPU. A base layer presented alone, a record
    /// stripped for the display, or a source with no Dolby Vision at all
    /// decodes as plain HEVC and ignores RPUs, so nothing is added there.
    /// `declared` is the converted 8.1 record for a P7 being converted, which
    /// is why the carry sees the converter's output.
    ///
    /// `isHEVC` has to come from the codec, not from a parsed `hvcC`: an
    /// MPEG-TS source has none, and keying on the record is what left Annex-B
    /// Profile 8 out. No prefix width therefore means Annex-B — the same rule
    /// `HEVCNALUnits.carriage` applies for the SEI readers.
    static func forSession(
        declared: DolbyVisionConfiguration?, stripsRecord: Bool, isHEVC: Bool, lengthSize: Int?
    ) -> DolbyVisionRPUCarryForward? {
        guard let declared, declared.rpuPresent, !stripsRecord, isHEVC else { return nil }
        return DolbyVisionRPUCarryForward(framing: lengthSize.map(HEVCNALUnits.Framing.lengthPrefixed) ?? .annexB)
    }

    /// Forget the remembered RPU — the demuxer jumped, so the next access
    /// unit is not the successor of the one it came from.
    func reset() {
        lastRPU = nil
    }

    /// Remember this access unit's RPU, or — when it has none and one is in
    /// force — write the access unit plus that RPU (appended last, where an RPU
    /// belongs) into the single buffer `allocate` returns. Returns `true` only
    /// then; an access unit that already has its RPU is never copied.
    ///
    /// A packet that does not frame is left alone and changes nothing: it
    /// cannot be judged, and a guess would splice into a broken bitstream.
    func process(
        packet bytes: UnsafeBufferPointer<UInt8>,
        into allocate: (Int) -> UnsafeMutablePointer<UInt8>?
    ) -> Bool {
        let units: [HEVCNALUnits.Unit]?
        let prefixSize: Int
        switch framing {
        case .lengthPrefixed(let lengthSize):
            units = HEVCNALUnits.units(in: bytes, lengthSize: lengthSize)
            prefixSize = lengthSize
        case .annexB:
            units = Self.annexBUnits(in: bytes)
            prefixSize = Self.startCode.count
        }
        guard let units else { return false }
        if let rpu = units.last(where: { $0.type == Self.rpuNALType }) {
            lastRPU = Array(rpu.bytes)
            return false
        }
        if units.contains(where: { Self.irapNALTypes.contains($0.type) }) {
            lastRPU = nil
            return false
        }
        // The RPU was framed at this same prefix width, so its length fits.
        guard let rpu = lastRPU, let source = bytes.baseAddress,
              let output = allocate(bytes.count + prefixSize + rpu.count)
        else { return false }
        output.update(from: source, count: bytes.count)
        var cursor = bytes.count
        switch framing {
        case .lengthPrefixed(let lengthSize):
            for shift in stride(from: (lengthSize - 1) * 8, through: 0, by: -8) {
                output[cursor] = UInt8((rpu.count >> shift) & 0xFF)
                cursor += 1
            }
        case .annexB:
            for byte in Self.startCode {
                output[cursor] = byte
                cursor += 1
            }
        }
        rpu.withUnsafeBufferPointer { (output + cursor).update(from: $0.baseAddress!, count: $0.count) }
        carriedRPUs += 1
        return true
    }

    /// The start code an appended RPU gets. The four-byte form, because a
    /// packet may end in `trailing_zero_8bits`, and `00 00 01` behind them
    /// would read the same anyway.
    private static let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]

    /// The units of an Annex-B packet, or `nil` when it does not look like
    /// one. Strict where `HEVCNALUnits.scan` is best-effort, for the reason
    /// `units(in:lengthSize:)` is: this walk decides a rewrite. A packet that
    /// does not open with a start code — a length-prefixed one whose `hvcC`
    /// failed to parse would land here — or holds a unit whose header is not
    /// a valid HEVC one (forbidden bit set, `nuh_temporal_id_plus1` zero) is
    /// refused, rather than getting a start-code RPU spliced into it.
    private static func annexBUnits(in bytes: UnsafeBufferPointer<UInt8>) -> [HEVCNALUnits.Unit]? {
        guard let base = bytes.baseAddress else { return nil }
        let count = bytes.count
        func startCodeLength(at index: Int) -> Int? {
            if index + 2 < count, base[index] == 0, base[index + 1] == 0, base[index + 2] == 1 { return 3 }
            if index + 3 < count, base[index] == 0, base[index + 1] == 0, base[index + 2] == 0,
               base[index + 3] == 1 { return 4 }
            return nil
        }
        guard let first = startCodeLength(at: 0) else { return nil }
        var units: [HEVCNALUnits.Unit] = []
        var unitStart = first
        while true {
            // The next `00 00 01`, or the end of the packet.
            var cursor = unitStart
            while cursor + 2 < count, !(base[cursor] == 0 && base[cursor + 1] == 0 && base[cursor + 2] == 1) {
                cursor += 1
            }
            let next = cursor + 2 < count ? cursor : count
            // A NAL never ends in a zero byte: trailing zeros are the leading
            // zero of a four-byte start code, or `trailing_zero_8bits`.
            var end = next
            while end > unitStart, base[end - 1] == 0 { end -= 1 }
            // The length check also refuses a start code with nothing behind
            // it — a packet that is only one, or ends in one. Skipping it
            // instead (as this walk once did; the `dovi-rpu-carry` fuzz
            // target's re-read invariant exposed it) put the appended RPU
            // behind a dangling start code, where the output reads back as an
            // empty NAL and no RPU at all.
            guard end - unitStart >= 2, base[unitStart] & 0x80 == 0, base[unitStart + 1] & 0x07 != 0
            else { return nil }
            units.append(HEVCNALUnits.Unit(
                type: (base[unitStart] >> 1) & 0x3F,
                layerID: ((base[unitStart] & 0x01) << 5) | (base[unitStart + 1] >> 3),
                bytes: UnsafeBufferPointer(start: base + unitStart, count: end - unitStart)
            ))
            guard next < count else { return units }
            unitStart = next + 3
        }
    }

    /// The array shape, for tests: the processed packet, or `nil` when it
    /// went out unchanged.
    func process(packet bytes: [UInt8]) -> [UInt8]? {
        var scratch: UnsafeMutablePointer<UInt8>?
        var size = 0
        defer { scratch?.deallocate() }
        let wrote = bytes.withUnsafeBufferPointer { buffer in
            process(packet: buffer) { requested in
                let allocation = UnsafeMutablePointer<UInt8>.allocate(capacity: requested)
                scratch = allocation
                size = requested
                return allocation
            }
        }
        guard wrote, let scratch else { return nil }
        return Array(UnsafeBufferPointer(start: scratch, count: size))
    }
}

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
/// Length-prefixed packets only (what the mov and matroska demuxers deliver);
/// the prefix width comes from the `hvcC`, like the converter's.
final class DolbyVisionRPUCarryForward {

    /// HEVC `unspec62`, the NAL Dolby Vision carries its RPU in.
    private static let rpuNALType: UInt8 = 62

    /// `BLA_W_LP` ... `RSV_IRAP_VCL23`: every IRAP picture type.
    private static let irapNALTypes: ClosedRange<UInt8> = 16...23

    private let lengthSize: Int

    /// The last RPU NAL written out, header included, prefix excluded.
    private var lastRPU: [UInt8]?

    /// Access units that went out with a carried RPU, over the whole session
    /// (resets included). Zero on a source that carries an RPU on every
    /// picture, which is every well-formed one.
    private(set) var carriedRPUs = 0

    /// `nil` without a prefix width: the packet cannot be walked.
    init?(lengthSize: Int?) {
        guard let lengthSize, (1...4).contains(lengthSize) else { return nil }
        self.lengthSize = lengthSize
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
    static func forSession(
        declared: DolbyVisionConfiguration?, stripsRecord: Bool, isHEVC: Bool, lengthSize: Int?
    ) -> DolbyVisionRPUCarryForward? {
        guard let declared, declared.rpuPresent, !stripsRecord, isHEVC else { return nil }
        return DolbyVisionRPUCarryForward(lengthSize: lengthSize)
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
        guard let units = HEVCNALUnits.units(in: bytes, lengthSize: lengthSize) else { return false }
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
              let output = allocate(bytes.count + lengthSize + rpu.count)
        else { return false }
        output.update(from: source, count: bytes.count)
        var cursor = bytes.count
        for shift in stride(from: (lengthSize - 1) * 8, through: 0, by: -8) {
            output[cursor] = UInt8((rpu.count >> shift) & 0xFF)
            cursor += 1
        }
        rpu.withUnsafeBufferPointer { (output + cursor).update(from: $0.baseAddress!, count: $0.count) }
        carriedRPUs += 1
        return true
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

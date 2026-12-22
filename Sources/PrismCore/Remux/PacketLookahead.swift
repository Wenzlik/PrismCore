import Foundation
import Libavcodec
import Libavformat

/// The copy loop's reads, with the option to look at packets before their turn.
///
/// Built for `SilentJOCProbe`: an init segment has to be decided at the first
/// cut, and a film that opens on silence has given the probe nothing to decide
/// from by then. The packets read ahead are **held, not dropped** — the copy
/// loop gets every one of them afterwards, in order, through `read`. So there
/// is no seek back and nothing to restore: it costs no Range request (behind a
/// host's range proxy a rewind waits for a whole forwarded bite), works on a
/// source that cannot seek at all, and reads no byte twice.
///
/// Every read of the source in the copy loop goes through here, or it would
/// overtake the packets still held. A seek makes them stale: `discard` first.
///
/// `timeBudget` is checked between reads and does not arm the context's
/// `ReadInterruptGuard`, unlike the scouts that run before the copy loop. Those
/// rewind afterwards; here an aborted read would lose the bytes under it
/// (Matroska resyncs to its next cluster) and leave a hole in the film. A read
/// that blocks is the one the copy loop would block on next, bounded by the
/// same transport timeouts, and `stop()` still aborts it through the guard.
///
/// Producer thread only.
final class PacketLookahead {

    /// Source bytes held at once — ~10 s of a 50 Mbit/s remux, and openings on
    /// silence (logos, black) run far below a film's average.
    static let byteBudget = 64 << 20
    /// Packets held at once, all streams: TrueHD alone is 1200 a second, and
    /// small packets cost more in bookkeeping than in bytes.
    static let packetBudget = 32_768
    /// Time spent reading ahead over the whole session. The player is waiting
    /// for its init meanwhile, inside `start()`'s 20 s.
    static let timeBudget: Duration = .seconds(5)

    /// One read as it came back, so a failure or the end of the source reaches
    /// the copy loop at its own place in the order, not when it was found.
    private struct Entry {
        var packet: UnsafeMutablePointer<AVPacket>?
        let result: Int32
        let ioError: Int32
    }

    private let byteBudget: Int
    private let packetBudget: Int
    private let timeBudget: Duration
    private let isCancelled: () -> Bool
    private var entries: [Entry] = []
    /// First entry the copy loop has not taken yet.
    private var head = 0
    private var heldBytes = 0
    private var spent: Duration = .zero
    /// The last read of the source failed or hit the end: nothing to look at
    /// past it until a seek.
    private var ended = false

    init(
        byteBudget: Int = PacketLookahead.byteBudget, packetBudget: Int = PacketLookahead.packetBudget,
        timeBudget: Duration = PacketLookahead.timeBudget, isCancelled: @escaping () -> Bool = { false }
    ) {
        self.byteBudget = byteBudget
        self.packetBudget = packetBudget
        self.timeBudget = timeBudget
        self.isCancelled = isCancelled
    }

    deinit { discard() }

    /// The next packet in source order: a held one, or a fresh `av_read_frame`.
    /// `packet` must be blank, as for `av_read_frame`. `ioError` is the
    /// context's latched I/O error as it stood after *that* read.
    func read(
        from input: UnsafeMutablePointer<AVFormatContext>, into packet: UnsafeMutablePointer<AVPacket>
    ) -> (result: Int32, ioError: Int32) {
        guard head < entries.count else { return readSource(input, into: packet) }
        var entry = entries[head]
        // Ours no longer: `discard` must not free it again.
        entries[head].packet = nil
        head += 1
        if head == entries.count {
            entries = []
            head = 0
        }
        if let held = entry.packet {
            heldBytes -= Int(held.pointee.size)
            av_packet_move_ref(packet, held)
            av_packet_free(&entry.packet)
        }
        return (entry.result, entry.ioError)
    }

    /// The payload of `stream`'s next packet the copy loop has not taken yet,
    /// reading ahead when the held ones run out. `nil` once a budget, the end
    /// of the source, a failed read or a cancel stops the lookahead.
    ///
    /// `cursor` counts held packets already looked at. Start it at 0 and do not
    /// call `read` in between: it is relative to the copy loop's position.
    func nextPayload(
        ofStream stream: Int, cursor: inout Int, from input: UnsafeMutablePointer<AVFormatContext>
    ) -> [UInt8]? {
        while true {
            while head + cursor < entries.count {
                let entry = entries[head + cursor]
                cursor += 1
                guard entry.ioError >= 0, let packet = entry.packet, Int(packet.pointee.stream_index) == stream,
                      let data = packet.pointee.data, packet.pointee.size > 0 else { continue }
                return Array(UnsafeBufferPointer(start: data, count: Int(packet.pointee.size)))
            }
            guard readAhead(input) else { return nil }
        }
    }

    /// Drop what is held. Before a seek or a re-open (the packets belong to the
    /// position being left) and at the end of the run.
    func discard() {
        for entry in entries {
            var packet = entry.packet
            av_packet_free(&packet)
        }
        entries = []
        head = 0
        heldBytes = 0
        ended = false
    }

    private func readAhead(_ input: UnsafeMutablePointer<AVFormatContext>) -> Bool {
        guard !ended, heldBytes < byteBudget, entries.count - head < packetBudget, spent < timeBudget,
              !isCancelled(), let packet = av_packet_alloc() else { return false }
        let started = ContinuousClock.now
        // Drained per packet, for the reason the copy loop's own read is.
        let read = autoreleasepool { readSource(input, into: packet) }
        spent += ContinuousClock.now - started
        var held: UnsafeMutablePointer<AVPacket>? = packet
        if read.result < 0 {
            av_packet_free(&held)
        } else {
            heldBytes += Int(packet.pointee.size)
        }
        entries.append(Entry(packet: held, result: read.result, ioError: read.ioError))
        return !ended
    }

    private func readSource(
        _ input: UnsafeMutablePointer<AVFormatContext>, into packet: UnsafeMutablePointer<AVPacket>
    ) -> (result: Int32, ioError: Int32) {
        let result = av_read_frame(input, packet)
        let ioError = input.pointee.pb?.pointee.error ?? 0
        ended = result < 0 || ioError < 0
        return (result, ioError)
    }
}

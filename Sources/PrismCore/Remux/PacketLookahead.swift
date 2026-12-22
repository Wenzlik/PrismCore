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
/// What is held stays in memory up to `memoryBudget`; past that the payloads go
/// to a temporary file (`SpillFile`). Silence is a property of the *audio*: a
/// studio logo over it runs at the film's full bitrate, 60 Mbit/s and more on a
/// UHD remux, so memory alone would either end the lookahead after ~9 s — film
/// mute to its end — or take the hundreds of megabytes that get a tvOS process
/// killed.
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

    /// Source bytes held at once, memory and disk together. Sized so that it is
    /// never what ends a silent-JOC probe: its whole window
    /// (`SilentJOCProbe.packetBudget`, 20.5 s) at 128 Mbit/s, the most a UHD
    /// Blu-ray may carry, is 313 MiB.
    static let byteBudget = 320 << 20
    /// The part of it kept in memory; payloads past it are spilled to disk.
    static let memoryBudget = 64 << 20
    /// Packets held at once, all streams: TrueHD alone is 1200 a second, and
    /// small packets cost more in bookkeeping than in bytes.
    static let packetBudget = 32_768
    /// Time spent reading ahead over the whole session. The player is waiting
    /// for its init meanwhile, inside `start()`'s 20 s. This, not the bitrate
    /// alone, is what a slow source runs into: 12 s of silence at 60 Mbit/s
    /// needs ~125 Mbit/s of throughput to be seen past.
    static let timeBudget: Duration = .seconds(5)

    /// One read as it came back, so a failure or the end of the source reaches
    /// the copy loop at its own place in the order, not when it was found.
    private struct Entry {
        /// Without its payload when `spilled` says where that is; timestamps,
        /// flags and side data always stay here.
        var packet: UnsafeMutablePointer<AVPacket>?
        let result: Int32
        let ioError: Int32
        var spilled: SpillFile.Extent?
    }

    private let byteBudget: Int
    private let memoryBudget: Int
    private let packetBudget: Int
    private let timeBudget: Duration
    private let spillDirectory: URL
    private let isCancelled: () -> Bool
    private var entries: [Entry] = []
    /// First entry the copy loop has not taken yet.
    private var head = 0
    private var heldBytes = 0
    /// The part of `heldBytes` in memory.
    private(set) var residentBytes = 0
    private var spill: SpillFile?
    /// The disk took no more (full, no such directory): memory is all there is.
    private var spillFailed = false
    private var spent: Duration = .zero
    /// The last read of the source failed or hit the end: nothing to look at
    /// past it until a seek.
    private var ended = false

    init(
        byteBudget: Int = PacketLookahead.byteBudget, memoryBudget: Int = PacketLookahead.memoryBudget,
        packetBudget: Int = PacketLookahead.packetBudget, timeBudget: Duration = PacketLookahead.timeBudget,
        spillDirectory: URL = FileManager.default.temporaryDirectory,
        isCancelled: @escaping () -> Bool = { false }
    ) {
        self.byteBudget = byteBudget
        self.memoryBudget = memoryBudget
        self.packetBudget = packetBudget
        self.timeBudget = timeBudget
        self.spillDirectory = spillDirectory
        self.isCancelled = isCancelled
    }

    deinit { discard() }

    /// The next packet in source order: a held one, or a fresh `av_read_frame`.
    /// `packet` must be blank, as for `av_read_frame`. `ioError` is the
    /// context's latched I/O error as it stood after *that* read.
    ///
    /// A spilled payload that cannot be read back is a failed read (`EIO`), never
    /// a skipped packet: a planned session then re-opens at this segment, where
    /// a silent skip would leave a hole in the film.
    func read(
        from input: UnsafeMutablePointer<AVFormatContext>, into packet: UnsafeMutablePointer<AVPacket>
    ) -> (result: Int32, ioError: Int32) {
        guard head < entries.count else { return readSource(input, into: packet) }
        var entry = entries[head]
        // Ours no longer: `discard` must not free it again.
        entries[head].packet = nil
        head += 1
        // At the end: the last entry's payload may still be in the file.
        defer {
            if head == entries.count {
                entries = []
                head = 0
                spill = nil
            }
        }
        guard let held = entry.packet else { return (entry.result, entry.ioError) }
        av_packet_move_ref(packet, held)
        av_packet_free(&entry.packet)
        guard let spilled = entry.spilled else {
            heldBytes -= Int(packet.pointee.size)
            residentBytes -= Int(packet.pointee.size)
            return (entry.result, entry.ioError)
        }
        heldBytes -= spilled.count
        // `spillOut` left it with no buffer and size 0, so this allocates (and
        // pads) exactly the payload.
        guard av_grow_packet(packet, Int32(spilled.count)) >= 0, let data = packet.pointee.data,
              let spill, spill.load(spilled, into: data) else {
            av_packet_unref(packet)
            return (swift_AVERROR(EIO), entry.ioError)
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
                guard entry.ioError >= 0, let packet = entry.packet,
                      Int(packet.pointee.stream_index) == stream else { continue }
                if let spilled = entry.spilled {
                    var payload = [UInt8](repeating: 0, count: spilled.count)
                    let loaded = payload.withUnsafeMutableBufferPointer { buffer in
                        buffer.baseAddress.map { spill?.load(spilled, into: $0) ?? false } ?? false
                    }
                    return loaded ? payload : nil
                }
                guard let data = packet.pointee.data, packet.pointee.size > 0 else { continue }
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
        residentBytes = 0
        spill = nil
        ended = false
    }

    private func readAhead(_ input: UnsafeMutablePointer<AVFormatContext>) -> Bool {
        guard !ended, heldBytes < byteBudget, !(spillFailed && residentBytes >= memoryBudget),
              entries.count - head < packetBudget, spent < timeBudget,
              !isCancelled(), let packet = av_packet_alloc() else { return false }
        let started = ContinuousClock.now
        // Drained per packet, for the reason the copy loop's own read is.
        let read = autoreleasepool { readSource(input, into: packet) }
        var held: UnsafeMutablePointer<AVPacket>? = packet
        var spilled: SpillFile.Extent?
        if read.result < 0 {
            av_packet_free(&held)
        } else {
            let size = Int(packet.pointee.size)
            heldBytes += size
            if residentBytes >= memoryBudget { spilled = spillOut(packet) }
            // One the disk refused stays in memory: it is read, so it is owed
            // to the copy loop.
            if spilled == nil { residentBytes += size }
        }
        // The disk's share included: the player waits for that too.
        spent += ContinuousClock.now - started
        entries.append(Entry(packet: held, result: read.result, ioError: read.ioError, spilled: spilled))
        return !ended
    }

    /// Move `packet`'s payload to the spill file, leaving everything else on it.
    /// `nil`, with the packet untouched, when there is nothing to move or the
    /// disk does not take it.
    private func spillOut(_ packet: UnsafeMutablePointer<AVPacket>) -> SpillFile.Extent? {
        guard !spillFailed, let data = packet.pointee.data, packet.pointee.size > 0 else { return nil }
        if spill == nil { spill = SpillFile(in: spillDirectory) }
        guard let range = spill?.append(data, count: Int(packet.pointee.size)) else {
            spillFailed = true
            PrismCoreLog.notice("packet lookahead: the disk took no more, with \(residentBytes >> 20) MiB in memory; reading no further ahead")
            return nil
        }
        av_buffer_unref(&packet.pointee.buf)
        packet.pointee.data = nil
        packet.pointee.size = 0
        return range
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

/// Append-only scratch space for payloads, gone with the object.
///
/// Unlinked as soon as it is open, so that no exit — a crash or a Jetsam kill
/// included — leaves hundreds of megabytes behind.
private final class SpillFile {

    struct Extent {
        let offset: Int
        let count: Int
    }

    private let descriptor: Int32
    // ponytail: space of packets already taken back is not reused; the file goes
    // once the copy loop catches up. Punch holes if that ever holds too much.
    private var end = 0

    init?(in directory: URL) {
        var path = Array(directory.appendingPathComponent("prismcore-lookahead.XXXXXX").path.utf8CString)
        descriptor = mkstemp(&path)
        guard descriptor >= 0 else { return nil }
        unlink(path)
    }

    deinit {
        if descriptor >= 0 { close(descriptor) }
    }

    /// `nil` when the disk did not take all of it.
    func append(_ bytes: UnsafePointer<UInt8>, count: Int) -> Extent? {
        var done = 0
        while done < count {
            let wrote = pwrite(descriptor, bytes + done, count - done, off_t(end + done))
            if wrote < 0, errno == EINTR { continue }
            guard wrote > 0 else { return nil }
            done += wrote
        }
        defer { end += count }
        return Extent(offset: end, count: count)
    }

    func load(_ range: Extent, into bytes: UnsafeMutablePointer<UInt8>) -> Bool {
        var done = 0
        while done < range.count {
            let got = pread(descriptor, bytes + done, range.count - done, off_t(range.offset + done))
            if got < 0, errno == EINTR { continue }
            guard got > 0 else { return false }
            done += got
        }
        return true
    }
}

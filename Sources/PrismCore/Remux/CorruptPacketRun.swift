import Foundation

/// The one place that decides what a decoder's refusal of a packet means: a
/// hole to play past, or the end of the decoder.
///
/// `AVERROR_INVALIDDATA` is libavcodec's verdict on the *packet* — a flipped
/// bit on a scratched rip, a block a demuxer cut short — and the decoder is
/// ready for the next one. It used to be thrown like every other code, so one
/// bad DTS frame an hour in ended the whole session. Every other code is a
/// verdict on the decoder or the machine (out of memory, a lost hardware
/// session) and still throws.
///
/// The run is bounded, because "skip and go on" has no end of its own on a
/// track the decoder can make nothing of: past `limit` refusals without one
/// decoded frame in between, the refusal is thrown after all.
struct CorruptPacketRun {
    /// Names the decoder in the log line.
    let label: String
    /// Refusals in a row that are still skipped.
    let limit: Int
    /// Everything refused so far, across seeks.
    private(set) var total = 0
    /// Refused since the last decoded frame.
    private(set) var consecutive = 0

    init(label: String, limit: Int) {
        self.label = label
        self.limit = limit
    }

    /// Returns when `code` is a refused packet the caller should skip; throws
    /// it as an `FFmpegError` when it is anything else, or one refusal too many.
    mutating func skip(_ code: Int32, _ operation: String) throws {
        let failure = FFmpegError(code: code, operation: operation)
        guard code == swift_AVERROR_INVALIDDATA() else { throw failure }
        total += 1
        consecutive += 1
        // The first one, then at every doubling: a track that is broken
        // throughout must not write a line per packet for the whole film.
        if total & (total - 1) == 0 {
            PrismCoreLog.notice("\(label): skipped a corrupt packet (\(total) so far, \(consecutive) in a row)")
        }
        if consecutive > limit {
            PrismCoreLog.notice("\(label): \(consecutive) corrupt packets in a row, giving up")
            throw failure
        }
    }

    /// A frame came out — or the read position moved (a seek), where the old
    /// run says nothing about the bytes to come.
    mutating func endRun() { consecutive = 0 }
}

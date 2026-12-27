import Foundation
import CoreMedia
import Libavformat
import Libavutil

/// One of the frame rates video is actually made at, as an exact rational.
///
/// Why rationals: 23.976 is 24000/1001, and 24 is 24. They differ by 0.1 %, which
/// a rounded float hides from nothing that counts frames — a 24 Hz panel playing
/// 23.976 drops a frame every 42 s, and a grid built on 23.976 for a 24 fps film
/// misses every frame.
struct StandardFrameRate: Sendable, Equatable {
    let numerator: Int64
    let denominator: Int64

    static let all: [StandardFrameRate] = [
        .init(24000, 1001), .init(24, 1), .init(25, 1), .init(30000, 1001),
        .init(30, 1), .init(50, 1), .init(60000, 1001), .init(60, 1),
    ]

    init(_ numerator: Int64, _ denominator: Int64) {
        self.numerator = numerator
        self.denominator = denominator
    }

    var value: Double { Double(numerator) / Double(denominator) }

    /// The smallest track timescale this grid uses, one in which a frame is a
    /// whole number of ticks: 24000/30000/60000 (1001 a frame) for the NTSC
    /// rates, and 90 kHz — what movenc gives an output video stream with no
    /// time base of its own, so these sources keep their timescale — for the
    /// integer ones. `FrameGrid` raises it to hold every source tick whole too.
    var timescale: Int32 { denominator == 1001 ? Int32(numerator) : 90_000 }

    /// Within this relative distance a rate is taken as the standard one, for
    /// the display criteria and the frame grid alike. Under half the
    /// 24 / 23.976 gap (1/1001 ≈ 1e-3), so a rounded or measured rate names one
    /// standard rate and never the wrong one.
    ///
    /// The grid used to want 1e-4. Containers that round the rate (23.98 is
    /// 1.7e-4 out, 23.97 2.5e-4) then got a 23.976 Hz panel and kept the 41/42 ms
    /// jitter. The grid does not need the narrower window: a frame that is not
    /// within half a source tick of it keeps its own time (`FrameGrid.timestamp`),
    /// so a stream that really runs at the rounded rate, or varies, is not forced
    /// onto it.
    static let displayTolerance = 4.5e-4

    /// The standard rate within `tolerance` (relative) of `rate`, if any.
    static func matching(_ rate: Double, tolerance: Double = displayTolerance) -> StandardFrameRate? {
        all.first { abs(rate - $0.value) <= tolerance * $0.value }
    }

    static func matching(num: Int32, den: Int32, tolerance: Double) -> StandardFrameRate? {
        guard num > 0, den > 0 else { return nil }
        return matching(Double(num) / Double(den), tolerance: tolerance)
    }

    /// Twice this rate — what a field-rate deinterlacer puts out — when that is
    /// a standard rate too. `nil` for 24, 23.976 and the rates already doubled.
    var doubled: StandardFrameRate? {
        Self.all.first { $0.numerator == 2 * numerator && $0.denominator == denominator }
    }

    /// The stream's standard rate, from `avg_frame_rate` (a Matroska track's
    /// DefaultDuration lands there) with `r_frame_rate` as the stand-in when the
    /// average is unset. `nil` for a non-standard or variable rate (an average
    /// that is no standard rate), and when the two name different standard
    /// rates (telecine flags, field rates): ambiguous is left alone. An
    /// `r_frame_rate` that is no standard rate at all is libavformat's
    /// time-base fallback (1000/1 for Matroska), not a second opinion.
    static func detect(
        average: AVRational, real: AVRational, tolerance: Double = displayTolerance
    ) -> StandardFrameRate? {
        let fromReal = matching(num: real.num, den: real.den, tolerance: tolerance)
        guard average.num > 0, average.den > 0 else { return fromReal }
        guard let fromAverage = matching(num: average.num, den: average.den, tolerance: tolerance)
        else { return nil }
        if let fromReal, fromReal != fromAverage { return nil }
        return fromAverage
    }

    /// The rate a field-rate deinterlacer puts out for this stream, or `nil`
    /// when that is no standard rate. Unlike `detect`, an `r_frame_rate` that
    /// names the field rate agrees with the average here: it is the same
    /// statement about an interlaced stream (25 frames, 50 fields).
    static func detectFieldRate(average: AVRational, real: AVRational) -> StandardFrameRate? {
        let fromReal = matching(num: real.num, den: real.den, tolerance: displayTolerance)
        let frameRate = average.num > 0 && average.den > 0
            ? matching(num: average.num, den: average.den, tolerance: displayTolerance)
            : fromReal
        guard let frameRate, let fieldRate = frameRate.doubled else { return nil }
        if let fromReal, fromReal != frameRate, fromReal != fieldRate { return nil }
        return fieldRate
    }

    /// The standard rate a run of packet timestamps was made at, for a stream
    /// whose container and codec state none.
    ///
    /// The mean over the run, not the median step: at millisecond resolution
    /// every step of both 24 and 23.976 is 41 or 42 ms, and only the length of
    /// the run tells them apart. The two ends are each rounded to a tick, so the
    /// mean is out by up to one tick over the whole run; while that leaves more
    /// than one standard rate possible the answer is `nil`, and the caller reads
    /// on (about 24 frames settle it at 90 kHz, up to 2 s in milliseconds).
    ///
    /// Timestamps arrive in decode order, so the newest few may still miss a
    /// B-frame between them: irregular steps are allowed at the end of the run
    /// only. Anywhere else they mean a variable rate, which is `nil`.
    ///
    /// The timestamps are the file's word, unchecked: a run whose span does not
    /// fit in 64 bits is `nil` too. Every difference taken below is within that
    /// span, so the one check keeps a corrupt timestamp from trapping the probe.
    static func measured(timestamps: [Int64], timeBase: AVRational) -> StandardFrameRate? {
        let minimumFrames = 24, reorderTail = 8
        guard timeBase.num > 0, timeBase.den > 0, timestamps.count >= minimumFrames else { return nil }
        let sorted = Set(timestamps).sorted()
        guard let first = sorted.first, let last = sorted.last,
              !last.subtractingReportingOverflow(first).overflow else { return nil }
        let steps = zip(sorted.dropFirst(), sorted).map { $0 - $1 }
        guard steps.count >= reorderTail else { return nil }
        let median = steps.sorted()[steps.count / 2]
        let regular = steps.prefix { abs($0 - median) <= 1 }.count
        guard regular > reorderTail, steps.count - regular <= reorderTail else { return nil }
        let span = Double(sorted[regular] - sorted[0])
        let rate = Double(regular) * Double(timeBase.den) / (span * Double(timeBase.num))
        let tolerance = max(1 / (span - 1), displayTolerance)
        let candidates = all.filter { abs(rate - $0.value) <= tolerance * $0.value }
        return candidates.count == 1 ? candidates[0] : nil
    }
}

/// Maps a video stream's timestamps onto its frame grid.
///
/// Matroska stores milliseconds, so 23.976 fps arrives as 41/42/42 ms steps and
/// a 90 kHz track carries that jitter into the served media: no two frames the
/// same length, and a 3:2 cadence at 59.94 Hz that cannot be even. Here a
/// timestamp that is a frame of the stream's standard rate rounded to the source
/// tick — within half a tick of it, the window half open — becomes that
/// frame's exact time, in a timescale where every frame is a whole number of
/// ticks (`StandardFrameRate.timescale`); anything further off keeps its own
/// time, only rescaled. The window is under one tick wide on purpose: it holds
/// one source timestamp at most, so two distinct timestamps (a variable-rate
/// stretch 1 ms apart in a stream labelled 25 fps) never land on one tick. A
/// muxer that truncates instead of rounding leaves some of its frames off the
/// grid, each still within a tick of its own time.
///
/// The output timescale is the least common multiple of the rate's
/// (`StandardFrameRate.timescale`) and the source time base's denominator, so a
/// source tick is a whole number of output ticks as well as a frame: a 90 kHz
/// source at 23.976 is muxed at 360 kHz (15015 a frame), never at 24 kHz, where
/// three 90 kHz ticks would share one output tick. A time base that would need
/// a timescale past 32 bits gets no grid.
///
/// A pure function of the timestamp, with the grid anchored on the stream's
/// `start_time`: every writer of a session — the head and each re-anchored
/// restart — maps a packet to the same tick, so timeline bases, edit lists and
/// a restart's alignment to the served init hold as before. Never further than
/// half a source tick from the source's own time, so audio (which keeps its own
/// timescale) cannot drift against it; segment cuts, the plan, the keyframe
/// cache and `#EXTINF` all stay on the source's ticks.
struct FrameGrid {
    let rate: StandardFrameRate
    let sourceTimeBase: AVRational
    let outputTimeBase: AVRational
    /// One frame, in output ticks.
    let ticksPerFrame: Int64
    /// The grid's frame 0, in output ticks.
    let origin: Int64
    /// The tick the timestamps were rounded to, in output ticks (a whole
    /// number of them). One source tick, unless `roundingTicks` says otherwise.
    let tolerance: Int64

    /// - Parameter roundingTicks: how many `sourceTimeBase` ticks the source's
    ///   timestamps were rounded to. More than one only for a deinterlacer's
    ///   output, which counts in half ticks of the stream while its timestamps
    ///   are still derived from whole ones: a window of half a *half* tick
    ///   would miss most of a 59.94 fps grid. Two timestamps half a tick apart
    ///   can then share a frame, which fields 16 ms apart never are.
    init?(
        rate: StandardFrameRate, sourceTimeBase: AVRational, startTime: Int64?, roundingTicks: Int64 = 1
    ) {
        guard sourceTimeBase.num > 0, sourceTimeBase.den > 0 else { return nil }
        func gcd(_ a: Int64, _ b: Int64) -> Int64 { b == 0 ? a : gcd(b, a % b) }
        let sourceDenominator = Int64(sourceTimeBase.den) / gcd(Int64(sourceTimeBase.num), Int64(sourceTimeBase.den))
        let base = Int64(rate.timescale)
        let timescale = base / gcd(base, sourceDenominator) * sourceDenominator
        guard timescale <= Int64(Int32.max) else { return nil }
        self.rate = rate
        self.sourceTimeBase = sourceTimeBase
        ticksPerFrame = timescale * rate.denominator / rate.numerator
        let output = AVRational(num: 1, den: Int32(timescale))
        let origin = startTime.map { av_rescale_q($0, sourceTimeBase, output) } ?? 0
        guard Self.isInRange(origin) else { return nil }
        outputTimeBase = output
        self.origin = origin
        tolerance = av_rescale_q(roundingTicks, sourceTimeBase, output)
    }

    /// The grid for a stream, or `nil` when it has no confidently standard rate.
    init?(stream: UnsafeMutablePointer<AVStream>) {
        guard let rate = StandardFrameRate.detect(
            average: stream.pointee.avg_frame_rate, real: stream.pointee.r_frame_rate
        ) else { return nil }
        let start = stream.pointee.start_time
        self.init(
            rate: rate, sourceTimeBase: stream.pointee.time_base,
            startTime: start == swift_AV_NOPTS_VALUE() ? nil : start
        )
    }

    /// How far before its container time `timestamp` may stamp a frame: half
    /// the tick the source was rounded to. Whoever compares the grid's times
    /// with a time named by the container (a seek target) allows for this much.
    var maximumLead: CMTime {
        CMTime(value: tolerance / 2, timescale: outputTimeBase.den)
    }

    /// Whether the grid's arithmetic can take this output tick. Timestamps come
    /// from the file unchecked, and Swift traps on overflow; well inside 64 bits
    /// the sums below cannot reach it. No real time is anywhere near the limit.
    private static func isInRange(_ ticks: Int64) -> Bool { ticks.magnitude < 1 << 61 }

    /// A PTS or DTS, source ticks → output ticks.
    func timestamp(_ ticks: Int64) -> Int64 {
        guard ticks != swift_AV_NOPTS_VALUE() else { return ticks }
        // Exact: a source tick is a whole number of output ticks.
        let exact = av_rescale_q(ticks, sourceTimeBase, outputTimeBase)
        guard Self.isInRange(exact) else { return exact }
        let step = ticksPerFrame
        let frames = Self.floorDivide(exact - origin + step / 2, step)
        let snapped = origin + frames * step
        // −½ ≤ (snapped − exact) / one source tick < ½. Closed below because a
        // muxer rounds a frame that falls half-way between two ticks up
        // (libavformat's rescale does): its timestamp sits half a tick above it.
        let twice = 2 * (snapped - exact)
        return twice >= -tolerance && twice < tolerance ? snapped : exact
    }

    /// A packet duration, source ticks → output ticks: whole frames when it is
    /// within a source tick of them (a duration is never compared with another,
    /// so this window may be wider), so a fragment's last sample (whose
    /// duration movenc takes from the packet) ends on the grid too.
    func duration(_ ticks: Int64) -> Int64 {
        guard ticks > 0 else { return ticks }
        let exact = av_rescale_q(ticks, sourceTimeBase, outputTimeBase)
        guard Self.isInRange(exact) else { return exact }
        let step = ticksPerFrame
        let snapped = (exact + step / 2) / step * step
        return snapped > 0 && abs(snapped - exact) <= tolerance ? snapped : exact
    }

    /// Rewrites a packet's timestamps from the source onto the grid (what
    /// `av_packet_rescale_ts` does for every other stream).
    func apply(to packet: UnsafeMutablePointer<AVPacket>) {
        packet.pointee.pts = timestamp(packet.pointee.pts)
        packet.pointee.dts = timestamp(packet.pointee.dts)
        packet.pointee.duration = duration(packet.pointee.duration)
    }

    private static func floorDivide(_ value: Int64, _ divisor: Int64) -> Int64 {
        let quotient = value / divisor
        return value % divisor < 0 ? quotient - 1 : quotient
    }
}

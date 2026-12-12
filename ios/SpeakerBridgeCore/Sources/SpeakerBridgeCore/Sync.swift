import Foundation

/// What one speaker has been sent, so the play position it reports can be turned back into the
/// moment that audio was captured. Positions are media bytes (after any file header).
public final class Timeline: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [(offset: Int64, captured: Double?)] = []   // ~30 s; captured nil = silence
    private var changes: [(offset: Int64, total: Int)] = []         // total ms inserted - skipped so far
    private var pendingNudge = 0
    public private(set) var sent: Int64 = 0                         // media bytes sent

    public init() {}

    public func add(_ bytes: Int, captured: Double?) {
        lock.lock(); defer { lock.unlock() }
        chunks.append((sent, captured))
        if chunks.count > 1500 { chunks.removeFirst(chunks.count - 1500) }
        sent += Int64(bytes)
    }

    /// Records that `ms` of silence was inserted (+) or audio skipped (-) here.
    public func changed(_ ms: Int) {
        lock.lock(); defer { lock.unlock() }
        changes.append((sent, (changes.last?.total ?? 0) + ms))
        if changes.count > 500 { changes.removeFirst() }
    }

    /// Asks the stream to insert (+) or skip (-) `ms` without changing the planned delay.
    public func nudge(_ ms: Int) { lock.lock(); pendingNudge += ms; lock.unlock() }

    public func takeNudge() -> Int {
        lock.lock(); defer { lock.unlock() }
        let n = pendingNudge
        pendingNudge = 0
        return n
    }

    /// When the audio at media byte `pos` was captured (seconds); nil for silence or unknown.
    public func captureTime(_ pos: Int64) -> Double? {
        lock.lock(); defer { lock.unlock() }
        if pos >= sent { return nil }
        guard let hit = chunks.last(where: { $0.offset <= pos }), let c = hit.captured else { return nil }
        return c + Double(pos - hit.offset) / Double(Pcm.bytesPerSecond)
    }

    /// Total ms inserted minus skipped before media byte `pos`.
    public func changesBefore(_ pos: Int64) -> Int {
        lock.lock(); defer { lock.unlock() }
        return changes.last(where: { $0.offset <= pos })?.total ?? 0
    }
}

/// Keeps one speaker where it started while it streams. A speaker's clock runs a little fast
/// or slow (tens of parts per million: a few ms a minute). Each reading says how far into the
/// stream the speaker is; the Timeline turns that into how late it is playing. When that has
/// slid past a threshold, the stream inserts or skips that much audio for that speaker.
///
/// Google Cast reports to the millisecond: the median of the last few readings is used. Most
/// DLNA speakers report whole seconds: each reading then only says "the latency is between these
/// two values", and every straight line (a latency plus a steady drift) through ten minutes of
/// those ranges is allowed; the spread of what the lines say about "now" is the honest
/// uncertainty, and a correction is made only when that whole range is past the threshold. If a
/// speaker's reports don't make sense, monitoring stops for it (and says so).
public final class DriftMonitor: @unchecked Sendable {
    public nonisolated(unsafe) static var warmupS = 8.0
    public static let preciseThresholdMs = 15
    public nonisolated(unsafe) static var preciseMaxSpreadS = 0.03
    static let jumpyLimit = 30
    public static let coarseThresholdMs = 10
    static let coarseWindow = 600
    static let coarseMinReadings = 30
    static let coarseEvery = 20
    static let maxOffS = 1.0
    static let maxExtraS = 0.5
    public nonisolated(unsafe) static var maxPpm = 1000.0

    public private(set) var enabled = true
    private let timeline: () -> Timeline?
    private let say: (String) -> Void
    private let lock = NSLock()
    private var tl: Timeline?
    private var first = Double.nan, lowest = Double.nan, highest = Double.nan
    private var base: (Double, Double)?
    private var nudged = 0, readings = 0, jumpy = 0
    private var precise: [Double] = []
    private var coarse: [(t: Double, lo: Double, hi: Double)] = []

    public init(timeline: @escaping () -> Timeline?, say: @escaping (String) -> Void) {
        self.timeline = timeline
        self.say = say
    }

    private func reset(_ t: Timeline?) {
        tl = t; first = .nan; base = nil; nudged = 0; readings = 0; jumpy = 0
        precise = []; coarse = []; lowest = .nan; highest = .nan
    }

    /// How late the speaker plays audio, leaving out silence inserted / audio skipped on purpose.
    private func latency(_ t: Double, _ mediaS: Double) -> Double? {
        guard let tl else { return nil }
        let pos = Int64(mediaS * Double(Pcm.bytesPerSecond))
        guard let captured = tl.captureTime(pos) else { return nil }
        return t - captured - Double(tl.changesBefore(pos)) / 1000
    }

    private func fit(at: Double) -> (Double, Double)? {
        while coarse.count >= Self.coarseMinReadings {
            if let r = Self.fitRange(coarse.map { ($0.t - at, $0.lo, $0.hi) }) { return r }
            coarse.removeFirst()   // no line fits: drop the oldest (a stall, or a stray reading)
        }
        return nil
    }

    private func stop(_ reason: String) {
        enabled = false
        say("Can't keep this speaker in sync automatically: \(reason).")
    }

    /// Stops monitoring, e.g. because the speaker never answers when asked where it is.
    public func giveUp(_ reason: String) {
        lock.lock(); defer { lock.unlock() }
        if enabled { stop(reason) }
    }

    /// One reading: at time `t` (seconds, a steady clock) the speaker had played `mediaS` seconds.
    public func sample(_ t: Double, _ mediaS: Double, wholeSeconds: Bool = false, halfRtt: Double = 0) {
        lock.lock(); defer { lock.unlock() }
        guard enabled, let now = timeline() else { return }
        if now !== tl { reset(now) }   // the speaker reconnected: start over
        if first.isNaN { first = t }
        lowest = lowest.isNaN ? mediaS : min(lowest, mediaS)
        highest = highest.isNaN ? mediaS : max(highest, mediaS)
        let elapsed = t - first
        if elapsed >= Self.warmupS && highest - lowest < elapsed / 2 - 1 {
            return stop("it doesn't report how far it has played")
        }

        // est and base are ranges (lo, hi): the latency now, and where it started
        let start = first + Self.warmupS
        let est: (Double, Double)?
        let threshold: Double
        if wholeSeconds {   // really somewhere in [mediaS, mediaS + 1)
            guard let early = latency(t, mediaS + 1), let late = latency(t, mediaS) else { return }
            coarse.append((t, early - halfRtt, late + halfRtt))
            if coarse.count > Self.coarseWindow { coarse.removeFirst() }
            readings += 1
            if t < start || readings % Self.coarseEvery != 0 { return }
            est = fit(at: t)
            if est != nil, let firstReading = coarse.first, firstReading.t <= start {
                base = fit(at: start) ?? base   // narrow down where it started
            }
            threshold = Double(Self.coarseThresholdMs) / 1000
        } else {
            guard let lat = latency(t, mediaS) else { return }
            precise = Array((precise + [lat]).suffix(5))
            if t < start || precise.count < 5 { return }
            if precise.max()! - precise.min()! > Self.preciseMaxSpreadS {
                jumpy += 1
                if jumpy >= Self.jumpyLimit { stop("its position reports are too jumpy to rely on") }
                return
            }
            jumpy = 0
            let mid = precise.sorted()[2]
            est = (mid, mid)
            if base == nil { base = est }
            threshold = Double(Self.preciseThresholdMs) / 1000
        }
        guard let e = est, let b = base else { return }

        // How much later (>0) than at the start it now plays, as a range. Act only when the whole
        // range is past the threshold (so noise can't trigger it), then correct to its middle.
        let lo = e.0 - b.1 + Double(nudged) / 1000
        let hi = e.1 - b.0 + Double(nudged) / 1000
        let off = (lo + hi) / 2
        if abs(off) > Self.maxOffS { return stop("its reported position jumped by \(String(format: "%+.1f", off)) s") }
        if lo <= threshold && hi >= -threshold { return }
        let ms = -Int((off * 1000).rounded())
        if Double(abs(nudged + ms)) / 1000 > Self.maxExtraS + Self.maxPpm * 1e-6 * (t - start) {
            return stop("the corrections it keeps needing are too large to be clock drift")
        }
        nudged += ms
        now.nudge(ms)
        say("Nudged \(ms > 0 ? "+" : "")\(ms) ms to stay in sync (its clock runs \(ms > 0 ? "fast" : "slow")).")
    }

    /// readings are (dt, lo, hi): at time dt the latency was within [lo, hi]. Returns every latency
    /// at dt = 0 that some line `latency = a + rate * dt` through all the ranges allows, or nil if no
    /// line fits. For a given rate the allowed `a` is [lo(rate), hi(rate)], lo convex and hi concave,
    /// so golden-section searches find the extremes.
    static func fitRange(_ readings: [(Double, Double, Double)]) -> (Double, Double)? {
        func lo(_ rate: Double) -> Double { readings.map { $0.1 - rate * $0.0 }.max()! }
        func hi(_ rate: Double) -> Double { readings.map { $0.2 - rate * $0.0 }.min()! }
        func best(_ f: (Double) -> Double, _ from: Double, _ to: Double, _ sign: Double) -> Double {
            let g = (5.0.squareRoot() - 1) / 2
            var a = from, b = to
            for _ in 0..<24 {
                let c = b - g * (b - a), d = a + g * (b - a)
                if sign * f(c) > sign * f(d) { b = d } else { a = c }
            }
            return (a + b) / 2
        }
        func edge(_ inside0: Double, _ outside0: Double) -> Double {
            var inside = inside0, outside = outside0
            for _ in 0..<24 {
                let mid = (inside + outside) / 2
                if hi(mid) >= lo(mid) { inside = mid } else { outside = mid }
            }
            return inside
        }
        let limit = maxPpm * 1e-6
        let widest = best({ hi($0) - lo($0) }, -limit, limit, 1)
        if hi(widest) < lo(widest) { return nil }
        let low = hi(-limit) >= lo(-limit) ? -limit : edge(widest, -limit)
        let high = hi(limit) >= lo(limit) ? limit : edge(widest, limit)
        return (lo(best(lo, low, high, -1)), hi(best(hi, low, high, 1)))
    }
}

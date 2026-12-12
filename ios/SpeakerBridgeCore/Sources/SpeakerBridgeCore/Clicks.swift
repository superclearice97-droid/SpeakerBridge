import Foundation

/// The sync clicks: for lining speakers up by ear, and for timing them with the microphone.
public enum Clicks {
    public static let hz = 1500.0
    /// Uneven gaps (seconds), so only one offset lines heard clicks up with sent ones.
    public nonisolated(unsafe) static var pattern: [Double] = [0.56, 0.86, 0.66, 1.06, 0.76, 0.96, 0.60, 0.90]
    public static let everySecond: [Double] = [1.0]

    /// 20 ms of audio starting with a 10 ms, 1.5 kHz click that fades out.
    public static func chunk() -> Data {
        var b = [UInt8](repeating: 0, count: Pcm.chunk)
        let n = Pcm.rate / 100
        for i in 0..<n {
            let v = Int(20000 * sin(2 * Double.pi * hz * Double(i) / Double(Pcm.rate)) * (1 - Double(i) / Double(n)))
            let u = UInt16(bitPattern: Int16(v))
            for c in 0..<Pcm.channels {
                let o = (i * Pcm.channels + c) * 2
                b[o] = UInt8(u & 0xff)
                b[o + 1] = UInt8(u >> 8)
            }
        }
        return Data(b)
    }

    /// Blocking: feeds `push` 20 ms chunks in real time, with a click at each of `gaps` in turn
    /// (repeating), until `stopped`. `onClick` gets the moment each click went out (Clock.now).
    public static func run(push: (Data, Double) -> Void, stopped: () -> Bool, gaps: [Double] = everySecond,
                           onClick: (Double) -> Void = { _ in }) {
        let click = chunk(), quiet = Data(count: Pcm.chunk)
        let steps = gaps.map { Int(($0 / 0.02).rounded()) }
        let start = Clock.now
        var n = 0, k = 0, untilClick = 0
        while !stopped() {
            let now = Clock.now
            if untilClick == 0 {
                onClick(now)
                push(click, now)
                untilClick = steps[k % steps.count]
                k += 1
            } else {
                push(quiet, now)
            }
            untilClick -= 1
            n += 1
            Clock.sleep(until: start + Double(n) * 0.02)
        }
    }
}

/// One steady clock for everything that compares times (seconds).
public enum Clock {
    public static var now: Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
    public static func sleep(until t: Double) {
        let wait = t - now
        if wait > 0 { Thread.sleep(forTimeInterval: wait) }
    }
}

/// Timing speakers with the microphone. Each speaker plays the uneven click pattern; matching the
/// clicks heard to the ones sent gives how late that speaker is. Only ever used after the user
/// agrees, and the recording is cleared as soon as each speaker is measured.
public enum MicTiming {
    public static let rate = 48_000
    public nonisolated(unsafe) static var maxLatencyS = 5.0   // a speaker later than this isn't measured (the pattern repeats every 6.4 s)
    static let matchTolerance = 0.012
    static let minMatches = 5

    /// When each click starts, to ~1 ms: the click frequency's energy in 1 ms frames, a click being
    /// a jump well above the room's noise; its start is where it first reaches a quarter of its own
    /// peak, so loud and quiet speakers are timed the same way.
    public static func onsets(_ samples: [Int16], rate: Int, t0: Double) -> [Double] {
        let n = rate / 1000
        let coeff = 2 * cos(2 * Double.pi * Clicks.hz / Double(rate))
        let frames = samples.count / n
        if frames == 0 { return [] }
        var energy = [Double](repeating: 0, count: frames)
        for f in 0..<frames {
            var s1 = 0.0, s2 = 0.0
            for i in (f * n)..<((f + 1) * n) {
                let s = Double(samples[i]) + coeff * s1 - s2
                s2 = s1
                s1 = s
            }
            energy[f] = s1 * s1 + s2 * s2 - coeff * s1 * s2
        }
        let noise = energy.sorted()[frames / 2]
        let threshold = max(noise * 30, (100.0 * Double(n)) * (100.0 * Double(n)))   // never mistake a hiss for a click
        var found: [Double] = []
        var f = 0
        while f < frames {
            if energy[f] < threshold { f += 1; continue }
            let peak = energy[f..<min(f + 20, frames)].max()!
            var start = f
            while start > max(0, f - 10) && energy[start - 1] >= peak / 4 { start -= 1 }
            while energy[start] < peak / 4 { start += 1 }
            found.append(t0 + Double(start * n) / Double(rate))
            f += 300   // a click and its echoes in the room
        }
        return found
    }

    /// The one delay that lines most heard clicks up with sent ones, or nil.
    public static func match(sent: [Double], heard: [Double]) -> Double? {
        var best: [Double] = []
        for h in heard {
            for s in sent {
                let lag = h - s
                if lag < 0 || lag > maxLatencyS { continue }
                var hits: [Double] = []
                for x in heard { for y in sent where abs(x - y - lag) <= matchTolerance { hits.append(x - y) } }
                if hits.count > best.count { best = hits }
            }
        }
        if best.count < minMatches { return nil }
        return best.sorted()[best.count / 2]
    }

    /// Delays (ms) that make every measured speaker as late as the slowest one.
    public static func delays(for latency: [String: Double]) -> [String: Int] {
        guard let slowest = latency.values.max() else { return [:] }
        return latency.mapValues { min(Pcm.maxDelayMs, Int(((slowest - $0) * 1000).rounded())) }
    }
}

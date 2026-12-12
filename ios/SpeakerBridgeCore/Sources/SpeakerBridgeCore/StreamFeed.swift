import Foundation

/// What one speaker has done with its stream so far.
public final class SpeakerStats: @unchecked Sendable {
    private let lock = NSLock()
    private var _open = 0, _connections = 0, _bytes = 0, _last = 0.0
    public init() {}

    public var connections: Int { lock.lock(); defer { lock.unlock() }; return _connections }
    public var bytes: Int { lock.lock(); defer { lock.unlock() }; return _bytes }

    public func opened() { lock.lock(); _open += 1; _connections += 1; lock.unlock() }
    public func closed() { lock.lock(); _open -= 1; lock.unlock() }
    public func wrote(_ n: Int, at t: Double = Clock.now) { lock.lock(); _bytes += n; _last = t; lock.unlock() }

    /// True while the speaker is connected and has taken audio within the last 1.5 s.
    public func flowing(at t: Double = Clock.now) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return _open > 0 && _bytes > 0 && t - _last < 1.5
    }
}

/// The audio one connected speaker is sent. It hears the stream `delay()` ms later, so a speaker
/// that plays early can wait for slower ones. A speaker starts playing once it has buffered a fixed
/// amount and then keeps its own clock, so only holding audio back before it starts adds delay; a
/// change mid-stream is made by inserting silence or skipping audio instead (with a 2 ms fade
/// either side). The Timeline also takes drift corrections ("nudges").
///
/// The server calls `next(_:captured:)` for every 20 ms chunk, waits until `due`, then writes `out`.
public final class StreamFeed {
    public let variant: Variant
    public let timeline = Timeline()
    private let delay: () -> Int
    private var held: Int
    private var skip = 0
    private var fadeIn = false
    private var pendingChange = 0

    public init(variant: Variant, delay: @escaping () -> Int) {
        self.variant = variant
        self.delay = { min(max(delay(), 0), Pcm.maxDelayMs) }
        held = self.delay()
    }

    /// What goes out first, before any audio.
    public var header: Data { variant.isL16 ? Data() : Pcm.wavHeader() }

    /// For one chunk captured at `captured`: when to send it, and the bytes to send then.
    public func next(_ chunk: Data, captured: Double) -> (due: Double, out: Data) {
        var b = chunk, cap = captured
        if skip > 0 {
            let cut = min(skip, b.count)
            b = b.subdata(in: (b.startIndex + cut)..<b.endIndex)
            skip -= cut
            cap += Double(cut) / Double(Pcm.bytesPerSecond)
        }
        let due = cap + Double(held) / 1000
        // A new delay changes `held` too, so the speaker's buffer stays as full as it was; a drift
        // nudge changes only what is sent. Both apply after this chunk, so the silence goes out
        // before the next chunk is held back.
        let want = delay()
        let change = want - held + timeline.takeNudge()
        var out = Data()
        if !b.isEmpty {
            if fadeIn { b = Pcm.fade(b, out: false); fadeIn = false }
            if change != 0 { b = Pcm.fade(b, out: true) }
            timeline.add(b.count, captured: cap)
            out.append(b)
        }
        if change > 0 {
            let silence = Data(count: change * Pcm.bytesPerMs)
            timeline.add(silence.count, captured: nil)
            out.append(silence)
        } else if change < 0 {
            skip += -change * Pcm.bytesPerMs
        }
        if change != 0 { timeline.changed(change); fadeIn = true }
        held = want
        return (due, variant.isL16 ? Pcm.swapped(out) : out)
    }
}

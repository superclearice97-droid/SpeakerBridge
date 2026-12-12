import Foundation

/// A short running record of what happened, with times, for the "Copy report" button.
public final class DiagLog: @unchecked Sendable {
    private let lock = NSLock()
    private let t0 = Clock.now
    private var lines: [String] = []
    public init() {}

    public func add(_ line: String) {
        lock.lock(); defer { lock.unlock() }
        lines.append(String(format: "%7.2f  ", Clock.now - t0) + line)
        if lines.count > 600 { lines.removeFirst() }
    }

    public var text: String { lock.lock(); defer { lock.unlock() }; return lines.joined(separator: "\n") }
}

/// Serves live audio on the phone's Wi-Fi address as an endless stream, to every speaker that
/// connects. LAN only, at an address that can't be guessed; it stops as soon as it is closed.
/// Speaker n fetches its own URL (see `url(_:_:)`) and gets its own StreamFeed (delay, nudges).
public final class LiveStreamServer: @unchecked Sendable {
    public let log: DiagLog
    private let name: (Int) -> String
    private let delayMs: (Int) -> Int
    private let fd: Int32
    private let base: String
    private let token: String
    private let lock = NSLock()
    private var listeners: [Listener] = []
    private var timelines: [Int: Timeline] = [:]
    private var statsByN: [Int: SpeakerStats] = [:]
    private var closed = false

    private final class Listener {
        let fd: Int32
        let lock = NSCondition()
        var queue: [(Data, Double)] = []
        var ended = false
        init(fd: Int32) { self.fd = fd }
    }

    public init(bindIp: String, log: DiagLog = DiagLog(), name: @escaping (Int) -> String = { "speaker \($0)" },
                delayMs: @escaping (Int) -> Int = { _ in 0 }) throws {
        self.log = log
        self.name = name
        self.delayMs = delayMs
        var bytes = [UInt8](repeating: 0, count: 8)
        for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        token = bytes.map { String(format: "%02x", $0) }.joined()
        let (fd, port) = try Net.listen(on: bindIp)
        self.fd = fd
        base = "http://\(bindIp):\(port)/\(token)"
        let t = Thread { [weak self] in self?.acceptLoop() }
        t.start()
    }

    /// The stream URL for speaker n in the given form.
    public func url(_ n: Int, _ v: Variant) -> String { "\(base)/\(n)/\(v.file)" }
    public func timeline(_ n: Int) -> Timeline? { lock.lock(); defer { lock.unlock() }; return timelines[n] }
    public func stats(_ n: Int) -> SpeakerStats {
        lock.lock(); defer { lock.unlock() }
        if let s = statsByN[n] { return s }
        let s = SpeakerStats()
        statsByN[n] = s
        return s
    }

    /// Sends one chunk of audio (see Pcm) to every speaker.
    public func push(_ pcm: Data, captured: Double = Clock.now) {
        lock.lock(); let ls = listeners; lock.unlock()
        for l in ls {
            l.lock.lock()
            if l.queue.count >= 250 + Pcm.maxDelayMs / 20 {   // a speaker that fell far behind gets cut off
                l.ended = true
                Net.closeSocket(l.fd)
            } else {
                l.queue.append((pcm, captured))
            }
            l.lock.signal()
            l.lock.unlock()
        }
    }

    public func close() {
        lock.lock()
        closed = true
        let ls = listeners
        lock.unlock()
        Net.closeSocket(fd)
        for l in ls { l.lock.lock(); l.ended = true; l.lock.signal(); l.lock.unlock() }
    }

    private func acceptLoop() {
        while let (c, peer) = Net.accept(fd) {
            lock.lock(); let isClosed = closed; lock.unlock()
            if isClosed { Net.closeSocket(c); break }
            let t = Thread { [weak self] in
                self?.serve(c, peer: peer)
                Net.closeSocket(c)
            }
            t.start()
        }
    }

    private func serve(_ c: Int32, peer: String) {
        guard let head = Net.readHead(c) else { return }
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ").map(String.init)
        let wanted = ["range", "user-agent", "getcontentfeatures.dlna.org", "transfermode.dlna.org", "icy-metadata"]
        let headers = lines.dropFirst().filter { l in wanted.contains { l.lowercased().hasPrefix("\($0):") } }
        let path = parts.count > 1 ? String(parts[1].split(separator: "?", maxSplits: 1)[0]) : ""
        let segs = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        // "/<token>/<n>/<live|sized>/stream.<l16|wav>"
        guard segs.count == 5, segs[0].isEmpty, segs[1] == token, let n = Int(segs[2]), segs[2].count <= 3,
              let v = Variant.allCases.first(where: { $0.file == "\(segs[3])/\(segs[4])" }) else {
            // Never log the path itself: a wrong one may be a guess at the token.
            log.add("stream: refused a request from \(peer) (wrong address)")
            Net.writeAll(c, Data("HTTP/1.0 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            return
        }
        log.add("stream: \(name(n)) asked \(parts[0]) \(v.label) \(parts.count > 2 ? parts[2] : "") \(headers.joined(separator: " | "))"
            .trimmingCharacters(in: .whitespaces))
        // HTTP/1.0 with no length: the stream runs until the connection closes.
        var h = "HTTP/1.0 200 OK\r\nContent-Type: \(v.contentType)\r\n"
        if v.sized { h += "Content-Length: \(Variant.sizedLength)\r\n" }
        h += "Cache-Control: no-cache\r\nConnection: close\r\nAccess-Control-Allow-Origin: *\r\n"
        h += "transferMode.dlna.org: Streaming\r\ncontentFeatures.dlna.org: \(v.dlnaFeatures)\r\n\r\n"
        guard Net.writeAll(c, Data(h.utf8)), parts[0] != "HEAD" else { return }

        let st = stats(n)
        let feed = StreamFeed(variant: v) { [delayMs] in delayMs(n) }
        let l = Listener(fd: c)
        let started = Clock.now
        lock.lock()
        timelines[n] = feed.timeline
        listeners.append(l)
        lock.unlock()
        st.opened()
        defer {
            lock.lock(); listeners.removeAll { $0 === l }; lock.unlock()
            st.closed()
            log.add(String(format: "stream: %@ disconnected after %.1f s and %d kB", name(n), Clock.now - started, st.bytes / 1000))
        }
        guard Net.writeAll(c, feed.header) else { return }
        while true {
            l.lock.lock()
            while l.queue.isEmpty && !l.ended { l.lock.wait() }
            if l.ended { l.lock.unlock(); return }
            let (pcm, captured) = l.queue.removeFirst()
            l.lock.unlock()
            let (due, out) = feed.next(pcm, captured: captured)
            Clock.sleep(until: due)
            if !out.isEmpty {
                guard Net.writeAll(c, out) else { return }
                st.wrote(out.count)
            }
        }
    }
}

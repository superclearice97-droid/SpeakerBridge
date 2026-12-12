import Foundation
@testable import SpeakerBridgeCore

/* Stand-ins for real speakers, a room and a microphone, so everything can be tested without hardware. */

final class MapPrefs: SpeakerPrefs, @unchecked Sendable {
    let lock = NSLock()
    var delays: [String: Int]
    var routes: [String: String]
    var forced: [String: String]
    init(delays: [String: Int] = [:], routes: [String: String] = [:], forced: [String: String] = [:]) {
        self.delays = delays; self.routes = routes; self.forced = forced
    }
    func delayMs(_ key: String) -> Int { lock.lock(); defer { lock.unlock() }; return delays[key] ?? 0 }
    func route(_ key: String) -> String? { lock.lock(); defer { lock.unlock() }; return routes[key] }
    func saveRoute(_ key: String, _ id: String) { lock.lock(); routes[key] = id; lock.unlock() }
    func forcedRoute(_ key: String) -> String? { lock.lock(); defer { lock.unlock() }; return forced[key] }
}

/// Plays a stream the way a real speaker does: starts `buffer` seconds after the first audio
/// arrives, then runs on its own clock, `ppm` fast (+) or slow (-). Logs when each click (sound
/// after 100 ms of silence) would be heard.
final class FakePlayer: @unchecked Sendable {
    let buffer: Double
    let rate: Double
    let lock = NSLock()
    private var clicks: [Int] = []          // byte positions of the clicks in the stream
    private var _tStart = Double.nan, arriving = false
    private var _contentType = "", _contentLength = ""
    private var fd: Int32 = -1
    private let ready = DispatchSemaphore(value: 0)

    init(buffer: Double = 0.3, ppm: Double = 0) { self.buffer = buffer; rate = 1 + ppm * 1e-6 }

    /// When each click is heard: a speaker plays the stream steadily from `tStart` by its own clock.
    var heard: [Double] {
        lock.lock(); defer { lock.unlock() }
        return _tStart.isNaN ? [] : clicks.map { _tStart + Double($0) / (Double(Pcm.bytesPerSecond) * rate) }
    }
    /// When it started playing: like a real speaker, once it has `buffer` seconds of audio, so a
    /// first chunk that arrives late (and the rest catching up) doesn't move it.
    var tStart: Double { lock.lock(); defer { lock.unlock() }; return _tStart }
    var playing: Bool { lock.lock(); defer { lock.unlock() }; return arriving }
    var contentType: String { lock.lock(); defer { lock.unlock() }; return _contentType }
    var contentLength: String { lock.lock(); defer { lock.unlock() }; return _contentLength }

    /// Starts fetching and "playing" `url`; returns once audio is arriving (like a speaker reporting PLAYING).
    @discardableResult func start(_ url: String) -> Bool {
        Thread { self.play(url) }.start()
        return ready.wait(timeout: .now() + 6) == .success
    }

    func stop() { lock.lock(); let f = fd; lock.unlock(); if f >= 0 { Net.closeSocket(f) } }

    /// Seconds of the stream played so far, by the speaker's own clock.
    func position() -> Double { let t = tStart; return t.isNaN ? 0 : max(0, Clock.now - t) * rate }

    private func play(_ url: String) {
        guard let u = URL(string: url), let host = u.host, let port = u.port, let c = try? Net.connect(host, port) else { return }
        lock.lock(); fd = c; lock.unlock()
        defer { Net.closeSocket(c) }
        Net.writeAll(c, Data("GET \(u.path) HTTP/1.1\r\nHost: x\r\nUser-Agent: FakePlayer/1\r\nRange: bytes=0-\r\n\r\n".utf8))
        guard let head = Net.readHead(c), head.hasPrefix("HTTP/1.0 200") || head.hasPrefix("HTTP/1.1 200") else { return }
        func header(_ name: String) -> String {
            head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix(name.lowercased() + ":") }
                .map { String($0.split(separator: ":", maxSplits: 1)[1]).trimmingCharacters(in: .whitespaces) } ?? ""
        }
        lock.lock(); _contentType = header("Content-Type"); _contentLength = header("Content-Length"); lock.unlock()
        if contentType.hasPrefix("audio/wav") { _ = Net.readExact(c, 44) }
        var pos = 0, quiet = 1 << 40
        let full = Int(buffer * Double(Pcm.bytesPerSecond))
        while let b = Net.readExact(c, Pcm.chunk) {
            if pos == 0 { lock.lock(); arriving = true; lock.unlock(); ready.signal() }
            if pos <= full && pos + b.count > full { lock.lock(); _tStart = Clock.now; lock.unlock() }
            let a = [UInt8](b)
            if let i = a.firstIndex(where: { $0 != 0 }) {
                if quiet + i >= 100 * Pcm.bytesPerMs {
                    lock.lock(); clicks.append(pos + (i & ~3)); lock.unlock()
                }
                quiet = a.count - 1 - a.lastIndex(where: { $0 != 0 })!
            } else {
                quiet += a.count
            }
            pos += a.count
        }
    }
}

/// A DLNA TV. By default it plays anything; `plays` makes it picky, like a TV that takes the
/// command and opens its player but only really plays some forms of the stream, and `rejects`
/// makes it refuse a type outright.
final class FakeRenderer: RendererControl, @unchecked Sendable {
    let player: FakePlayer
    let sinkList: [String]
    let plays: (String, Bool) -> Bool
    let rejects: (String) -> Bool
    let wholeSeconds: Bool
    let reportsPosition: Bool
    let lock = NSLock()
    var actions: [String] = []
    var offered: [String] = []
    var state = "NO_MEDIA_PRESENT"
    private var uri = "", mime = ""

    init(player: FakePlayer = FakePlayer(), sinks: [String] = [], wholeSeconds: Bool = true, reportsPosition: Bool = true,
         rejects: @escaping (String) -> Bool = { _ in false }, plays: @escaping (String, Bool) -> Bool = { _, _ in true }) {
        self.player = player; sinkList = sinks; self.plays = plays; self.rejects = rejects
        self.wholeSeconds = wholeSeconds; self.reportsPosition = reportsPosition
    }

    func device(_ name: String = "Fake TV", key: String? = nil) -> Device {
        let d = Device(ip: "127.0.0.1")
        d.name = name
        d.deviceId = key ?? "dlna:\(name)"
        d.manufacturer = "Fake"
        d.add(ProtocolHit("dlna_renderer", details: ["location": "fake://\(name)"]))
        return d
    }

    private func did(_ a: String) { lock.lock(); actions.append(a); lock.unlock() }
    func sinks() -> [String] { did("GetProtocolInfo"); return sinkList }
    func setUri(_ url: String, contentType: String, features: String, title: String) throws {
        did("SetAVTransportURI")
        lock.lock(); offered.append("\(contentType)|\(url.contains("/sized/") ? "sized" : "live")"); lock.unlock()
        if rejects(contentType) { throw DlnaError("the speaker rejected SetAVTransportURI (714 Illegal MIME-type)") }
        lock.lock(); uri = url; mime = contentType; state = "STOPPED"; lock.unlock()
    }
    func play() throws {
        did("Play")
        lock.lock(); let (u, m) = (uri, mime); lock.unlock()
        if plays(m, u.contains("/sized/")) {
            lock.lock(); state = "PLAYING"; lock.unlock()
            Thread { self.player.start(u) }.start()
        } else {
            // Opens its player, looks at the stream, can't play it, gives up.
            lock.lock(); state = "TRANSITIONING"; lock.unlock()
            Thread {
                if let url = URL(string: u), let c = try? Net.connect(url.host!, url.port!) {
                    Net.writeAll(c, Data("GET \(url.path) HTTP/1.1\r\n\r\n".utf8))
                    _ = Net.readExact(c, 2000)
                    Net.closeSocket(c)
                }
                Thread.sleep(forTimeInterval: 0.3)
                self.lock.lock(); self.state = "STOPPED"; self.lock.unlock()
            }.start()
        }
    }
    func stop() {
        did("Stop")
        player.stop()
        lock.lock(); if state != "NO_MEDIA_PRESENT" { state = "STOPPED" }; lock.unlock()
    }
    func transport() -> (state: String, status: String)? { lock.lock(); defer { lock.unlock() }; return (state, "OK") }
    func position() -> (seconds: Double, wholeSeconds: Bool)? {
        guard reportsPosition else { return nil }
        let p = player.position()
        return wholeSeconds ? (p.rounded(.down), true) : (p, false)
    }
    func setState(_ s: String) { lock.lock(); state = s; lock.unlock() }
}

/// A Cast receiver (in memory, standing in for the TLS connection). `loadState` "PAUSED" makes it
/// load a stream paused, as some TVs do; it then plays only when told to, or never. `slowReplies`
/// holds every third position report up for 100 ms after it was taken, like Wi-Fi power saving.
final class FakeCast: CastTransport, @unchecked Sendable {
    let player: FakePlayer
    let loadState: String
    let playsOnPlay: Bool
    let refusesLaunch: Bool
    let slowReplies: Bool
    let lock = NSCondition()
    var events: [String] = []
    var load: [String: Any]?
    var playSessionId = -1
    private var inbox: [CastWire.Message] = []
    private var url = ""
    private var closed = false
    private var statusCount = 0

    init(player: FakePlayer = FakePlayer(), loadState: String = "PLAYING", playsOnPlay: Bool = true, refusesLaunch: Bool = false,
         slowReplies: Bool = false) {
        self.player = player; self.loadState = loadState; self.playsOnPlay = playsOnPlay; self.refusesLaunch = refusesLaunch
        self.slowReplies = slowReplies
    }

    func device(_ name: String = "Fake Nest", key: String? = nil) -> Device {
        let d = Device(ip: "127.0.0.1")
        d.name = name
        d.deviceId = key ?? "cast:\(name)"
        d.manufacturer = "Fake"
        d.add(ProtocolHit("googlecast", port: 8009))
        return d
    }

    private func reply(_ src: String, _ ns: String, _ p: [String: Any]) {
        inbox.append(CastWire.Message(source: src, dest: CastWire.sender, namespace: ns, payload: CastWire.json(p)))
    }
    private func media(_ state: String) -> [String: Any] {
        ["type": "MEDIA_STATUS", "status": [["playerState": state, "mediaSessionId": 7, "currentTime": player.position()]]]
    }

    func send(_ framed: Data) throws {
        let m = try CastWire.decode(framed.subdata(in: (framed.startIndex + 4)..<framed.endIndex))
        let p = CastWire.parse(m.payload)
        let type = p["type"] as? String ?? ""
        lock.lock()
        defer { lock.signal(); lock.unlock() }
        if closed { throw DlnaError("closed") }
        events.append(type)
        switch type {
        case "LAUNCH":
            if refusesLaunch { reply("receiver-0", CastWire.nsReceiver, ["type": "LAUNCH_ERROR", "reason": "NOT_ALLOWED"]) }
            else {
                reply("receiver-0", CastWire.nsReceiver, ["type": "RECEIVER_STATUS", "status": ["applications": [
                    ["appId": CastWire.appId, "transportId": "web-1", "sessionId": "S1"]]]])
            }
        case "LOAD":
            load = p
            url = (p["media"] as? [String: Any])?["contentId"] as? String ?? ""
            if loadState == "PLAYING" {
                lock.unlock(); player.start(url); lock.lock()
            }
            reply("web-1", CastWire.nsMedia, media(loadState))
        case "PLAY":
            playSessionId = p["mediaSessionId"] as? Int ?? -1
            if playsOnPlay {
                lock.unlock(); player.start(url); lock.lock()
                reply("web-1", CastWire.nsMedia, media("PLAYING"))
            }
        case "GET_STATUS":
            if player.playing { reply("web-1", CastWire.nsMedia, media("PLAYING")) }
            statusCount += 1
            if slowReplies && statusCount % 3 == 0 { lock.unlock(); Thread.sleep(forTimeInterval: 0.1); lock.lock() }
        case "STOP":
            player.stop()
        default: break
        }
    }

    func receive(timeout: Double) throws -> CastWire.Message? {
        lock.lock(); defer { lock.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while inbox.isEmpty && !closed { if !lock.wait(until: deadline) { return nil } }
        if inbox.isEmpty { throw DlnaError("the speaker closed the connection") }
        return inbox.removeFirst()
    }

    func close() { lock.lock(); closed = true; lock.signal(); lock.unlock(); player.stop() }
}

/// Stands in for the microphone: "hears" the fake players' clicks (each at its own loudness), plus
/// hiss and a room echo, through a microphone that adds its own fixed lag.
final class FakeRoom: RoomRecorder, @unchecked Sendable {
    static let lag = 0.023
    let players: [(FakePlayer, Double)]
    var cleared = 0
    var closed = false
    init(_ players: [(FakePlayer, Double)]) { self.players = players }

    func between(_ from: Double, _ to: Double) throws -> ([Int16], Double) {
        let events = players.flatMap { p, gain in p.heard.filter { $0 >= from && $0 <= to }.map { ($0 - from + Self.lag, gain) } }
        return (Self.recording(to - from, events), from)
    }
    func clear() { cleared += 1 }
    func close() { closed = true }

    static func monoClick() -> [Int16] {
        let c = [UInt8](Clicks.chunk())
        return (0..<(c.count / 4)).map { Int16(bitPattern: UInt16(c[$0 * 4]) | UInt16(c[$0 * 4 + 1]) << 8) }
    }

    /// Hiss plus each (time, gain) click, with a quieter echo 37 ms later.
    static func recording(_ seconds: Double, _ clicks: [(Double, Double)], seed: UInt64 = 5) -> [Int16] {
        var rng = SeededRandom(seed)
        var out = (0..<Int(seconds * Double(MicTiming.rate))).map { _ in Int16(Int(rng.next() % 121) - 60) }
        let click = monoClick()
        for (t, gain) in clicks {
            for (time, g) in [(t, gain), (t + 0.037, gain * 0.4)] {
                let i = Int(time * Double(MicTiming.rate))
                for k in click.indices where i + k >= 0 && i + k < out.count {
                    out[i + k] = Int16(max(-32768, min(32767, Int(out[i + k]) + Int(Double(click[k]) * g))))
                }
            }
        }
        return out
    }
}

struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    init(_ seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 | 1 }
    mutating func next() -> UInt64 {
        state ^= state << 13; state ^= state >> 7; state ^= state << 17
        return state
    }
}

/// Fake links: Cast and DLNA speakers by name.
func links(casts: [String: FakeCast] = [:], renderers: [String: FakeRenderer] = [:]) -> Links {
    Links(cast: { d in
        guard let c = casts[d.name] else { throw DlnaError("no such Cast speaker") }
        return c
    }, renderer: { location, _ in
        guard let r = renderers[String(location.dropFirst("fake://".count))] else { throw DlnaError("no such DLNA speaker") }
        return r
    })
}

/// A thread-safe true/false.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var v: Bool
    init(_ v: Bool) { self.v = v }
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return v }
        set { lock.lock(); v = newValue; lock.unlock() }
    }
}

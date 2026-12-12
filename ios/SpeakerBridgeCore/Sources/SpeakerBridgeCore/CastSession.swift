import Foundation

/// The connection to a Cast speaker: framed messages over TLS. The app provides one built on
/// Apple's Network framework; tests use an in-memory one.
public protocol CastTransport: AnyObject {
    func send(_ framed: Data) throws
    /// The next whole message, or nil if none arrives in time. Throws once the speaker has hung up.
    func receive(timeout: Double) throws -> CastWire.Message?
    func close()
}

/// A Google Cast sender: starts Google's Default Media Receiver on the speaker and asks it to play
/// one URL. A Google Home speaker group answers on its own port, and its members play in sync.
public final class CastSession {
    public nonisolated(unsafe) static var playTimeout = 15.0   // after loading, how long it gets to start playing
    public nonisolated(unsafe) static var pollInterval = 2.0   // how often a playing speaker is asked how far it got
    /// A position that took longer than this to come back is ignored: when in that time it was
    /// true isn't known closely enough (Wi-Fi power saving, or the phone busy, can hold a reply up).
    public nonisolated(unsafe) static var maxReplyS = 0.05

    private let t: CastTransport
    private var requestId = 1
    private var lastPing = 0.0
    private var sessionId = ""

    public init(transport: CastTransport) { t = transport }

    private func send(_ dest: String, _ ns: String, _ payload: [String: Any]) throws {
        try t.send(CastWire.frame(CastWire.encode(source: CastWire.sender, dest: dest, namespace: ns, payload: CastWire.json(payload))))
    }

    private func nextId() -> Int { defer { requestId += 1 }; return requestId }

    /// Reads messages (answering heartbeats) until `match` returns true or time runs out.
    private func waitFor(_ timeout: Double, _ match: (CastWire.Message, [String: Any]) throws -> Bool) throws -> Bool {
        let deadline = Clock.now + timeout
        while true {
            let now = Clock.now
            if now >= deadline { return false }
            if now - lastPing > 5 {
                try send(CastWire.receiver, CastWire.nsHeartbeat, ["type": "PING"])
                lastPing = now
            }
            guard let m = try t.receive(timeout: min(deadline - now, 1)) else { continue }
            let p = CastWire.parse(m.payload)
            if m.namespace == CastWire.nsHeartbeat {
                if p["type"] as? String == "PING" { try send(m.source, CastWire.nsHeartbeat, ["type": "PONG"]) }
                continue
            }
            if try match(m, p) { return true }
        }
    }

    /// Starts the Default Media Receiver and connects to it. Returns its transport id.
    private func launch(_ say: (String) -> Void) throws -> String {
        try send(CastWire.receiver, CastWire.nsConnection, ["type": "CONNECT"])
        say("Starting the speaker's media player…")
        try send(CastWire.receiver, CastWire.nsReceiver, ["type": "LAUNCH", "appId": CastWire.appId, "requestId": nextId()])
        var transportId = ""
        let ok = try waitFor(15) { _, p in
            switch p["type"] as? String {
            case "LAUNCH_ERROR": throw DlnaError("the speaker refused to start its media player (\(p["reason"] ?? ""))")
            case "RECEIVER_STATUS":
                let apps = (p["status"] as? [String: Any])?["applications"] as? [[String: Any]] ?? []
                for a in apps where a["appId"] as? String == CastWire.appId {
                    transportId = a["transportId"] as? String ?? ""
                    sessionId = a["sessionId"] as? String ?? ""
                }
                return !transportId.isEmpty
            default: return false
            }
        }
        guard ok else { throw DlnaError("the speaker didn't start its media player in time") }
        try send(transportId, CastWire.nsConnection, ["type": "CONNECT"])
        return transportId
    }

    private func stopAndClose() {
        if !sessionId.isEmpty {
            try? send(CastWire.receiver, CastWire.nsReceiver, ["type": "STOP", "sessionId": sessionId, "requestId": nextId()])
        }
        t.close()
    }

    /// Blocking: plays an endless live stream until `stopped()`, then closes the speaker's player.
    /// Throws NeverPlayed if the speaker never got as far as playing (so another route can be
    /// tried), or another error if it stopped later. `onPosition` gets how many seconds it says it
    /// has played and when that was true (halfway between asking and the answer), every couple of
    /// seconds, for drift correction.
    public func stream(url: String, contentType: String, title: String, say: (String) -> Void, stopped: () -> Bool,
                       onPlaying: () -> Void = {}, onPosition: (_ seconds: Double, _ at: Double) -> Void = { _, _ in },
                       log: (String) -> Void = { _ in }) throws {
        var playing = false
        defer { stopAndClose() }
        do {
            let transportId = try launch(say)
            say("Starting the stream…")
            let media: [String: Any] = ["contentId": url, "contentType": contentType, "streamType": "LIVE",
                                        "metadata": ["metadataType": 0, "title": title]]
            try send(transportId, CastWire.nsMedia, ["type": "LOAD", "requestId": nextId(), "media": media, "autoplay": true])
            var mediaSessionId = 0
            var state = ""
            var asked: Double?   // when the position was last asked for, until it's answered
            func status(_ p: [String: Any]) throws -> Bool {
                switch p["type"] as? String {
                case "LOAD_FAILED", "LOAD_CANCELLED", "INVALID_REQUEST":
                    log("cast: \(p)")
                    throw DlnaError("the speaker couldn't load the stream (\(p["type"] ?? ""))")
                case "MEDIA_STATUS":
                    guard let st = (p["status"] as? [[String: Any]])?.first else { return false }
                    mediaSessionId = st["mediaSessionId"] as? Int ?? mediaSessionId
                    let now = st["playerState"] as? String ?? ""
                    if now != state { log("cast: \(now) \(st["idleReason"] as? String ?? "")".trimmingCharacters(in: .whitespaces)) }
                    state = now
                    if state == "IDLE" && st["idleReason"] as? String == "ERROR" {
                        throw DlnaError("the speaker couldn't play the stream (it may not support this kind of audio)")
                    }
                    if state == "PLAYING", let ct = st["currentTime"] as? Double, let t0 = asked {
                        asked = nil
                        let t1 = Clock.now
                        if t1 - t0 <= Self.maxReplyS { onPosition(ct, (t0 + t1) / 2) }
                    }
                    return true
                default: return false
                }
            }
            let loaded = try waitFor(20) { m, p in
                guard m.namespace == CastWire.nsMedia, try status(p) else { return false }
                return ["PLAYING", "BUFFERING", "PAUSED"].contains(state)
            }
            guard loaded else { throw DlnaError("the speaker didn't load the stream") }
            // Some speakers, TVs especially, load it paused even though it was asked to autoplay.
            if state == "PAUSED" {
                try send(transportId, CastWire.nsMedia, ["type": "PLAY", "requestId": nextId(), "mediaSessionId": mediaSessionId])
            }
            if state != "PLAYING" {
                say("Waiting for the speaker to start playing…")
                _ = try waitFor(Self.playTimeout) { m, p in
                    guard m.namespace == CastWire.nsMedia, try status(p) else { return false }
                    return state == "PLAYING"
                }
            }
            guard state == "PLAYING" else {
                throw DlnaError("the speaker took the stream but won't play it (it stayed \(state.isEmpty ? "silent" : state.lowercased())). " +
                                "It may not support this kind of audio stream")
            }
            playing = true
            onPlaying()
            say("Streaming.")
            var nextPoll = 0.0
            while !stopped() {
                if Clock.now >= nextPoll {
                    let t0 = Clock.now
                    try send(transportId, CastWire.nsMedia, ["type": "GET_STATUS", "requestId": nextId(), "mediaSessionId": mediaSessionId])
                    asked = t0
                    nextPoll = Clock.now + Self.pollInterval
                }
                let was = state
                let ended = try waitFor(0.5) { m, p in
                    if m.namespace == CastWire.nsReceiver && p["type"] as? String == "RECEIVER_STATUS" {
                        let apps = (p["status"] as? [String: Any])?["applications"] as? [[String: Any]] ?? []
                        return !apps.contains { $0["appId"] as? String == CastWire.appId }
                    }
                    guard m.namespace == CastWire.nsMedia, try status(p) else { return false }
                    return state == "IDLE"
                }
                if ended { throw DlnaError("the speaker stopped the stream (stopped from elsewhere, or it lost the connection)") }
                if state != was {
                    switch state {
                    case "PLAYING": say("Streaming.")
                    case "PAUSED": say("Paused on the speaker. Press play on it to carry on.")
                    case "BUFFERING": say("The speaker is catching up (buffering)…")
                    default: break
                    }
                }
            }
        } catch {
            log("cast: \(error)")
            throw playing ? error : NeverPlayed("\(error)")
        }
    }
}

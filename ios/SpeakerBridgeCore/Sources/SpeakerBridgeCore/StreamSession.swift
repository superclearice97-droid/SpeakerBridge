import Foundation

/// One way of getting audio to a speaker: over Google Cast, or over DLNA in a given form.
public struct Route: Hashable, Sendable {
    public let cast: Bool
    public let variant: Variant
    public static let castRoute = Route(cast: true, variant: .wav)

    public var id: String { cast ? "cast" : "dlna:\(variant.rawValue)" }
    public var label: String { cast ? "Google Cast" : "DLNA, \(variant.label)" }

    /// Every route this speaker could be reached by.
    public static func possible(_ d: Device) -> [Route] {
        (d.castPort != nil ? [castRoute] : []) + (d.dlnaLocation.isEmpty ? [] : Variant.allCases.map { Route(cast: false, variant: $0) })
    }

    public static func byId(_ id: String?) -> Route? {
        guard let id else { return nil }
        if id == "cast" { return castRoute }
        return Variant.allCases.first { "dlna:\($0.rawValue)" == id }.map { Route(cast: false, variant: $0) }
    }
}

/// What is remembered per speaker (by its key): on the phone, app storage; in tests, a dictionary.
public protocol SpeakerPrefs: AnyObject {
    func delayMs(_ key: String) -> Int
    /// The DLNA route that worked last time, to try first.
    func route(_ key: String) -> String?
    func saveRoute(_ key: String, _ id: String)
    /// A route the user picked by hand, or nil to work it out automatically.
    func forcedRoute(_ key: String) -> String?
}

/// How to reach speakers: the app's real connections, or fakes in tests.
public struct Links: @unchecked Sendable {
    public var cast: (Device) throws -> CastTransport
    public var renderer: (String, @escaping (String) -> Void) throws -> RendererControl
    public init(cast: @escaping (Device) throws -> CastTransport,
                renderer: @escaping (String, @escaping (String) -> Void) throws -> RendererControl = { try DlnaRenderer(location: $0, log: $1) }) {
        self.cast = cast
        self.renderer = renderer
    }
}

/// Reports of recent sessions, kept in memory for the "Copy report" button. Never sent anywhere.
public enum Diagnostics {
    private static let lock = NSLock()
    nonisolated(unsafe) public static var header = ""
    nonisolated(unsafe) private static var kept: [String] = []

    public static func keep(_ report: String) {
        lock.lock(); defer { lock.unlock() }
        kept.append(report)
        if kept.count > 4 { kept.removeFirst() }
    }

    public static var text: String {
        lock.lock(); defer { lock.unlock() }
        return (["SpeakerBridge report", header] + kept).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}

/// Streams one live source to several speakers at once and keeps them together. For each speaker
/// it works through the routes that could reach it (Google Cast first, then DLNA in the forms the
/// speaker says it plays) until one really plays, remembers which, applies the speaker's sync
/// delay, and corrects clock drift while it runs. Audio is fed in with `push`.
public final class StreamSession: @unchecked Sendable {
    public static let title = "This iPhone (SpeakerBridge)"
    /// How long a DLNA speaker gets to start playing one form before the next is tried.
    public nonisolated(unsafe) static var confirmTimeout = 15.0
    /// A speaker sitting idle and taking no audio this long after Play has given up on that form.
    public nonisolated(unsafe) static var idleGrace = 5.0
    public nonisolated(unsafe) static var dlnaPoll: ClosedRange<Double> = 0.5...1.5
    static let idleStates: Set<String> = ["STOPPED", "NO_MEDIA_PRESENT"]

    public let log = DiagLog()
    public let devices: [Device]
    private let prefs: SpeakerPrefs
    private let links: Links
    private let stopped: () -> Bool
    private let onLine: (Int, String) -> Void
    private let onPlaying: (Int) -> Void
    private let lock = NSLock()
    private var delays: [Int]
    private var plays: [Int: String] = [:]
    private let server: LiveStreamServer

    public init(devices: [Device], prefs: SpeakerPrefs, links: Links, stopped: @escaping () -> Bool,
                onLine: @escaping (Int, String) -> Void, onPlaying: @escaping (Int) -> Void = { _ in }) throws {
        guard let first = devices.first else { throw DlnaError("no speakers to stream to") }
        self.devices = devices
        self.prefs = prefs
        self.links = links
        self.stopped = stopped
        self.onLine = onLine
        self.onPlaying = onPlaying
        delays = devices.map { min(max(prefs.delayMs($0.key), 0), Pcm.maxDelayMs) }
        let bind = try Net.localAddress(toward: first.ip)
        var getDelay: (Int) -> Int = { _ in 0 }
        let names = devices.map(\.name)
        server = try LiveStreamServer(bindIp: bind, log: log, name: { $0 < names.count ? names[$0] : "speaker \($0)" },
                                      delayMs: { getDelay($0) })
        getDelay = { [weak self] n in self?.delay(n) ?? 0 }
    }

    private func delay(_ n: Int) -> Int { lock.lock(); defer { lock.unlock() }; return n < delays.count ? delays[n] : 0 }

    /// Feeds one chunk of audio (see Pcm) to every speaker.
    public func push(_ pcm: Data, captured: Double = Clock.now) { server.push(pcm, captured: captured) }

    /// Changes a speaker's sync delay while it plays.
    public func setDelay(_ key: String, _ ms: Int) {
        lock.lock(); defer { lock.unlock() }
        for (i, d) in devices.enumerated() where d.key == key { delays[i] = min(max(ms, 0), Pcm.maxDelayMs) }
    }

    /// Blocking: runs until `stopped`, or until every speaker has stopped or failed.
    public func run() {
        let group = DispatchGroup()
        for (i, d) in devices.enumerated() {
            group.enter()
            Thread { self.speak(i, d); group.leave() }.start()
        }
        group.wait()
    }

    public func close() {
        server.close()
        Diagnostics.keep(report())
    }

    /// Everything that happened, for working out why a speaker didn't play.
    public func report() -> String {
        var s = ""
        for (i, d) in devices.enumerated() {
            s += "\(i + 1). \(d.name) | \(d.manufacturer) \(d.model) | \(d.ip) | "
            s += d.protocolOrder.map { p in d.protocols[p].map { $0.port > 0 ? "\(p):\($0.port)" : p } ?? p }.joined(separator: ", ")
            s += " | delay \(delay(i)) ms"
            if let f = prefs.forcedRoute(d.key) { s += " | set to \(Route.byId(f)?.label ?? f)" }
            s += "\n"
            lock.lock(); let p = plays[i]; lock.unlock()
            if let p { s += "   says it plays: \(p)\n" }
        }
        return s + log.text
    }

    private func speak(_ i: Int, _ d: Device) {
        let say = { (m: String) in self.onLine(i, "\(d.name): \(m)") }
        let note = { (m: String) in self.log.add("\(d.name): \(m)") }
        do {
            let possible = Route.possible(d)
            guard !possible.isEmpty else { throw DlnaError("this speaker only offers AirPlay, which SpeakerBridge can't send to yet") }
            let forced = Route.byId(prefs.forcedRoute(d.key)).flatMap { possible.contains($0) ? $0 : nil }
            var routes: [Route] = []
            if forced?.cast == true || (forced == nil && possible.contains(.castRoute)) { routes.append(.castRoute) }
            var renderer: RendererControl?
            var failure: String?
            var tried: [String] = []
            var dlnaQueued = false
            var index = 0
            while true {
                if index == routes.count && !dlnaQueued && forced?.cast != true && possible.contains(where: { !$0.cast }) {
                    dlnaQueued = true   // only ask the DLNA side once Cast (if any) hasn't worked
                    let r = try links.renderer(d.dlnaLocation, note)
                    renderer = r
                    let sinks = r.sinks()
                    let audio = sinks.compactMap { s -> String? in
                        let p = s.split(separator: ":", omittingEmptySubsequences: false)
                        return p.count > 2 && p[2].lowercased().hasPrefix("audio") ? String(p[2]) : nil
                    }
                    var seen = Set<String>()
                    let unique = audio.filter { seen.insert($0).inserted }
                    lock.lock(); plays[i] = unique.isEmpty ? "(it didn't say)" : unique.joined(separator: ", "); lock.unlock()
                    var order = Dlna.order(sinks).map { Route(cast: false, variant: $0) }
                    if let remembered = Route.byId(prefs.route(d.key)), !remembered.cast, let at = order.firstIndex(of: remembered) {
                        order.remove(at: at)
                        order.insert(remembered, at: 0)
                    }
                    routes += order.filter { forced == nil || $0 == forced }
                }
                guard index < routes.count, !stopped() else { break }
                let route = routes[index]
                index += 1
                tried.append(route.label)
                note("trying \(route.label)")
                do {
                    if route.cast { try playCast(i, d, say, note) } else { try playDlna(i, d, renderer!, route.variant, say, note) }
                    say("stopped.")
                    return
                } catch let e as NeverPlayed {
                    failure = e.description
                    note("\(route.label) didn't play: \(e.description)")
                }
            }
            if stopped() { say("stopped.") }
            else { say("couldn't stream: \(failure ?? "no way to reach it")" + (tried.count > 1 ? " (tried \(tried.joined(separator: "; ")))" : "")) }
        } catch {
            note("failed: \(error)")
            say("couldn't stream: \(error)")
        }
    }

    private func playCast(_ i: Int, _ d: Device, _ say: @escaping (String) -> Void, _ note: @escaping (String) -> Void) throws {
        let transport: CastTransport
        do { transport = try links.cast(d) } catch { throw NeverPlayed("couldn't connect over Google Cast (\(error))") }
        let monitor = DriftMonitor(timeline: { [weak self] in self?.server.timeline(i) }, say: { say($0); note($0) })
        try CastSession(transport: transport).stream(
            url: server.url(i, .wav), contentType: Variant.wav.contentType, title: Self.title, say: say, stopped: stopped,
            onPlaying: { self.onPlaying(i) }, onPosition: { monitor.sample(Clock.now, $0) }, log: note)
    }

    private func playDlna(_ i: Int, _ d: Device, _ r: RendererControl, _ v: Variant,
                          _ say: @escaping (String) -> Void, _ note: @escaping (String) -> Void) throws {
        say("Starting the stream over DLNA (\(v.label))…")
        var playing = false
        defer { r.stop() }
        do {
            r.stop()   // some renderers only accept a new URL from an idle transport
            try r.setUri(server.url(i, v), contentType: v.contentType, features: v.dlnaFeatures, title: Self.title)
            try r.play()
            let ok = confirm(i, r, note)
            if stopped() { return }
            guard ok else { throw NeverPlayed("it took the stream but didn't play it") }
            playing = true
            prefs.saveRoute(d.key, Route(cast: false, variant: v).id)
            onPlaying(i)
            say("Streaming over DLNA.")
            try hold(i, r, say, note)
        } catch let e as DlnaError {
            if playing { throw e }
            throw NeverPlayed(e.description)
        }
    }

    /// Waits until the speaker really is playing: it says so (when it reports its state) and it has
    /// taken audio steadily for two seconds. False if it reports an error, sits idle without taking
    /// audio, or the time runs out.
    private func confirm(_ i: Int, _ r: RendererControl, _ note: (String) -> Void) -> Bool {
        let st = server.stats(i)
        let start = Clock.now
        var flowingSince = 0.0
        var last = "?"
        while !stopped() {
            let now = Clock.now
            let info = r.transport()
            let state = info?.state ?? ""
            if state != last {
                note("says it is \(state.isEmpty ? "(no answer)" : state) \(info?.status ?? "")".trimmingCharacters(in: .whitespaces))
                last = state
            }
            if info?.status == "ERROR_OCCURRED" { return false }
            flowingSince = !st.flowing(at: now) ? 0 : (flowingSince == 0 ? now : flowingSince)
            if flowingSince != 0 && now - flowingSince >= 2 && (info == nil || state == "PLAYING") { return true }
            if now - start > Self.idleGrace && Self.idleStates.contains(state) && !st.flowing(at: now) { return false }
            if now - start > Self.confirmTimeout {
                note("gave up after \(Int(now - start)) s: \(st.connections) connection(s), \(st.bytes / 1000) kB taken")
                return false
            }
            Thread.sleep(forTimeInterval: 0.4)
        }
        return true
    }

    /// While it plays: reads its position for drift correction, and notices if it stops.
    private func hold(_ i: Int, _ r: RendererControl, _ say: @escaping (String) -> Void, _ note: @escaping (String) -> Void) throws {
        let monitor = DriftMonitor(timeline: { [weak self] in self?.server.timeline(i) }, say: { say($0); note($0) })
        let began = Clock.now
        var answered = false
        var idle = 0
        var nextStateCheck = 0.0
        while !stopped() {
            let wake = Clock.now + Double.random(in: Self.dlnaPoll)   // random gaps: whole-second readings land at every phase
            while !stopped() && Clock.now < wake { Thread.sleep(forTimeInterval: 0.05) }
            if stopped() { return }
            if monitor.enabled {
                let t0 = Clock.now
                let pos = r.position()
                let t1 = Clock.now
                if let pos {
                    answered = true
                    monitor.sample((t0 + t1) / 2, pos.seconds, wholeSeconds: pos.wholeSeconds, halfRtt: (t1 - t0) / 2)
                } else if !answered && t1 - began > DriftMonitor.warmupS {
                    monitor.giveUp("it doesn't report how far it has played")
                }
            }
            if Clock.now >= nextStateCheck {
                nextStateCheck = Clock.now + 3
                let state = r.transport()?.state ?? ""
                idle = Self.idleStates.contains(state) && !server.stats(i).flowing() ? idle + 1 : 0
                if idle >= 2 { throw DlnaError("the speaker stopped the stream (stopped from elsewhere, or it lost the connection)") }
            }
        }
    }
}

/// Streams sync clicks (not music) to speakers: one a second for lining them up by ear, or the
/// uneven pattern for timing them with the microphone. `sent` collects when each click went out.
public final class ClickRun: @unchecked Sendable {
    private let lock = NSLock()
    private var stop = false
    private var _ended = false
    private var _sent: [Double] = []
    public let session: StreamSession
    private let gaps: [Double]
    private let group = DispatchGroup()

    public var ended: Bool { lock.lock(); defer { lock.unlock() }; return _ended }
    public var sent: [Double] { lock.lock(); defer { lock.unlock() }; return _sent }
    private var stopping: Bool { lock.lock(); defer { lock.unlock() }; return stop }

    public init(devices: [Device], prefs: SpeakerPrefs, links: Links, gaps: [Double],
                onLine: @escaping (Int, String) -> Void, onPlaying: @escaping (Int) -> Void = { _ in }) throws {
        self.gaps = gaps
        var stopped: () -> Bool = { true }
        session = try StreamSession(devices: devices, prefs: prefs, links: links, stopped: { stopped() }, onLine: onLine, onPlaying: onPlaying)
        stopped = { [weak self] in self?.stopping ?? true }
    }

    public func start() {
        group.enter()
        Thread {
            Clicks.run(push: { self.session.push($0, captured: $1) }, stopped: { self.stopping }, gaps: self.gaps) { t in
                self.lock.lock(); self._sent.append(t); self.lock.unlock()
            }
            self.group.leave()
        }.start()
        group.enter()
        Thread {
            self.session.run()
            self.lock.lock(); self._ended = true; self.lock.unlock()
            self.group.leave()
        }.start()
    }

    public func close() {
        lock.lock(); stop = true; lock.unlock()
        _ = group.wait(timeout: .now() + 15)
        session.close()
    }
}

/// Something that records the room: the phone's microphone, or a fake one in tests.
public protocol RoomRecorder: AnyObject {
    /// Mono 16-bit samples recorded between two times (Clock), and the time of the first one.
    func between(_ from: Double, _ to: Double) throws -> ([Int16], Double)
    /// Forgets everything recorded so far.
    func clear()
    func close()
}

public struct MicError: Error, CustomStringConvertible {
    public let description: String
    public init(_ d: String) { description = d }
}

/// Lines speakers up with the microphone: measures each in turn, then works out the delays.
public enum MicCalibration {
    /// After a speaker starts: long enough to hear one full pattern however late it plays (0 = automatic).
    public nonisolated(unsafe) static var listenS = 0.0
    public nonisolated(unsafe) static var startTimeout = 80.0

    private final class Undelayed: SpeakerPrefs {
        let p: SpeakerPrefs
        init(_ p: SpeakerPrefs) { self.p = p }
        func delayMs(_ key: String) -> Int { 0 }
        func route(_ key: String) -> String? { p.route(key) }
        func saveRoute(_ key: String, _ id: String) { p.saveRoute(key, id) }
        func forcedRoute(_ key: String) -> String? { p.forcedRoute(key) }
    }

    /// Seconds from the phone to the room for one speaker, with no sync delay applied.
    public static func measure(_ d: Device, prefs: SpeakerPrefs, links: Links, rec: RoomRecorder,
                               cancelled: @escaping () -> Bool, say: @escaping (String) -> Void) throws -> Double {
        let lock = NSLock()
        var playing = false
        var line = ""
        let run = try ClickRun(devices: [d], prefs: Undelayed(prefs), links: links, gaps: Clicks.pattern,
                               onLine: { _, m in lock.lock(); line = m; lock.unlock(); say(m) },
                               onPlaying: { _ in lock.lock(); playing = true; lock.unlock() })
        func isPlaying() -> Bool { lock.lock(); defer { lock.unlock() }; return playing }
        func wait(_ seconds: Double, until: () -> Bool) throws {
            let deadline = Clock.now + seconds
            while !until() && Clock.now < deadline {
                if cancelled() { throw MicError("stopped") }
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
        let from: Double, to: Double
        do {
            defer { run.close() }
            run.start()
            try wait(startTimeout) { isPlaying() || run.ended }
            guard isPlaying() else {
                lock.lock(); let l = line; lock.unlock()
                let why = l.components(separatedBy: ": ").dropFirst().joined(separator: ": ")
                throw MicError(why.isEmpty ? "it didn't start playing" : why)
            }
            from = Clock.now
            try wait(listenS > 0 ? listenS : MicTiming.maxLatencyS + Clicks.pattern.reduce(0, +)) { run.ended }
            to = Clock.now
        }
        let (samples, t0) = try rec.between(from, to)
        rec.clear()
        guard let lag = MicTiming.match(sent: run.sent, heard: MicTiming.onsets(samples, rate: MicTiming.rate, t0: t0)) else {
            throw MicError("the microphone couldn't pick out its clicks. Turn it up, bring the phone closer or quieten the room, then try again")
        }
        return lag
    }

    /// Measures every speaker and works out the delays that line them up. Returns (device key ->
    /// delay ms, what went wrong with speakers that couldn't be measured).
    public static func calibrate(_ devices: [Device], prefs: SpeakerPrefs, links: Links, recorder: () throws -> RoomRecorder,
                                 cancelled: @escaping () -> Bool, say: @escaping (String) -> Void) throws -> ([String: Int], [String]) {
        var latency: [String: Double] = [:]
        var problems: [String] = []
        let rec = try recorder()
        defer { rec.close() }
        for d in devices {
            if cancelled() { throw MicError("stopped") }
            say("\(d.name): playing clicks and listening…")
            do {
                let l = try measure(d, prefs: prefs, links: links, rec: rec, cancelled: cancelled, say: say)
                latency[d.key] = l
                say("\(d.name): heard \(Int((l * 1000).rounded())) ms after it was sent.")
            } catch let e as MicError {
                if cancelled() { throw e }
                problems.append("\(d.name): \(e.description)")
            }
            Thread.sleep(forTimeInterval: 1)   // let its last clicks die away before the next speaker
        }
        return (MicTiming.delays(for: latency), problems)
    }
}

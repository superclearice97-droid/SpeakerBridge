import SwiftUI
import UIKit
import SpeakerBridgeCore

/// Everything the screen shows and does. Network and audio work runs on background threads;
/// results come back to the main thread.
@MainActor
final class AppModel: ObservableObject {
    @Published var devices: [Device] = []
    @Published var scanning = false
    @Published var scanNote: String?
    @Published var picked: Set<String> = []
    @Published var delays: [String: Int] = [:]
    @Published var forced: [String: String] = [:]
    @Published var verified: Set<String> = []
    @Published var streaming = false
    @Published var streamLines: [String] = []
    @Published var tracks: [URL] = []
    @Published var trackIndex: Int?
    @Published var musicPlaying = false
    @Published var position = 0.0
    @Published var duration = 0.0
    @Published var musicNote: String?
    @Published var lab = ""            // "", "clicks", "mic", "test"
    @Published var labLines: [String] = []

    let store = Store()
    let compat: Compat
    private var session: StreamSession?
    private var player: MusicPlayer?
    private var stopFlag = Flag()
    private var labStop = Flag()
    private var clickRun: ClickRun?

    static let links = Links(cast: { d in try CastTLSTransport(host: d.ip, port: d.castPort ?? 8009) })

    init() {
        let url = Bundle.main.url(forResource: "compatibility", withExtension: "json")!
        compat = try! Compat(json: Data(contentsOf: url))
        verified = store.verified
        Diagnostics.header = "App \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "?") · iOS \(UIDevice.current.systemVersion) · \(UIDevice.current.model)"
        loadTracks()
        scan()
    }

    var pickedDevices: [Device] { devices.filter { picked.contains($0.key) && $0.canPlay } }

    // ------------------------------------------------------------------ discovery

    func scan() {
        guard !scanning else { return }
        scanning = true
        scanNote = nil
        let compat = compat, verified = verified
        Thread {
            let types = Array(compat.mdnsTypes.keys)
            let me = BonjourBrowser.wifiAddress()
            var upnp: [UpnpFound] = []
            let group = DispatchGroup()   // Bonjour and the DLNA search run at the same time
            var bonjour: [BonjourService] = []
            group.enter()
            Thread { bonjour = BonjourBrowser.browse(types); group.leave() }.start()
            if let me {
                group.enter()
                Thread { upnp = Discovery.describe(Discovery.ssdpSweep(Ssdp.sweep(around: me))); group.leave() }.start()
            }
            group.wait()
            let found = Discovery.merge(bonjour, upnp, compat: compat, verified: verified)
            DispatchQueue.main.async {
                self.devices = found
                self.delays = Dictionary(uniqueKeysWithValues: found.map { ($0.key, self.store.delayMs($0.key)) }.filter { $0.1 != 0 })
                self.forced = Dictionary(uniqueKeysWithValues: found.compactMap { d in self.store.forcedRoute(d.key).map { (d.key, $0) } })
                self.scanning = false
                if me == nil { self.scanNote = "This iPhone doesn't seem to be on Wi-Fi. Join the same Wi-Fi as your speakers, then scan again." }
                else if found.isEmpty {
                    self.scanNote = "No speakers found. Check the speakers are on, that this iPhone is on the same Wi-Fi, and that " +
                        "SpeakerBridge is allowed to find devices (Settings → SpeakerBridge → Local Network)."
                }
            }
        }.start()
    }

    func togglePicked(_ d: Device) {
        if picked.contains(d.key) { picked.remove(d.key) } else { picked.insert(d.key) }
    }

    func toggleVerified(_ d: Device) {
        let on = !verified.contains(d.key)
        store.setVerified(d.key, on)
        verified = store.verified
        compat.classify(d, verified: verified)
        objectWillChange.send()
    }

    // ------------------------------------------------------------------ sync settings

    func changeDelay(_ d: Device, by ms: Int) {
        let v = min(max((delays[d.key] ?? 0) + ms, 0), Pcm.maxDelayMs)
        store.setDelay(d.key, v)
        delays[d.key] = v == 0 ? nil : v
        session?.setDelay(d.key, v)
        clickRun?.session.setDelay(d.key, v)
    }

    /// Steps a speaker through "work it out" and each way it could be reached. Applies from the next start.
    func cycleRoute(_ d: Device) {
        let options: [String?] = [nil] + Route.possible(d).map(\.id)
        let i = options.firstIndex { $0 == forced[d.key] } ?? 0
        let next = options[(i + 1) % options.count]
        store.setForcedRoute(d.key, next)
        forced[d.key] = next
    }

    // ------------------------------------------------------------------ music

    static var musicFolder: URL {
        let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return u
    }

    func loadTracks() {
        let exts: Set<String> = ["mp3", "m4a", "aac", "wav", "aif", "aiff", "caf", "flac", "alac", "mp4"]
        let files = (try? FileManager.default.contentsOfDirectory(at: Self.musicFolder, includingPropertiesForKeys: nil)) ?? []
        tracks = files.filter { exts.contains($0.pathExtension.lowercased()) }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// Copies files the user picked into the app's own folder (visible in the Files app as
    /// "On My iPhone › SpeakerBridge"), so they can be played any time.
    func importFiles(_ urls: [URL]) {
        for u in urls {
            let ok = u.startAccessingSecurityScopedResource()
            defer { if ok { u.stopAccessingSecurityScopedResource() } }
            let dest = Self.musicFolder.appendingPathComponent(u.lastPathComponent)
            try? FileManager.default.removeItem(at: dest)
            do { try FileManager.default.copyItem(at: u, to: dest) } catch { musicNote = "Couldn't add \(u.lastPathComponent): \(error.localizedDescription)" }
        }
        loadTracks()
    }

    func removeTrack(_ u: URL) {
        try? FileManager.default.removeItem(at: u)
        loadTracks()
    }

    func play(_ i: Int) {
        if let player { player.send(.play(i)) } else { startStreaming(at: i) }
    }

    func pauseResume() { player?.send(musicPlaying ? .pause : .resume) }
    func next() { player?.send(.next) }
    func previous() { player?.send(.previous) }

    // ------------------------------------------------------------------ streaming

    func startStreaming(at track: Int? = nil) {
        let devices = pickedDevices
        guard !streaming, lab.isEmpty, !devices.isEmpty else { return }
        streaming = true
        streamLines = devices.map { "\($0.name): starting…" }
        musicNote = nil
        stopFlag = Flag()
        let flag = stopFlag, store = store
        UIApplication.shared.isIdleTimerDisabled = true   // iPhone suspends apps in the background: keep the screen on
        let player = MusicPlayer(tracks: tracks)
        self.player = player
        player.onChange = { [weak self] index, playing, position, duration, problem in
            DispatchQueue.main.async {
                self?.trackIndex = index; self?.musicPlaying = playing; self?.position = position; self?.duration = duration
                if let problem { self?.musicNote = problem }
            }
        }
        Thread {
            var error: String?
            do {
                let s = try StreamSession(devices: devices, prefs: store, links: Self.links, stopped: { flag.value }, onLine: { [weak self] i, line in
                    DispatchQueue.main.async { if let self, i < self.streamLines.count { self.streamLines[i] = line } }
                })
                DispatchQueue.main.async { self.session = s }
                let feeder = Thread { player.run(push: { s.push($0, captured: $1) }, startAt: track) }
                feeder.start()
                s.run()   // ends on Stop, or once every speaker has stopped or failed
                flag.value = true
                player.stop()
                s.close()
            } catch let e {
                error = "Couldn't stream: \(e)"
                player.stop()
            }
            DispatchQueue.main.async {
                self.session = nil
                self.player = nil
                self.streaming = false
                self.musicPlaying = false
                UIApplication.shared.isIdleTimerDisabled = false
                if let error { self.streamLines = [error] }
            }
        }.start()
    }

    func stopStreaming() { stopFlag.value = true }

    // ------------------------------------------------------------------ in step, and checks

    private func labLine(_ i: Int, _ line: String) {
        DispatchQueue.main.async { if i < self.labLines.count { self.labLines[i] = line } }
    }

    /// A click every second on the picked speakers, for lining them up by ear (or stops it).
    func toggleClicks() {
        if lab == "clicks" { labStop.value = true; return }
        let devices = pickedDevices
        guard lab.isEmpty, !streaming, !devices.isEmpty else { return }
        lab = "clicks"
        labLines = devices.map { "\($0.name): starting…" }
        labStop = Flag()
        let stop = labStop, store = store
        UIApplication.shared.isIdleTimerDisabled = true
        Thread {
            do {
                let run = try ClickRun(devices: devices, prefs: store, links: Self.links, gaps: Clicks.everySecond,
                                       onLine: { [weak self] i, l in self?.labLine(i, l) })
                DispatchQueue.main.async { self.clickRun = run }
                run.start()
                while !stop.value && !run.ended { Thread.sleep(forTimeInterval: 0.1) }
                run.close()
            } catch {
                DispatchQueue.main.async { self.labLines = ["Couldn't play the clicks: \(error)"] }
            }
            DispatchQueue.main.async { self.clickRun = nil; self.lab = ""; UIApplication.shared.isIdleTimerDisabled = false }
        }.start()
    }

    /// The test chime on the picked speakers, once each is playing.
    func testSound() {
        let devices = pickedDevices
        guard lab.isEmpty, !streaming, !devices.isEmpty else { return }
        lab = "test"
        labLines = devices.map { "\($0.name): starting…" }
        let store = store
        Thread {
            let chime = Chime.pcm()
            let playing = Flag()
            let done = Flag()
            do {
                let s = try StreamSession(devices: devices, prefs: store, links: Self.links, stopped: { done.value },
                                          onLine: { [weak self] i, l in self?.labLine(i, l) }, onPlaying: { _ in playing.value = true })
                Thread {
                    let start = Clock.now
                    var n = 0, chimeAt: Int?
                    while !done.value {
                        if chimeAt == nil && playing.value { chimeAt = n + 50 }   // a second after the first speaker starts
                        var c = Data(count: Pcm.chunk)
                        if let at = chimeAt, n >= at {
                            let off = (n - at) * Pcm.chunk
                            if off < chime.count { c = chime.subdata(in: off..<min(off + Pcm.chunk, chime.count)); c.append(Data(count: Pcm.chunk - c.count)) }
                            if off > chime.count + 4 * Pcm.bytesPerSecond { done.value = true }   // heard, and the speakers' buffers drained
                        }
                        s.push(c, captured: Clock.now)
                        n += 1
                        if n > 50 * 40 { done.value = true }   // never more than 40 s
                        Clock.sleep(until: start + Double(n) * 0.02)
                    }
                }.start()
                s.run()
                done.value = true
                s.close()
            } catch {
                DispatchQueue.main.async { self.labLines = ["Couldn't play the test sound: \(error)"] }
            }
            DispatchQueue.main.async { self.lab = "" }
        }.start()
    }

    /// Lines the picked speakers up with the microphone. Call only once the user has agreed.
    func lineUpWithMicrophone() {
        let devices = pickedDevices
        guard lab.isEmpty, !streaming, devices.count >= 2 else { return }
        lab = "mic"
        labLines = ["Getting ready…"]
        labStop = Flag()
        let stop = labStop, store = store
        UIApplication.shared.isIdleTimerDisabled = true
        Thread {
            var result: [String] = []
            do {
                let (delays, problems) = try MicCalibration.calibrate(devices, prefs: store, links: Self.links, recorder: { try MicRecorder() },
                    cancelled: { stop.value }, say: { [weak self] l in DispatchQueue.main.async { self?.labLines = Array(((self?.labLines ?? []) + [l]).suffix(6)) } })
                if delays.count < 2 {
                    result.append("Couldn't measure enough speakers to line them up. Delays not changed.")
                } else {
                    for (k, ms) in delays { store.setDelay(k, ms) }
                    result.append("Lined up and saved: " + devices.filter { delays[$0.key] != nil }.map { "\($0.name) \(delays[$0.key]!) ms" }.joined(separator: ", ") + ".")
                    DispatchQueue.main.async { for (k, ms) in delays { self.delays[k] = ms == 0 ? nil : ms } }
                }
                result += problems.map { "Not measured: \($0)" }
            } catch let e as MicError {
                result = [e.description == "stopped" ? "Stopped. Delays not changed." : "Couldn't line the speakers up: \(e.description)."]
            } catch {
                result = ["Couldn't line the speakers up: \(error)."]
            }
            DispatchQueue.main.async { self.labLines = result; self.lab = ""; UIApplication.shared.isIdleTimerDisabled = false }
        }.start()
    }

    func stopLab() { labStop.value = true }

    /// What recent streams and line-ups did, for working out why a speaker didn't play.
    func report() -> String {
        [Diagnostics.text, (session ?? clickRun?.session).map { "Still running:\n" + $0.report() }].compactMap { $0 }.joined(separator: "\n\n")
    }
}

/// A thread-safe true/false.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var v = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return v }
        set { lock.lock(); v = newValue; lock.unlock() }
    }
}

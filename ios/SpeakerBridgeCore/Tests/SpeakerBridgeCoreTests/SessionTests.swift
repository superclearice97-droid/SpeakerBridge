import Foundation
import XCTest
@testable import SpeakerBridgeCore

/// Whole sessions against fake speakers: picky TVs, mixed brands, drift, the microphone.
final class SessionTests: XCTestCase {
    let lock = NSLock()
    var lines: [String] = []
    func said(_ text: String) -> Bool { lock.lock(); defer { lock.unlock() }; return lines.contains { $0.contains(text) } }
    func allLines() -> [String] { lock.lock(); defer { lock.unlock() }; return lines }

    override func setUp() {
        StreamSession.confirmTimeout = 5
        StreamSession.idleGrace = 0.8
    }

    override func tearDown() {
        StreamSession.confirmTimeout = 15
        StreamSession.idleGrace = 5
        StreamSession.dlnaPoll = 0.5...1.5
        CastSession.pollInterval = 2
        CastSession.playTimeout = 15
        DriftMonitor.warmupS = 8
        DriftMonitor.maxPpm = 1000
        DriftMonitor.preciseMaxSpreadS = 0.03
        MicCalibration.listenS = 0
        MicTiming.maxLatencyS = 5
        Clicks.pattern = [0.56, 0.86, 0.66, 1.06, 0.76, 0.96, 0.60, 0.90]
    }

    /// Streams sync clicks to `devices` for `seconds`; returns the session's report.
    @discardableResult
    func clicks(_ devices: [Device], prefs: SpeakerPrefs = MapPrefs(), links l: Links, seconds: Double = 3,
                during: (ClickRun) -> Void = { _ in }) throws -> String {
        let run = try ClickRun(devices: devices, prefs: prefs, links: l, gaps: Clicks.everySecond,
                               onLine: { [weak self] _, line in self?.lock.lock(); self?.lines.append(line); self?.lock.unlock() })
        run.start()
        let end = Clock.now + seconds
        during(run)
        while Clock.now < end && !run.ended { Thread.sleep(forTimeInterval: 0.05) }
        run.close()
        return run.session.report()
    }

    // ------------------------------------------------------------ the stream server

    func open(_ url: String, method: String = "GET") throws -> (Int32, String) {
        let u = URL(string: url)!
        let c = try Net.connect(u.host!, u.port!)
        Net.writeAll(c, Data("\(method) \(u.path) HTTP/1.1\r\nHost: x\r\nRange: bytes=0-\r\nUser-Agent: TestTV/1.0\r\n\r\n".utf8))
        return (c, Net.readHead(c) ?? "")
    }

    func testTheServerOffersEachFormAndOnlyAtTheSecretAddress() throws {
        let server = try LiveStreamServer(bindIp: "127.0.0.1", name: { _ in "Lounge TV" })
        defer { server.close() }
        let (c1, wav) = try open(server.url(0, .wav))
        XCTAssertTrue(wav.hasPrefix("HTTP/1.0 200") && wav.contains("Content-Type: audio/wav\r\n") && !wav.contains("Content-Length"))
        XCTAssertTrue(wav.contains("transferMode.dlna.org: Streaming"))
        XCTAssertEqual(Net.readExact(c1, 44), Pcm.wavHeader())
        Net.closeSocket(c1)
        let (c2, l16) = try open(server.url(1, .l16), method: "HEAD")
        XCTAssertTrue(l16.contains("Content-Type: audio/L16;rate=48000;channels=2") && l16.contains("DLNA.ORG_PN=LPCM"))
        Net.closeSocket(c2)
        let (c3, sized) = try open(server.url(2, .wavSized), method: "HEAD")
        XCTAssertTrue(sized.contains("Content-Length: \(Variant.sizedLength)"))
        Net.closeSocket(c3)
        let good = server.url(3, .wav)
        let token = URL(string: good)!.pathComponents[1]
        XCTAssertEqual(token.count, 16)
        for bad in [good.replacingOccurrences(of: token, with: String(repeating: "0", count: 16)),
                    good.replacingOccurrences(of: "/live/", with: "/other/"), good.replacingOccurrences(of: "/\(token)", with: "")] {
            let (c, head) = try open(bad)
            Net.closeSocket(c)
            XCTAssertTrue(head.hasPrefix("HTTP/1.0 404"), bad)
        }
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertFalse(server.log.text.contains(token))   // the secret never reaches the report
        XCTAssertTrue(server.log.text.contains("Lounge TV asked HEAD L16 HTTP/1.1"))
        XCTAssertTrue(server.log.text.contains("User-Agent: TestTV/1.0"))
    }

    func testLiveAudioArrivesAndStatsShowIt() throws {
        let server = try LiveStreamServer(bindIp: "127.0.0.1")
        defer { server.close() }
        let (c, _) = try open(server.url(1, .l16))
        let alive = Flag(true)
        Thread {
            var k = 1
            while alive.value { server.push(numbered(k)); k += 1; Thread.sleep(forTimeInterval: 0.02) }
        }.start()
        let got = Net.readExact(c, Pcm.chunk * 5)!
        let ids = chunkIds(frames(Pcm.swapped(got)))
        XCTAssertEqual(ids.count, 5)
        XCTAssertTrue(server.stats(1).flowing())
        XCTAssertFalse(server.stats(0).flowing())
        Net.closeSocket(c)
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertFalse(server.stats(1).flowing())   // it hung up
        alive.value = false
    }

    // ------------------------------------------------------------ picky speakers

    func testATvThatOnlyPlaysRawL16GetsItFirstTime() throws {
        // What LG webOS TVs are reported to need: uncompressed audio only as audio/L16.
        let tv = FakeRenderer { mime, _ in mime.hasPrefix("audio/L16") }
        let prefs = MapPrefs()
        try clicks([tv.device("Lounge TV")], prefs: prefs, links: links(renderers: ["Lounge TV": tv]))
        XCTAssertEqual(tv.offered, ["audio/L16;rate=48000;channels=2|live"])
        XCTAssertTrue(tv.player.contentType.hasPrefix("audio/L16"))
        XCTAssertGreaterThanOrEqual(tv.player.heard.count, 1)   // it really played the clicks
        XCTAssertTrue(said("Lounge TV: Streaming over DLNA."), "\(allLines())")
        XCTAssertEqual(prefs.routes["dlna:Lounge TV"], "dlna:L16")
        XCTAssertEqual(tv.actions.last, "Stop")
    }

    func testASpeakerThatOnlyPlaysWavIsFoundByTryingAndRememberedNextTime() throws {
        let prefs = MapPrefs()
        let first = FakeRenderer { mime, _ in mime == "audio/wav" }
        try clicks([first.device("Den")], prefs: prefs, links: links(renderers: ["Den": first]), seconds: 6)
        XCTAssertEqual(first.offered, ["audio/L16;rate=48000;channels=2|live", "audio/wav|live"])
        XCTAssertTrue(said("Den: Streaming over DLNA."), "\(allLines())")
        XCTAssertFalse(first.player.heard.isEmpty)
        XCTAssertEqual(prefs.routes["dlna:Den"], "dlna:WAV")

        let again = FakeRenderer { mime, _ in mime == "audio/wav" }
        try clicks([again.device("Den")], prefs: prefs, links: links(renderers: ["Den": again]))
        XCTAssertEqual(again.offered, ["audio/wav|live"])   // straight to what worked
    }

    func testASpeakerThatNeedsALengthGetsOne() throws {
        let picky = FakeRenderer { _, sized in sized }
        try clicks([picky.device()], links: links(renderers: ["Fake TV": picky]), seconds: 8)
        XCTAssertEqual(picky.offered.last, "audio/L16;rate=48000;channels=2|sized")
        XCTAssertEqual(picky.player.contentLength, "\(Variant.sizedLength)")
        XCTAssertTrue(said("Streaming over DLNA."))
    }

    func testATypeRefusedOutrightMovesStraightToTheNext() throws {
        let t0 = Clock.now
        let strict = FakeRenderer(rejects: { $0.hasPrefix("audio/L16") })
        try clicks([strict.device()], links: links(renderers: ["Fake TV": strict]))
        XCTAssertEqual(strict.offered.last, "audio/wav|live")
        XCTAssertTrue(said("Streaming over DLNA."))
        XCTAssertLessThan(Clock.now - t0, 6)
    }

    func testWhatTheSpeakerSaysItPlaysDecidesTheOrder() throws {
        let tv = FakeRenderer(sinks: ["http-get:*:audio/mpeg:*", "http-get:*:audio/x-wav:*", "http-get:*:video/mp4:*"])
        let report = try clicks([tv.device()], links: links(renderers: ["Fake TV": tv]))
        XCTAssertEqual(tv.offered.first, "audio/wav|live")
        XCTAssertTrue(report.contains("says it plays: audio/mpeg, audio/x-wav"), report)
    }

    func testASpeakerThatPlaysNothingIsReportedHonestly() throws {
        let dud = FakeRenderer { _, _ in false }
        try clicks([dud.device("Old Receiver")], links: links(renderers: ["Old Receiver": dud]), seconds: 9)
        XCTAssertEqual(dud.offered.count, 4)
        XCTAssertFalse(said("Streaming"))
        let last = allLines().last { $0.contains("Old Receiver") } ?? ""
        XCTAssertTrue(last.contains("couldn't stream: it took the stream but didn't play it"), last)
        XCTAssertTrue(last.contains("tried DLNA, L16; DLNA, WAV; DLNA, L16 with a length; DLNA, WAV with a length"), last)
        XCTAssertEqual(dud.actions.last, "Stop")   // and its player isn't left sitting open
    }

    func testWhenCastFailsTheSameSpeakerIsReachedOverDlna() throws {
        let dlna = FakeRenderer()
        let cast = FakeCast(refusesLaunch: true)
        let both = dlna.device("Soundbar")
        both.add(ProtocolHit("googlecast", port: 8009))
        let report = try clicks([both], links: links(casts: ["Soundbar": cast], renderers: ["Soundbar": dlna]))
        XCTAssertTrue(cast.events.contains("LAUNCH"))
        XCTAssertTrue(said("Soundbar: Streaming over DLNA."), "\(allLines())")
        XCTAssertFalse(dlna.player.heard.isEmpty)
        XCTAssertTrue(report.contains("Google Cast didn't play"), report)
    }

    func testATvThatLoadsPausedIsToldToPlay() throws {
        let tv = FakeCast(loadState: "PAUSED")
        try clicks([tv.device("TV")], links: links(casts: ["TV": tv]))
        XCTAssertTrue(tv.events.contains("PLAY"))
        XCTAssertEqual(tv.playSessionId, 7)
        XCTAssertTrue(said("TV: Streaming."))
        XCTAssertTrue(tv.events.contains("STOP"))
    }

    func testACastTvThatNeverPlaysIsNotCalledStreaming() throws {
        CastSession.playTimeout = 1.5
        let tv = FakeCast(loadState: "PAUSED", playsOnPlay: false)
        try clicks([tv.device("TV")], links: links(casts: ["TV": tv]), seconds: 5)
        XCTAssertFalse(said("TV: Streaming."))
        XCTAssertTrue(said("won't play it (it stayed paused)"), "\(allLines())")
        XCTAssertTrue(tv.events.contains("STOP"))   // its player is closed, so the TV doesn't sit on a paused screen
    }

    func testARoutePickedByHandIsTheOnlyOneTried() throws {
        let tv = FakeRenderer()
        try clicks([tv.device()], prefs: MapPrefs(forced: ["dlna:Fake TV": "dlna:WAV_SIZED"]), links: links(renderers: ["Fake TV": tv]))
        XCTAssertEqual(tv.offered, ["audio/wav|sized"])
    }

    func testASpeakerStoppedFromItsOwnRemoteIsNoticed() throws {
        let tv = FakeRenderer()
        try clicks([tv.device("Lounge TV")], links: links(renderers: ["Lounge TV": tv]), seconds: 14) { run in
            while !self.said("Streaming over DLNA.") { Thread.sleep(forTimeInterval: 0.05) }
            Thread.sleep(forTimeInterval: 1)
            tv.player.stop()
            tv.setState("STOPPED")
            while !run.ended { Thread.sleep(forTimeInterval: 0.05) }
        }
        XCTAssertTrue(said("Lounge TV: couldn't stream: the speaker stopped the stream"), "\(allLines())")
    }

    // ------------------------------------------------------------ together, in step

    func testMixedSpeakersWithTheirDelaysPlayTogether() throws {
        let nest = FakePlayer(buffer: 0.3), tvPlayer = FakePlayer(buffer: 1.0)
        let c = FakeCast(player: nest), r = FakeRenderer(player: tvPlayer)
        let report = try clicks([c.device(), r.device()], prefs: MapPrefs(delays: ["cast:Fake Nest": 700]),
                                links: links(casts: ["Fake Nest": c], renderers: ["Fake TV": r]), seconds: 5)
        XCTAssertTrue(said("Fake Nest: Streaming.") && said("Fake TV: Streaming over DLNA."), "\(allLines())")
        let pairs = nest.heard.flatMap { a in tvPlayer.heard.filter { abs(a - $0) < 0.5 }.map { (a, $0) } }
        XCTAssertGreaterThanOrEqual(pairs.count, 2, "\(nest.heard) \(tvPlayer.heard)")
        for (a, b) in pairs { XCTAssertLessThan(abs(a - b), 0.03) }   // undelayed they'd be 700 ms apart
        XCTAssertTrue(c.events.contains("STOP"))
        XCTAssertTrue(report.contains("1. Fake Nest") && report.contains("delay 700 ms") && report.contains("2. Fake TV"), report)
        XCTAssertTrue(report.contains("Fake TV asked GET L16") && report.contains("Fake Nest asked GET WAV"), report)
    }

    func testADelayChangedWhilePlayingMovesThatSpeaker() throws {
        let p = FakePlayer()
        let c = FakeCast(player: p)
        try clicks([c.device()], links: links(casts: ["Fake Nest": c]), seconds: 6) { run in
            Thread.sleep(forTimeInterval: 2.6)
            run.session.setDelay("cast:Fake Nest", 250)
        }
        let heard = p.heard
        let gaps = zip(heard.dropFirst(), heard).map { $0 - $1 }
        XCTAssertTrue(gaps.contains { abs($0 - 1.25) < 0.02 }, "\(gaps)")   // one click arrives 250 ms late
        XCTAssertGreaterThanOrEqual(gaps.filter { abs($0 - 1.0) < 0.02 }.count, gaps.count - 1)
    }

    func fasterDrift() {
        // A 2% clock error instead of 50 ppm, so the test takes seconds, not hours.
        CastSession.pollInterval = 0.1
        StreamSession.dlnaPoll = 0.03...0.08
        DriftMonitor.warmupS = 1
        DriftMonitor.maxPpm = 50000
        DriftMonitor.preciseMaxSpreadS = 0.1
    }

    /// Seconds between clicks as the speaker played them, after the starting point is taken. A
    /// correction that skips audio can land on a click and drop it, so clicks are counted by elapsed time.
    func interval(_ p: FakePlayer) -> Double {
        let heard = p.heard.filter { $0 - p.tStart > 3 }
        let span = heard.last! - heard.first!
        return span / span.rounded()
    }

    func testDriftIsCorrectedOnALiveCastSpeaker() throws {
        fasterDrift()
        let fast = FakePlayer(ppm: 20000)   // plays 2% fast: 20 ms a second
        let c = FakeCast(player: fast)
        try clicks([c.device()], links: links(casts: ["Fake Nest": c]), seconds: 9)
        XCTAssertTrue(c.events.contains("GET_STATUS"))
        XCTAssertEqual(interval(fast), 1.0, accuracy: 0.006)   // uncorrected it would be 0.980
        XCTAssertTrue(allLines().contains { $0.contains("Nudged +") && $0.contains("fast") }, "\(allLines())")
    }

    func testDriftIsCorrectedOnACastSpeakerWhoseRepliesAreSometimesHeldUp() throws {
        fasterDrift()
        let fast = FakePlayer(ppm: 20000)
        let c = FakeCast(player: fast, slowReplies: true)
        try clicks([c.device()], links: links(casts: ["Fake Nest": c]), seconds: 9)
        XCTAssertEqual(interval(fast), 1.0, accuracy: 0.006)   // a late reply taken as current would over-correct
    }

    func testDriftIsCorrectedOnALiveDlnaSpeaker() throws {
        fasterDrift()
        let slow = FakePlayer(ppm: -20000)
        let r = FakeRenderer(player: slow, wholeSeconds: false)
        try clicks([r.device()], links: links(renderers: ["Fake TV": r]), seconds: 9)
        XCTAssertEqual(interval(slow), 1.0, accuracy: 0.006)   // uncorrected it would be 1.020
        XCTAssertTrue(allLines().contains { $0.contains("Nudged -") && $0.contains("slow") }, "\(allLines())")
    }

    func testADlnaSpeakerThatWontSayWhereItIsIsLeftAlone() throws {
        StreamSession.dlnaPoll = 0.05...0.1
        DriftMonitor.warmupS = 0.5
        let r = FakeRenderer(reportsPosition: false)
        try clicks([r.device()], links: links(renderers: ["Fake TV": r]), seconds: 4)
        XCTAssertTrue(said("it doesn't report how far it has played"), "\(allLines())")
        XCTAssertTrue(said("Streaming over DLNA."))
    }

    // ------------------------------------------------------------ the microphone

    func quickMic() {
        Clicks.pattern = [0.30, 0.50, 0.40, 0.62, 0.36, 0.54]
        MicTiming.maxLatencyS = 1.5
        MicCalibration.listenS = 4.5
    }

    func testMicrophoneCalibrationLinesMixedSpeakersUp() throws {
        quickMic()
        let nest = FakePlayer(buffer: 0.3), tvPlayer = FakePlayer(buffer: 1.0)
        let c = FakeCast(player: nest), r = FakeRenderer(player: tvPlayer)
        let room = FakeRoom([(nest, 0.8), (tvPlayer, 0.1)])   // one loud and near, one quiet and far
        let prefs = MapPrefs(delays: ["cast:Fake Nest": 450])  // an old delay must not skew the measurement
        let (delays, problems) = try MicCalibration.calibrate([c.device(), r.device()], prefs: prefs,
            links: links(casts: ["Fake Nest": c], renderers: ["Fake TV": r]), recorder: { room }, cancelled: { false },
            say: { [weak self] l in self?.lock.lock(); self?.lines.append(l); self?.lock.unlock() })
        XCTAssertEqual(problems, [], "\(allLines())")
        XCTAssertEqual(delays["dlna:Fake TV"], 0)                                    // the slowest stays at 0
        XCTAssertEqual(Double(delays["cast:Fake Nest"] ?? -1), 700, accuracy: 25)    // 1.0 s vs 0.3 s of buffering
        XCTAssertEqual(room.cleared, 2)                                              // cleared after each speaker
        XCTAssertTrue(room.closed)
    }

    func testASpeakerTheMicrophoneCannotHearIsReportedAndTheRestStillMeasured() throws {
        quickMic()
        let nest = FakePlayer(), tvPlayer = FakePlayer()
        let c = FakeCast(player: nest), r = FakeRenderer(player: tvPlayer)
        let room = FakeRoom([(nest, 0.5), (tvPlayer, 0.0)])   // the TV is muted
        let (delays, problems) = try MicCalibration.calibrate([c.device(), r.device()], prefs: MapPrefs(),
            links: links(casts: ["Fake Nest": c], renderers: ["Fake TV": r]), recorder: { room }, cancelled: { false }, say: { _ in })
        XCTAssertEqual(Set(delays.keys), ["cast:Fake Nest"])
        XCTAssertTrue(problems.count == 1 && problems[0].hasPrefix("Fake TV: the microphone couldn't pick out its clicks"), "\(problems)")
    }

    func testCancellingStopsListeningStraightAway() throws {
        let c = FakeCast()
        let room = FakeRoom([])
        let t0 = Clock.now
        let cancelled = Flag(false)
        Thread { Thread.sleep(forTimeInterval: 1.5); cancelled.value = true }.start()
        XCTAssertThrowsError(try MicCalibration.calibrate([c.device()], prefs: MapPrefs(), links: links(casts: ["Fake Nest": c]),
                                                         recorder: { room }, cancelled: { cancelled.value },
                                                         say: { _ in })) { e in
            XCTAssertEqual((e as? MicError)?.description, "stopped")
        }
        XCTAssertLessThan(Clock.now - t0, 5)
        XCTAssertTrue(room.closed)
    }
}

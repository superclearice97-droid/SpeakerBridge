import Foundation
import XCTest
@testable import SpeakerBridgeCore

final class WireTests: XCTestCase {
    func testCastMessageMatchesProtobufLayout() {
        let b = CastWire.encode(source: "sender-0", dest: "receiver-0", namespace: "ns", payload: "{}")
        var expected: [UInt8] = [0x08, 0x00, 0x12, 8]
        expected += Array("sender-0".utf8)
        expected += [0x1a, 10]
        expected += Array("receiver-0".utf8)
        expected += [0x22, 2]
        expected += Array("ns".utf8)
        expected += [0x28, 0x00, 0x32, 2]
        expected += Array("{}".utf8)
        XCTAssertEqual([UInt8](b), expected)   // byte for byte what the Android and Linux senders send
    }

    func testCastMessageRoundTripsLongPayload() throws {
        let payload = "{\"type\":\"LOAD\",\"x\":\"" + String(repeating: "a", count: 300) + "\"}"
        let m = try CastWire.decode(CastWire.encode(source: "sender-0", dest: "web-5", namespace: CastWire.nsMedia, payload: payload))
        XCTAssertEqual(m, CastWire.Message(source: "sender-0", dest: "web-5", namespace: CastWire.nsMedia, payload: payload))
    }

    func testGarbageIsRefusedNotCrashedOn() {
        XCTAssertThrowsError(try CastWire.decode(Data([0x12, 0x7f, 0x41])))
        XCTAssertThrowsError(try CastWire.decode(Data([0x0b])))
    }

    func testWavHeaderDescribesEndless48kStereo() {
        let h = [UInt8](Pcm.wavHeader())
        XCTAssertEqual(h.count, 44)
        XCTAssertEqual(String(decoding: h[0..<4], as: UTF8.self), "RIFF")
        XCTAssertEqual(Array(h[4..<8]), [0xff, 0xff, 0xff, 0xff])
        XCTAssertEqual(h[22], 2)                                       // channels
        let rate = UInt32(h[24]) | (UInt32(h[25]) << 8) | (UInt32(h[26]) << 16)
        XCTAssertEqual(rate, 48000)
    }

    func testFadesAndLoudness() {
        let loud = Data((0..<Pcm.chunk).map { $0 % 2 == 0 ? 0x00 : 0x40 })   // every sample 16384
        func sample(_ b: Data, _ frame: Int) -> Int { let a = [UInt8](b); return Int(Int16(bitPattern: UInt16(a[frame * 4]) | UInt16(a[frame * 4 + 1]) << 8)) }
        let last = Pcm.chunk / 4 - 1
        XCTAssertTrue(sample(Pcm.fade(loud, out: true), last) < 400 && sample(Pcm.fade(loud, out: true), 0) == 16384)
        XCTAssertTrue(sample(Pcm.fade(loud, out: false), 0) < 400 && sample(Pcm.fade(loud, out: false), last) == 16384)
        XCTAssertTrue(Pcm.isLoud(loud))
        XCTAssertFalse(Pcm.isLoud(Data(count: 4000)))
        XCTAssertFalse(Pcm.isLoud(Data((0..<4000).map { $0 % 2 == 0 ? 0xF0 : 0xFF })))   // -16: dither, not sound
        XCTAssertEqual([UInt8](Pcm.swapped(Data([1, 2, 3, 4]))), [2, 1, 4, 3])
    }
}

let lgDescription = """
    <?xml version="1.0"?>
    <root xmlns="urn:schemas-upnp-org:device-1-0">
      <URLBase>http://192.168.1.30:1234/</URLBase>
      <device><deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
        <friendlyName>[LG] webOS TV UA7000</friendlyName><manufacturer>LG Electronics</manufacturer>
        <modelName>75UA7000PUB</modelName><UDN>uuid:abc</UDN>
        <serviceList>
          <service><serviceType>urn:schemas-upnp-org:service:RenderingControl:1</serviceType><controlURL>/rc</controlURL></service>
          <service><serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType><controlURL>/upnp/cm</controlURL></service>
          <service><serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType><controlURL>upnp/av</controlURL></service>
        </serviceList></device>
    </root>
    """

final class DlnaTextTests: XCTestCase {
    let xml = lgDescription   // not "description": on Apple platforms that's every object's own

    func testFindsServicesAndResolvesAgainstUrlBase() {
        let av = Dlna.service(xml, location: "http://192.168.1.30:1234/desc.xml", kind: "AVTransport")
        XCTAssertEqual(av?.type, "urn:schemas-upnp-org:service:AVTransport:1")
        XCTAssertEqual(av?.control.absoluteString, "http://192.168.1.30:1234/upnp/av")
        XCTAssertEqual(Dlna.service(xml, location: "http://192.168.1.30:1234/", kind: "ConnectionManager")?.control.absoluteString,
                       "http://192.168.1.30:1234/upnp/cm")
        XCTAssertNil(Dlna.service("<root><device/></root>", location: "http://192.168.1.30/", kind: "AVTransport"))
    }

    func testDescriptionDetails() {
        let d = Ssdp.parseDescription(xml)
        XCTAssertEqual(d.friendlyName, "[LG] webOS TV UA7000")
        XCTAssertEqual(d.manufacturer, "LG Electronics")
        XCTAssertEqual(d.udn, "uuid:abc")
        XCTAssertEqual(d.serviceTypes.count, 3)
        XCTAssertTrue(d.deviceTypes[0].contains("MediaRenderer"))
    }

    func testRepliesAreRead() {
        XCTAssertEqual(Dlna.position("<s:Envelope><RelTime>0:01:02</RelTime></s:Envelope>")?.seconds, 62)
        XCTAssertEqual(Dlna.position("<RelTime>0:01:02</RelTime>")?.wholeSeconds, true)
        XCTAssertEqual(Dlna.position("<RelTime>1:00:00.250</RelTime>")?.seconds, 3600.25)
        XCTAssertNil(Dlna.position("<RelTime>NOT_IMPLEMENTED</RelTime>"))
        XCTAssertEqual(Dlna.transport("<u:x><CurrentTransportState>PLAYING</CurrentTransportState><CurrentTransportStatus>OK</CurrentTransportStatus></u:x>")?.state, "PLAYING")
        XCTAssertEqual(Dlna.sinks("<Sink>http-get:*:audio/mpeg:*, http-get:*:audio/L16;rate=44100;channels=2:*</Sink>").count, 2)
        XCTAssertEqual(Dlna.faultReason("<errorCode>714</errorCode><errorDescription>Illegal MIME-type</errorDescription>", status: 500),
                       "714 Illegal MIME-type")
        XCTAssertEqual(Dlna.faultReason("", status: 500), "HTTP 500")
    }

    func testSetUriCarriesTheFormAndIsEscaped() {
        let args = Dlna.setUriArgs(url: "http://192.168.1.5:9/t/0/live/stream.l16", contentType: Variant.l16.contentType,
                                   features: Variant.l16.dlnaFeatures, title: "Tom & Jerry")
        XCTAssertTrue(args.contains("<CurrentURI>http://192.168.1.5:9/t/0/live/stream.l16</CurrentURI>"))
        XCTAssertTrue(args.contains("http-get:*:audio/L16;rate=48000;channels=2:DLNA.ORG_PN=LPCM"))
        XCTAssertTrue(args.contains("Tom &amp;amp; Jerry"))   // escaped inside DIDL, then DIDL escaped again
    }

    func testWhatTheSpeakerSaysItPlaysDecidesTheOrder() {
        XCTAssertEqual(Dlna.order(["http-get:*:audio/mpeg:*", "http-get:*:audio/x-wav:*"]).first, .wav)
        XCTAssertEqual(Dlna.order(["http-get:*:audio/L16;rate=44100;channels=2:DLNA.ORG_PN=LPCM"]).first, .l16)
        XCTAssertEqual(Dlna.order([]), [.l16, .wav, .l16Sized, .wavSized])
    }

    func testSsdpRepliesAndTheSweep() {
        let h = Ssdp.parseResponse("HTTP/1.1 200 OK\r\nLOCATION: http://192.168.1.30:1234/desc.xml\r\nST: upnp:rootdevice\r\n\r\n")
        XCTAssertEqual(h?["location"], "http://192.168.1.30:1234/desc.xml")
        XCTAssertNil(Ssdp.parseResponse("M-SEARCH * HTTP/1.1\r\n\r\n"))
        XCTAssertNil(Ssdp.parseResponse("HTTP/1.1 200 OK\r\nST: x\r\n\r\n"))
        XCTAssertTrue(String(decoding: Ssdp.mSearch("ssdp:all"), as: UTF8.self).hasPrefix("M-SEARCH * HTTP/1.1\r\n"))
        let sweep = Ssdp.sweep(around: "192.168.1.20")
        XCTAssertEqual(sweep.count, 253)
        XCTAssertFalse(sweep.contains("192.168.1.20"))
        XCTAssertTrue(isLan("192.168.1.30") && isLan("10.0.0.2") && isLan("172.20.1.1"))
        XCTAssertFalse(isLan("8.8.8.8") || isLan("example.com") || isLan("172.40.1.1"))
    }
}

final class CompatTests: XCTestCase {
    static let compat: Compat = {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../../shared/compatibility/compatibility.json")
        return try! Compat(json: Data(contentsOf: url))
    }()

    func testSharedDatabaseLoads() {
        let c = Self.compat
        XCTAssertEqual(c.mdnsTypes["_googlecast._tcp"], "googlecast")
        XCTAssertEqual(c.info("dlna_renderer").role, "stream")
        XCTAssertEqual(c.guessBrand("", "BRAVIA HT-A3000"), "Sony")
    }

    func testClassifiesLikeTheOtherApps() {
        let c = Self.compat
        let bar = Device(ip: "192.168.1.21")
        bar.manufacturer = "Sony"
        bar.add(ProtocolHit("googlecast", port: 8009, details: ["cast_id": "s2"]))
        c.finish(bar)
        c.classify(bar, verified: [])
        XCTAssertEqual(bar.status, "ready_to_test")
        XCTAssertEqual(bar.key, "googlecast:s2")
        XCTAssertTrue(bar.notes[0].contains("Chromecast built-in"))
        XCTAssertEqual(c.classify(bar, verified: ["googlecast:s2"]).status, "verified")

        let spotify = Device(ip: "192.168.1.22")
        spotify.manufacturer = "Vizio"
        spotify.add(ProtocolHit("spotify_connect"))
        XCTAssertEqual(c.classify(spotify, verified: []).status, "control_only")
        XCTAssertTrue(spotify.notes[0].contains("Chromecast built-in"))

        let tv = Device(ip: "192.168.1.30")
        c.applyUpnp(tv, location: "http://192.168.1.30:1234/desc.xml", d: Ssdp.parseDescription(lgDescription))
        c.finish(tv)
        c.classify(tv, verified: [])
        XCTAssertEqual(tv.status, "ready_to_test")
        XCTAssertEqual(tv.dlnaLocation, "http://192.168.1.30:1234/desc.xml")
        XCTAssertEqual(tv.manufacturer, "LG")
        XCTAssertTrue(tv.canPlay)
    }

    func testAirPlay2Bit() {
        XCTAssertTrue(AirPlayFeatures.isAirPlay2("0x4A7FDFD5,0xBC157FDE"))
        XCTAssertFalse(AirPlayFeatures.isAirPlay2("0x5A7FFFF7,0x1E"))
        XCTAssertFalse(AirPlayFeatures.isAirPlay2("garbage"))
    }
}

/// The chunk number k (from 1) filled into every 32-bit frame, so a reader can tell which chunks
/// arrived, which were skipped and where silence (0) was inserted.
func numbered(_ k: Int) -> Data {
    var d = Data(capacity: Pcm.chunk)
    for _ in 0..<(Pcm.chunk / 4) { withUnsafeBytes(of: UInt32(k).littleEndian) { d.append(contentsOf: $0) } }
    return d
}

func frames(_ d: Data) -> [UInt32] {
    let a = [UInt8](d)
    return stride(from: 0, to: a.count - 3, by: 4).map { i -> UInt32 in
        let b0 = UInt32(a[i]), b1 = UInt32(a[i + 1]) << 8
        let b2 = UInt32(a[i + 2]) << 16, b3 = UInt32(a[i + 3]) << 24
        return b0 | b1 | b2 | b3
    }
}

func longestSilence(_ v: [UInt32]) -> Int {
    var best = 0, run = 0
    for x in v { run = x == 0 ? run + 1 : 0; best = max(best, run) }
    return best
}

/// The chunk numbers that arrived (whole or mostly), ignoring the few faded frames.
func chunkIds(_ v: [UInt32]) -> [UInt32] {
    Dictionary(grouping: v, by: { $0 }).filter { $0.key != 0 && $0.value.count >= 100 }.keys.sorted()
}

final class StreamFeedTests: XCTestCase {
    /// Runs chunks 1...n through a feed, changing its delay or nudging it at chunk `at`.
    func feedOut(delays: @escaping (Int) -> Int, n: Int = 15, nudgeAt: Int? = nil, nudge: Int = 0) -> (out: [UInt32], dues: [Double]) {
        var k = 0
        let feed = StreamFeed(variant: .wav) { delays(k) }
        var out: [UInt32] = [], dues: [Double] = []
        for i in 1...n {
            k = i
            if i == nudgeAt { feed.timeline.nudge(nudge) }
            let (due, o) = feed.next(numbered(i), captured: Double(i) * 0.02)
            out += frames(o)
            dues.append(due)
        }
        return (out, dues)
    }

    func testDelayHoldsAudioBackFromTheStart() {
        let (_, dues) = feedOut(delays: { _ in 300 }, n: 2)
        XCTAssertEqual(dues[0], 0.02 + 0.3, accuracy: 1e-9)
    }

    func testRaisingTheDelayMidStreamInsertsSilence() {
        let (out, dues) = feedOut(delays: { $0 >= 6 ? 100 : 0 })
        XCTAssertLessThanOrEqual(abs(longestSilence(out) - 100 * Pcm.bytesPerMs / 4), 2 * 96)   // 100 ms, give or take the fades
        let ids = chunkIds(out)
        XCTAssertEqual(ids, Array(ids.first!...ids.last!))   // nothing skipped
        XCTAssertEqual(dues[7] - dues[6], 0.02, accuracy: 1e-9)   // and audio after it is held back by the new delay
        XCTAssertEqual(dues[6] - 0.14, 0.1, accuracy: 1e-9)
    }

    func testLoweringTheDelayMidStreamSkipsAudio() {
        let (out, _) = feedOut(delays: { $0 >= 4 ? 100 : 200 })
        XCTAssertLessThanOrEqual(longestSilence(out), 2 * 96)   // no silence added
        let seen = chunkIds(out)
        XCTAssertEqual((seen.first!...seen.last!).filter { !seen.contains($0) }.count, 5)   // 100 ms = 5 chunks skipped
    }

    func testANudgeInsertsSilenceWithoutHoldingAudioBack() {
        let (out, dues) = feedOut(delays: { _ in 0 }, nudgeAt: 5, nudge: 60)
        XCTAssertLessThanOrEqual(abs(longestSilence(out) - 60 * 48), 2 * 96)
        XCTAssertEqual(dues[9], 0.2, accuracy: 1e-9)   // still due when captured: a nudge doesn't change the delay
    }

    func testL16IsSwappedAndHasNoHeader() {
        let feed = StreamFeed(variant: .l16) { 0 }
        XCTAssertTrue(feed.header.isEmpty)
        let (_, out) = feed.next(numbered(3), captured: 0)
        XCTAssertEqual(Pcm.swapped(out), numbered(3))
        XCTAssertNotEqual(out, numbered(3))
        XCTAssertEqual(StreamFeed(variant: .wav) { 0 }.header, Pcm.wavHeader())
    }

    func testTimelineTurnsAPositionBackIntoWhenItWasCaptured() {
        let tl = Timeline()
        tl.add(Pcm.chunk, captured: 10.0)
        tl.add(Pcm.chunk, captured: 10.02)
        tl.add(100 * Pcm.bytesPerMs, captured: nil)    // inserted silence
        tl.changed(100)
        tl.add(Pcm.chunk, captured: 10.04)
        XCTAssertEqual(tl.captureTime(Int64(Pcm.chunk / 2))!, 10.01, accuracy: 1e-9)
        XCTAssertNil(tl.captureTime(Int64(2 * Pcm.chunk + 10)))
        XCTAssertEqual(tl.captureTime(Int64(2 * Pcm.chunk + 100 * Pcm.bytesPerMs))!, 10.04, accuracy: 1e-9)
        XCTAssertEqual(tl.changesBefore(Int64(Pcm.chunk)), 0)
        XCTAssertEqual(tl.changesBefore(Int64(2 * Pcm.chunk + 100 * Pcm.bytesPerMs)), 100)
        XCTAssertNil(tl.captureTime(tl.sent))
    }
}

/// Simulated time: what the stream server does for one speaker (send each 20 ms chunk when it's
/// due, apply nudges) plus a speaker whose clock is `ppm` off. An hour of playback in a second or two.
final class SimSpeaker {
    let tl = Timeline()
    let rate: Double, buffer: Double, wholeSeconds: Bool
    var said: [String] = []
    var mon: DriftMonitor?

    init(ppm: Double, buffer: Double = 1.5, wholeSeconds: Bool = false, monitor: Bool = true) {
        rate = 1 + ppm * 1e-6; self.buffer = buffer; self.wholeSeconds = wholeSeconds
        if monitor { mon = DriftMonitor(timeline: { [tl] in tl }, say: { [weak self] in self?.said.append($0) }) }
    }

    /// (time, true capture-to-ear latency) once a second.
    func run(_ seconds: Int, seed: UInt64 = 7) -> [(Double, Double)] {
        var rng = SeededRandom(seed)
        var cNext = 0.0, skipS = 0.0, tStart = Double.nan, nextPoll = 1.0
        var lat: [(Double, Double)] = []
        for step in 1...(seconds * 50) {
            let t = Double(step) * 0.02
            while cNext + 0.02 <= t + 1e-9 {
                cNext += skipS
                skipS = 0
                tl.add(Pcm.chunk, captured: cNext)
                cNext += 0.02
                if tStart.isNaN { tStart = t + buffer }
                let n = tl.takeNudge()
                if n > 0 { tl.add(n * Pcm.bytesPerMs, captured: nil) } else if n < 0 { skipS = Double(-n) / 1000 }
                if n != 0 { tl.changed(n) }
            }
            if tStart.isNaN || t < tStart { continue }
            let played = (t - tStart) * rate
            if let mon, t >= nextPoll {
                let rtt = 0.002 + Double(rng.next() % 1000) / 1000 * 0.018
                mon.sample(t + rtt / 2, wholeSeconds ? played.rounded(.down) : played, wholeSeconds: wholeSeconds, halfRtt: rtt / 2)
                nextPoll = t + (wholeSeconds ? 0.5 + Double(rng.next() % 1000) / 1000 : 2.0)
            }
            if step % 50 == 0, let c = tl.captureTime(Int64(played * Double(Pcm.bytesPerSecond))) { lat.append((t, t - c)) }
        }
        return lat
    }
}

final class DriftTests: XCTestCase {
    func spreadMs(_ lat: [(Double, Double)]) -> Double {
        let late = lat.filter { $0.0 > 60 }.map(\.1)
        return (late.max()! - late.min()!) * 1000
    }

    func testWithoutMonitoringAnHourDriftsApart() {
        XCTAssertGreaterThan(spreadMs(SimSpeaker(ppm: 50, monitor: false).run(3600)), 170)   // 50 ppm = 180 ms an hour
    }

    func testCastStyleReportsKeepAFastOrSlowSpeakerInLineForAnHour() {
        for ppm in [50.0, -50, 200, -200] {
            let sim = SimSpeaker(ppm: ppm)
            XCTAssertLessThan(spreadMs(sim.run(3600)), Double(2 * DriftMonitor.preciseThresholdMs + 5), "\(ppm) ppm")
            XCTAssertTrue(sim.mon!.enabled)
            let word = ppm > 0 ? "fast" : "slow"
            XCTAssertTrue(!sim.said.isEmpty && sim.said.allSatisfy { $0.contains(word) }, "\(ppm) \(sim.said.prefix(3))")
        }
    }

    func testWholeSecondDlnaReportsStillKeepItInLine() {
        // Whole seconds only pin the latency down to a few tens of ms. Measured over 8 random runs:
        // 35-64 ms in all at 50 ppm (a typical clock), 49-86 ms at 200 ppm (a far-off one).
        // Uncorrected it would spread 180 or 720 ms in the hour.
        for (ppm, limit) in [(50.0, 70.0), (-200, 95)] {
            let sim = SimSpeaker(ppm: ppm, wholeSeconds: true)
            XCTAssertLessThan(spreadMs(sim.run(3600)), limit, "\(ppm) ppm")
            XCTAssertTrue(sim.mon!.enabled)
        }
    }

    func testAPerfectClockIsLeftAlone() {
        let sim = SimSpeaker(ppm: 0, wholeSeconds: true)
        _ = sim.run(1800)
        XCTAssertEqual(sim.said, [])
    }

    func filled(_ seconds: Int = 30) -> Timeline {
        let tl = Timeline()
        for i in 0..<(seconds * 50) { tl.add(Pcm.chunk, captured: Double(i) * 0.02) }
        return tl
    }

    func testJumpyOrStuckOrJumpingReportsAreNeverActedOn() {
        var said: [String] = []
        let tl1 = filled()
        let jumpy = DriftMonitor(timeline: { tl1 }, say: { said.append($0) })
        var rng = SeededRandom(3)
        var t = 2.0
        for _ in 0..<60 { jumpy.sample(t, t - 1 - Double(rng.next() % 800) / 1000); t += 0.3 }
        XCTAssertEqual(tl1.takeNudge(), 0)
        XCTAssertFalse(jumpy.enabled)
        XCTAssertTrue(said.last!.contains("too jumpy"))

        let tl2 = filled(20)
        let stuck = DriftMonitor(timeline: { tl2 }, say: { said.append($0) })
        for i in 0..<20 { stuck.sample(1 + Double(i), 0) }
        XCTAssertFalse(stuck.enabled)
        XCTAssertTrue(said.last!.contains("doesn't report"))

        let tl3 = filled()
        let jumping = DriftMonitor(timeline: { tl3 }, say: { said.append($0) })
        t = 2
        for _ in 0..<12 { jumping.sample(t, t - 1); t += 1 }   // steady 1.0 s latency: becomes the baseline
        for _ in 0..<5 { jumping.sample(t, t - 6); t += 1 }    // then it claims to be 5 s behind
        XCTAssertFalse(jumping.enabled)
        XCTAssertEqual(tl3.takeNudge(), 0)
        XCTAssertTrue(said.last!.contains("jumped"))
    }
}

final class MicTimingTests: XCTestCase {
    func sent(_ n: Int = 16) -> [Double] {
        var t = 10.0
        return (0..<n).map { k in defer { t += Clicks.pattern[k % Clicks.pattern.count] }; return t }
    }

    func testHearsLoudAndQuietClicksToAMillisecondDespiteEchoes() {
        let truth = [0.5, 1.37, 2.03, 3.11, 4.4]
        let rec = FakeRoom.recording(5, truth.enumerated().map { ($0.element, $0.offset % 2 == 1 ? 1.0 : 0.05) })
        let found = MicTiming.onsets(rec, rate: MicTiming.rate, t0: 100)
        XCTAssertEqual(found.count, truth.count, "\(found)")
        for (f, t) in zip(found, truth) { XCTAssertEqual(f - 100, t, accuracy: 0.0015) }
    }

    func testHissAloneIsNotAClick() {
        XCTAssertEqual(MicTiming.onsets(FakeRoom.recording(3, []), rate: MicTiming.rate, t0: 0), [])
    }

    func testPatternMatchSurvivesMissedAndStrayClicks() {
        var rng = SeededRandom(2)
        let s = sent()
        let heard = s.enumerated().filter { $0.offset % 3 != 0 }.map { $0.element + 1.234 + Double(Int(rng.next() % 41) - 20) / 10000 } +
            (0..<6).map { _ in s[0] + Double(rng.next() % 12000) / 1000 }   // door slams
        XCTAssertEqual(MicTiming.match(sent: s, heard: heard.sorted())!, 1.234, accuracy: 0.003)
    }

    func testNoMatchWithoutThePattern() {
        let s = sent()
        XCTAssertNil(MicTiming.match(sent: s, heard: (0..<12).map { s[0] + 0.5 + Double($0) * 0.7 }))
    }

    func testDelaysMakeEverySpeakerAsLateAsTheSlowest() {
        XCTAssertEqual(MicTiming.delays(for: ["a": 4.3, "b": 5.0, "c": 0.5]), ["a": 700, "b": 0, "c": 3000])
    }
}

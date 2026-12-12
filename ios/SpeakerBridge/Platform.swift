import AVFoundation
import Foundation
import Network
import SpeakerBridgeCore

/// Finds Bonjour services (Google Cast, AirPlay, Spotify Connect and the like) through the system,
/// which is how Apple lets an app find them, then works out each one's IPv4 address.
enum BonjourBrowser {
    /// Blocking: browses `types` for `seconds`, then resolves what it found.
    static func browse(_ types: [String], seconds: Double = 3.5) -> [BonjourService] {
        let queue = DispatchQueue(label: "bonjour")
        let lock = NSLock()
        var found: [String: (NWEndpoint, String, [String: String])] = [:]
        let browsers = types.map { type -> NWBrowser in
            let b = NWBrowser(for: .bonjourWithTXTRecord(type: type, domain: "local."), using: NWParameters())
            b.browseResultsChangedHandler = { results, _ in
                lock.lock(); defer { lock.unlock() }
                for r in results {
                    guard case let .service(name, _, _, _) = r.endpoint else { continue }
                    var txt: [String: String] = [:]
                    if case let .bonjour(record) = r.metadata { txt = record.dictionary }
                    found["\(type)|\(name)"] = (r.endpoint, name, txt)
                }
            }
            b.start(queue: queue)
            return b
        }
        Thread.sleep(forTimeInterval: seconds)
        browsers.forEach { $0.cancel() }
        lock.lock(); let all = found; lock.unlock()
        var out: [BonjourService] = []
        let group = DispatchGroup()
        for (key, (endpoint, name, txt)) in all {
            let type = String(key.split(separator: "|")[0])
            group.enter()
            resolve(endpoint) { ip, port in
                if let ip { lock.lock(); out.append(BonjourService(instance: name, type: type, ip: ip, port: port, txt: txt)); lock.unlock() }
                group.leave()
            }
        }
        _ = group.wait(timeout: .now() + 4)
        lock.lock(); defer { lock.unlock() }
        return out
    }

    /// The IPv4 address and port behind a service, found by connecting to it briefly.
    private static func resolve(_ endpoint: NWEndpoint, done: @escaping (String?, Int) -> Void) {
        let params = NWParameters.tcp
        (params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        let c = NWConnection(to: endpoint, using: params)
        let once = Once()
        c.stateUpdateHandler = { state in
            switch state {
            case .ready:
                if case let .hostPort(host, port) = c.currentPath?.remoteEndpoint, case let .ipv4(a) = host {
                    let ip = "\(a)".split(separator: "%")[0]
                    once.run { done(String(ip), Int(port.rawValue)) }
                } else { once.run { done(nil, 0) } }
                c.cancel()
            case .failed, .cancelled: once.run { done(nil, 0) }
            default: break
            }
        }
        c.start(queue: DispatchQueue(label: "resolve"))
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { c.cancel(); once.run { done(nil, 0) } }
    }

    /// This phone's own Wi-Fi IPv4 address, if it has one.
    static func wifiAddress() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let a = p.pointee
            guard a.ifa_addr.pointee.sa_family == UInt8(AF_INET), String(cString: a.ifa_name) == "en0" else { continue }
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(a.ifa_addr, socklen_t(a.ifa_addr.pointee.sa_len), &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST)
            return String(cString: buf)
        }
        return nil
    }
}

/// Runs a closure at most once.
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func run(_ f: () -> Void) {
        lock.lock(); let first = !done; done = true; lock.unlock()
        if first { f() }
    }
}

/// The Google Cast channel over TLS, using Apple's Network framework.
final class CastTLSTransport: CastTransport, @unchecked Sendable {
    private let conn: NWConnection
    private let cond = NSCondition()
    private var buffer = Data()
    private var closed = false

    init(host: String, port: Int) throws {
        let tls = NWProtocolTLS.Options()
        // Cast devices present certificates signed by Google's own device CA, not a public one, so
        // the channel can't be checked against the system's trust store. This only ever connects
        // to a speaker's numeric local-network address found by discovery.
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, _, complete in complete(true) }, DispatchQueue.global())
        conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: UInt16(port))!, using: NWParameters(tls: tls, tcp: .init()))
        let ready = DispatchSemaphore(value: 0)
        let failure = Box<String?>(nil)
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: ready.signal()
            case .failed(let e): failure.value = "\(e)"; ready.signal(); self?.markClosed()
            case .cancelled: self?.markClosed()
            default: break
            }
        }
        conn.start(queue: DispatchQueue(label: "cast"))
        guard ready.wait(timeout: .now() + 5) == .success, failure.value == nil else {
            conn.cancel()
            throw DlnaError("couldn't connect to the speaker (\(failure.value ?? "no answer"))")
        }
        readLoop()
    }

    private func markClosed() { cond.lock(); closed = true; cond.broadcast(); cond.unlock() }

    private func readLoop() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let data, !data.isEmpty { cond.lock(); buffer.append(data); cond.broadcast(); cond.unlock() }
            if complete || error != nil { markClosed() } else { readLoop() }
        }
    }

    func send(_ framed: Data) throws {
        let done = DispatchSemaphore(value: 0)
        let failure = Box<String?>(nil)
        conn.send(content: framed, completion: .contentProcessed { e in failure.value = e.map { "\($0)" }; done.signal() })
        guard done.wait(timeout: .now() + 5) == .success, failure.value == nil else { throw DlnaError("the speaker closed the connection") }
    }

    func receive(timeout: Double) throws -> CastWire.Message? {
        cond.lock(); defer { cond.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if buffer.count >= 4 {
                let n = buffer.prefix(4).reduce(0) { $0 << 8 | Int($1) }
                guard n <= 1 << 20 else { throw DlnaError("unexpected Cast frame size") }
                if buffer.count >= 4 + n {
                    let body = buffer.subdata(in: (buffer.startIndex + 4)..<(buffer.startIndex + 4 + n))
                    buffer.removeFirst(4 + n)
                    return try CastWire.decode(body)
                }
            }
            if closed { throw DlnaError("the speaker closed the connection") }
            if !cond.wait(until: deadline) { return nil }
        }
    }

    func close() { conn.cancel(); markClosed() }
}

final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ v: T) { value = v }
}

/// Records the phone's microphone (mono, 48 kHz) in memory while it is open, for timing the
/// speakers' clicks. Only created after the user agrees; nothing is saved or sent, and the
/// buffer is wiped by clear() and close().
final class MicRecorder: RoomRecorder, @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var samples: [Int16] = []
    private var t0 = Double.infinity   // time of sample 0, on the Clock the stream uses

    init() throws {
        let session = AVAudioSession.sharedInstance()
        // "Measurement" turns off the voice processing (noise suppression, gain riding) that would smear the clicks.
        try session.setCategory(.record, mode: .measurement)
        try session.setActive(true)
        let input = engine.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.channelCount > 0, let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(MicTiming.rate),
                                                                         channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: inFormat, to: outFormat) else {
            throw MicError("the microphone couldn't be opened")
        }
        input.installTap(onBus: 0, bufferSize: 2048, format: inFormat) { [weak self] buffer, when in
            guard let self else { return }
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * outFormat.sampleRate / inFormat.sampleRate) + 16
            guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return }
            var fed = false
            _ = converter.convert(to: out, error: nil) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true
                status.pointee = .haveData
                return buffer
            }
            guard let p = out.int16ChannelData?[0] else { return }
            let start = when.isHostTimeValid ? AVAudioTime.seconds(forHostTime: when.hostTime) : Clock.now
            lock.lock()
            if samples.isEmpty || t0.isInfinite { t0 = start - Double(samples.count) / Double(MicTiming.rate) }
            samples.append(contentsOf: UnsafeBufferPointer(start: p, count: Int(out.frameLength)))
            lock.unlock()
        }
        engine.prepare()
        try engine.start()
    }

    func between(_ from: Double, _ to: Double) throws -> ([Int16], Double) {
        lock.lock(); defer { lock.unlock() }
        guard !samples.isEmpty else { throw MicError("the microphone isn't recording (check SpeakerBridge is allowed to use it)") }
        let i = min(max(Int((from - t0) * Double(MicTiming.rate)), 0), samples.count)
        let j = min(max(Int((to - t0) * Double(MicTiming.rate)), i), samples.count)
        return (Array(samples[i..<j]), t0 + Double(i) / Double(MicTiming.rate))
    }

    func clear() {
        lock.lock()
        samples.removeAll()
        t0 = .infinity
        lock.unlock()
    }

    func close() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        clear()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

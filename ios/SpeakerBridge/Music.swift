import AVFoundation
import Foundation
import SpeakerBridgeCore

/// Plays music files you own (MP3, AAC/M4A, WAV, AIFF, FLAC...) into the stream: each one is
/// decoded and converted to the stream format (48 kHz stereo 16-bit) and fed in real time, 20 ms
/// at a time. While paused it feeds silence, so the speakers stay connected and in step.
/// Copy-protected files (Apple Music downloads, for example) can't be opened by any app, and
/// are reported as such.
final class MusicPlayer: @unchecked Sendable {
    enum Command { case play(Int), pause, resume, next, previous }

    private let lock = NSLock()
    private var commands: [Command] = []
    private var stopping = false
    private(set) var tracks: [URL]
    var onChange: (_ index: Int?, _ playing: Bool, _ position: Double, _ duration: Double, _ problem: String?) -> Void = { _, _, _, _, _ in }

    init(tracks: [URL]) { self.tracks = tracks }

    func send(_ c: Command) { lock.lock(); commands.append(c); lock.unlock() }
    func stop() { lock.lock(); stopping = true; lock.unlock() }
    private var stopped: Bool { lock.lock(); defer { lock.unlock() }; return stopping }
    private func take() -> Command? { lock.lock(); defer { lock.unlock() }; return commands.isEmpty ? nil : commands.removeFirst() }

    static let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(Pcm.rate), channels: 2, interleaved: true)!

    /// Blocking: feeds `push` until stopped.
    func run(push: (Data, Double) -> Void, startAt: Int?) {
        var index = startAt
        var playing = startAt != nil
        var file: AVAudioFile?
        var converter: AVAudioConverter?
        var pending = Data()
        var played = 0.0
        var problem: String?
        let start = Clock.now
        var n = 0
        var lastReport = 0.0

        func open(_ i: Int) {
            index = i
            pending = Data()
            played = 0
            problem = nil
            do {
                let f = try AVAudioFile(forReading: tracks[i])
                file = f
                converter = AVAudioConverter(from: f.processingFormat, to: Self.outFormat)
                if converter == nil { throw MicError("unsupported audio format") }
            } catch {
                file = nil
                converter = nil
                problem = "\(tracks[i].lastPathComponent) can't be played: it may be copy-protected (like Apple Music downloads) " +
                    "or in a format iPhone can't read."
            }
        }
        if let i = startAt { open(i) }

        /// Decodes about 100 ms more of the current file into `pending`. False at the end of the file.
        func decodeMore() -> Bool {
            guard let f = file, let conv = converter,
                  let out = AVAudioPCMBuffer(pcmFormat: Self.outFormat, frameCapacity: AVAudioFrameCount(Pcm.rate / 10)) else { return false }
            var ended = false
            let status = conv.convert(to: out, error: nil) { count, inStatus in
                guard let inBuf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: count),
                      (try? f.read(into: inBuf, frameCount: count)) != nil, inBuf.frameLength > 0 else {
                    ended = true
                    inStatus.pointee = .endOfStream
                    return nil
                }
                inStatus.pointee = .haveData
                return inBuf
            }
            if out.frameLength > 0, let p = out.int16ChannelData?[0] {
                pending.append(Data(bytes: p, count: Int(out.frameLength) * 4))
            }
            return !(ended && out.frameLength == 0) && status != .error
        }

        while !stopped {
            while let c = take() {
                switch c {
                case .play(let i) where tracks.indices.contains(i): open(i); playing = true
                case .pause: playing = false
                case .resume: playing = index != nil
                case .next: if let i = index, i + 1 < tracks.count { open(i + 1); playing = true }
                case .previous: if let i = index { open(played > 3 ? i : max(0, i - 1)); playing = true }
                default: break
                }
            }
            var chunk = Data(count: Pcm.chunk)
            if playing, file != nil {
                while pending.count < Pcm.chunk {
                    if !decodeMore() { break }
                }
                if pending.count >= Pcm.chunk {
                    chunk = pending.prefix(Pcm.chunk)
                    pending.removeFirst(Pcm.chunk)
                    played += 0.02
                } else if let i = index {   // the end of this track: on to the next, or stop
                    if i + 1 < tracks.count { open(i + 1) } else { playing = false; index = nil; file = nil }
                }
            }
            push(chunk, Clock.now)
            n += 1
            if Clock.now - lastReport > 0.5 || problem != nil {
                lastReport = Clock.now
                let duration = file.map { Double($0.length) / $0.processingFormat.sampleRate } ?? 0
                onChange(index, playing, played, duration, problem)
                if problem != nil { playing = false; problem = nil }
            }
            Clock.sleep(until: start + Double(n) * 0.02)
        }
    }
}

/// A short original chime (four rising bell notes), generated in code, for testing a speaker.
enum Chime {
    static func pcm() -> Data {
        let notes = [523.25, 659.25, 783.99, 1046.5]   // C5 E5 G5 C6
        let lead = 0.3, gap = 0.25, length = 1.8
        let n = Int((lead + gap * 3 + length) * Double(Pcm.rate))
        var mix = [Double](repeating: 0, count: n)
        for (k, f) in notes.enumerated() {
            let s = Int((lead + Double(k) * gap) * Double(Pcm.rate))
            for i in 0..<min(Int(length * Double(Pcm.rate)), n - s) {
                let t = Double(i) / Double(Pcm.rate)
                mix[s + i] += min(1, t / 0.005) * exp(-t / 0.45) * (sin(2 * .pi * f * t) + 0.25 * sin(4 * .pi * f * t))
            }
        }
        let peak = max(mix.map(abs).max() ?? 1, 1e-9)
        var d = Data(capacity: n * 4)
        for v in mix {
            let u = UInt16(bitPattern: Int16(v / peak * 0.6 * 32767))
            d.append(contentsOf: [UInt8(u & 0xff), UInt8(u >> 8), UInt8(u & 0xff), UInt8(u >> 8)])
        }
        return d
    }
}

/// Per-speaker settings kept on the phone: verified speakers, sync delays, the DLNA form that
/// worked, and any route picked by hand. Same idea as the Android and Linux apps.
final class Store: SpeakerPrefs, @unchecked Sendable {
    private let d = UserDefaults.standard
    private func map<T>(_ name: String) -> [String: T] { d.dictionary(forKey: name) as? [String: T] ?? [:] }
    private func put(_ name: String, _ key: String, _ value: Any?) {
        var m = d.dictionary(forKey: name) ?? [:]
        m[key] = value
        d.set(m, forKey: name)
    }

    var verified: Set<String> { Set((map("verified") as [String: String]).keys) }
    func setVerified(_ key: String, _ on: Bool) { put("verified", key, on ? ISO8601DateFormatter().string(from: Date()) : nil) }

    func delayMs(_ key: String) -> Int { (map("delays") as [String: Int])[key] ?? 0 }
    func setDelay(_ key: String, _ ms: Int) { let v = min(max(ms, 0), Pcm.maxDelayMs); put("delays", key, v == 0 ? nil : v) }

    func route(_ key: String) -> String? { (map("routes") as [String: String])[key] }
    func saveRoute(_ key: String, _ id: String) { put("routes", key, id) }

    func forcedRoute(_ key: String) -> String? { (map("forced") as [String: String])[key] }
    func setForcedRoute(_ key: String, _ id: String?) { put("forced", key, id) }
}

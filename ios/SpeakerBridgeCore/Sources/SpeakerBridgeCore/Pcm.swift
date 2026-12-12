import Foundation

/// The stream format everything here uses: 48 kHz, stereo, 16-bit little-endian PCM.
/// Same as the Android and Linux apps.
public enum Pcm {
    public static let rate = 48_000
    public static let channels = 2
    public static let bytesPerMs = rate * channels * 2 / 1000
    public static let bytesPerSecond = rate * channels * 2
    public static let chunk = bytesPerSecond / 50          // 20 ms
    public static let maxDelayMs = 3000
    static let fadeFrames = rate * 2 / 1000                // 2 ms either side of an insert or skip, so it doesn't click

    /// Fades the last (`out`) or first 2 ms of the audio, in a copy.
    public static func fade(_ b: Data, out: Bool) -> Data {
        var a = [UInt8](b)
        let frames = a.count / (channels * 2)
        let n = min(fadeFrames, frames)
        for i in 0..<n {
            let g = Double(i + 1) / Double(n + 1)
            let f = out ? frames - 1 - i : i
            for c in 0..<channels {
                let o = (f * channels + c) * 2
                let v = Int(Double(Int16(bitPattern: UInt16(a[o]) | UInt16(a[o + 1]) << 8)) * g)
                let u = UInt16(bitPattern: Int16(v))
                a[o] = UInt8(u & 0xff)
                a[o + 1] = UInt8(u >> 8)
            }
        }
        return Data(a)
    }

    /// Whether the audio has any real sound in it (not just silence or dither).
    public static func isLoud(_ b: Data) -> Bool {
        return b.withUnsafeBytes { raw -> Bool in
            let p = raw.bindMemory(to: UInt8.self)
            var i = 0
            while i + 1 < p.count {
                let v = Int16(bitPattern: UInt16(p[i]) | UInt16(p[i + 1]) << 8)
                if v > 64 || v < -64 { return true }   // of 32767: well below anything audible, above dither
                i += 2
            }
            return false
        }
    }

    /// 16-bit samples with their bytes swapped: L16 is big-endian, the audio here is little-endian.
    public static func swapped(_ b: Data) -> Data {
        var a = [UInt8](b)
        var i = 0
        while i + 1 < a.count { a.swapAt(i, i + 1); i += 2 }
        return Data(a)
    }

    /// A WAV header for a stream of unknown length (both sizes at their maximum).
    public static func wavHeader(rate: Int = rate, channels: Int = channels) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(0xFFFF_FFFF); d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(UInt16(channels))
        u32(UInt32(rate)); u32(UInt32(rate * channels * 2)); u16(UInt16(channels * 2)); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(0xFFFF_FFFF)
        return d
    }
}

/// The forms the same live audio is offered in. Speakers differ in what they'll play: many DLNA
/// TVs (LG webOS among them) take uncompressed audio only as raw "L16", and a few want a length.
public enum Variant: String, CaseIterable, Sendable {
    case l16 = "L16", wav = "WAV", l16Sized = "L16_SIZED", wavSized = "WAV_SIZED"

    public var file: String {
        switch self {
        case .l16: return "live/stream.l16"
        case .wav: return "live/stream.wav"
        case .l16Sized: return "sized/stream.l16"
        case .wavSized: return "sized/stream.wav"
        }
    }
    public var isL16: Bool { self == .l16 || self == .l16Sized }
    public var sized: Bool { self == .l16Sized || self == .wavSized }
    public var contentType: String { isL16 ? "audio/L16;rate=48000;channels=2" : "audio/wav" }
    public var label: String {
        switch self {
        case .l16: return "L16"
        case .wav: return "WAV"
        case .l16Sized: return "L16 with a length"
        case .wavSized: return "WAV with a length"
        }
    }
    /// The DLNA description of this stream (4th field of protocolInfo, contentFeatures header).
    public var dlnaFeatures: String {
        (isL16 ? "DLNA.ORG_PN=LPCM;" : "") + "DLNA.ORG_OP=00;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"
    }
    /// The length claimed for a "sized" stream: far more than anyone will play (100 GB).
    public static let sizedLength: Int64 = 100_000_000_000
}

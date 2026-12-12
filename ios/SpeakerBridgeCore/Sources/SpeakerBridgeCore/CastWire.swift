import Foundation

/// The Google Cast channel's message format (a CastMessage protobuf, sent as a 4-byte big-endian
/// length then the message). The same encoding the Android and Linux senders use.
public enum CastWire {
    public static let appId = "CC1AD845"   // Google's Default Media Receiver
    public static let sender = "sender-0"
    public static let receiver = "receiver-0"
    public static let nsConnection = "urn:x-cast:com.google.cast.tp.connection"
    public static let nsHeartbeat = "urn:x-cast:com.google.cast.tp.heartbeat"
    public static let nsReceiver = "urn:x-cast:com.google.cast.receiver"
    public static let nsMedia = "urn:x-cast:com.google.cast.media"

    public struct Message: Equatable, Sendable {
        public let source: String, dest: String, namespace: String, payload: String
        public init(source: String, dest: String, namespace: String, payload: String) {
            self.source = source; self.dest = dest; self.namespace = namespace; self.payload = payload
        }
    }

    public enum WireError: Error { case badEncoding }

    /// version=0, source, dest, namespace, payload_type=STRING, payload.
    public static func encode(source: String, dest: String, namespace: String, payload: String) -> Data {
        var out = Data([0x08, 0x00])
        func put(_ field: UInt8, _ s: String) {
            let b = Data(s.utf8)
            out.append((field << 3) | 2)
            var n = b.count
            while n >= 0x80 { out.append(UInt8(n & 0x7f) | 0x80); n >>= 7 }
            out.append(UInt8(n))
            out.append(b)
        }
        put(2, source); put(3, dest); put(4, namespace)
        out.append(contentsOf: [0x28, 0x00])
        put(6, payload)
        return out
    }

    public static func decode(_ b: Data) throws -> Message {
        let a = [UInt8](b)
        var i = 0
        func varint() throws -> Int {
            var shift = 0, r = 0
            while true {
                guard i < a.count, shift < 63 else { throw WireError.badEncoding }
                let c = Int(a[i]); i += 1
                r |= (c & 0x7f) << shift
                if c & 0x80 == 0 { return r }
                shift += 7
            }
        }
        var fields: [Int: String] = [:]
        while i < a.count {
            let tag = try varint()
            switch tag & 7 {
            case 0: _ = try varint()
            case 2:
                let n = try varint()
                guard n >= 0, i + n <= a.count else { throw WireError.badEncoding }
                fields[tag >> 3] = String(decoding: a[i..<(i + n)], as: UTF8.self)
                i += n
            default: throw WireError.badEncoding
            }
        }
        return Message(source: fields[2] ?? "", dest: fields[3] ?? "", namespace: fields[4] ?? "", payload: fields[6] ?? "")
    }

    /// One framed message, ready to write.
    public static func frame(_ m: Data) -> Data {
        var n = UInt32(m.count).bigEndian
        return Data(bytes: &n, count: 4) + m
    }

    public static func json(_ o: [String: Any]) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: d, as: UTF8.self)
    }

    public static func parse(_ s: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] ?? [:]
    }
}

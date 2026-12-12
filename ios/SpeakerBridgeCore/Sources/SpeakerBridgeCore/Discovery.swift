import Foundation
#if canImport(Darwin)
import Darwin
private let sockDgram = SOCK_DGRAM
#else
import Glibc
private let sockDgram = Int32(SOCK_DGRAM.rawValue)
#endif

/// A Bonjour (mDNS) service the system found: Google Cast, AirPlay and the like. The app fills
/// these in from Apple's Network framework; merging them with what DLNA speakers say happens here.
public struct BonjourService: Sendable {
    public let instance: String, type: String, ip: String, port: Int, txt: [String: String]
    public init(instance: String, type: String, ip: String, port: Int, txt: [String: String]) {
        self.instance = instance; self.type = type; self.ip = ip; self.port = port; self.txt = txt
    }
}

/// What one UPnP device said about itself.
public struct UpnpFound: Sendable {
    public let ip: String, location: String, description: Ssdp.Description
    public init(ip: String, location: String, description: Ssdp.Description) {
        self.ip = ip; self.location = location; self.description = description
    }
}

public enum Discovery {
    /// Asks every address in `ips` whether it is a UPnP device (an SSDP M-SEARCH sent to each one
    /// directly, port 1900) and collects the description URLs that answer within `seconds`.
    /// Blocking. Returns [ip: location].
    public static func ssdpSweep(_ ips: [String], port: Int = 1900, seconds: Double = 2.5) -> [String: String] {
        let fd = socket(AF_INET, sockDgram, 0)
        guard fd >= 0 else { return [:] }
        defer { close(fd) }
        var tv = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        func sendTo(_ ip: String, _ msg: Data) {
            var to = sockaddr_in()
            to.sin_family = sa_family_t(AF_INET)
            to.sin_port = UInt16(port).bigEndian
            guard inet_pton(AF_INET, ip, &to.sin_addr) == 1 else { return }
            _ = msg.withUnsafeBytes { raw in
                withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, raw.baseAddress, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            }
        }
        var found: [String: String] = [:]
        func listen(until t: Double) {
            var buf = [UInt8](repeating: 0, count: 4096)
            while Clock.now < t {
                var from = sockaddr_in()
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &buf, buf.count, 0, $0, &len) } }
                if n <= 0 { continue }
                var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                inet_ntop(AF_INET, &from.sin_addr, &ipBuf, socklen_t(INET_ADDRSTRLEN))
                let ip = String(cString: ipBuf)
                if let h = Ssdp.parseResponse(String(decoding: buf[0..<n], as: UTF8.self)), let loc = h["location"],
                   let host = URL(string: loc)?.host, isLan(host), found[ip] == nil {
                    found[ip] = loc
                }
            }
        }
        // Gently: a few addresses at a time, twice over (UDP can be lost), listening in between.
        let msg = Ssdp.mSearch("urn:schemas-upnp-org:device:MediaRenderer:1", mx: 1)
        for _ in 0..<2 {
            for batch in stride(from: 0, to: ips.count, by: 32) {
                for ip in ips[batch..<min(batch + 32, ips.count)] where found[ip] == nil { sendTo(ip, msg) }
                listen(until: Clock.now + 0.05)
            }
        }
        listen(until: Clock.now + seconds)
        return found
    }

    /// Reads each device's description (local addresses only). Blocking.
    public static func describe(_ locations: [String: String]) -> [UpnpFound] {
        let lock = NSLock()
        var out: [UpnpFound] = []
        DispatchQueue.concurrentPerform(iterations: locations.count) { i in
            let (ip, loc) = Array(locations)[i]
            guard let url = URL(string: loc), isLan(url.host ?? ""),
                  let (status, xml) = try? Http.request(url, timeout: 2.5), status == 200 else { return }
            let d = Ssdp.parseDescription(xml)
            lock.lock(); out.append(UpnpFound(ip: ip, location: loc, description: d)); lock.unlock()
        }
        return out
    }

    /// One Device per speaker: Bonjour services and UPnP descriptions joined by address, with Cast
    /// groups kept separate (a group is hosted by one of its members). Classified and sorted.
    public static func merge(_ bonjour: [BonjourService], _ upnp: [UpnpFound], compat: Compat, verified: Set<String>) -> [Device] {
        let types = compat.mdnsTypes
        var byIp: [String: Device] = [:]
        var order: [String] = []
        var groups: [Device] = []
        func device(_ ip: String) -> Device {
            if let d = byIp[ip] { return d }
            let d = Device(ip: ip)
            byIp[ip] = d
            order.append(ip)
            return d
        }
        for s in bonjour {
            guard let proto = types[s.type], !s.ip.isEmpty else { continue }
            var name = s.instance
            if proto == "raop", let at = name.firstIndex(of: "@") { name = String(name[name.index(after: at)...]) }
            let isGroup = proto == "googlecast" && (s.txt["md"] ?? "").caseInsensitiveCompare("Google Cast Group") == .orderedSame
            let dev = isGroup ? (groups.first { $0.name == (s.txt["fn"] ?? name) } ?? {
                let g = Device(ip: s.ip); g.isCastGroup = true; groups.append(g); return g }()) : device(s.ip)
            var details = s.txt
            switch proto {
            case "googlecast":
                if let fn = s.txt["fn"], !fn.isEmpty { dev.name = fn }
                if let md = s.txt["md"], !md.isEmpty { dev.model = md }
                details["cast_id"] = s.txt["id"] ?? ""
            case "airplay":
                details["airplay2"] = AirPlayFeatures.isAirPlay2(s.txt["features"] ?? "") ? "true" : "false"
                if dev.model.isEmpty { dev.model = s.txt["model"] ?? "" }
                if dev.manufacturer.isEmpty { dev.manufacturer = s.txt["manufacturer"] ?? "" }
            default: break
            }
            if dev.name.isEmpty { dev.name = name }
            dev.add(ProtocolHit(proto, port: s.port, details: details))
        }
        for u in upnp { compat.applyUpnp(device(u.ip), location: u.location, d: u.description) }
        let all = order.compactMap { byIp[$0] } + groups
        for d in all {
            compat.finish(d)
            compat.classify(d, verified: verified)
        }
        return Compat.sorted(all)
    }
}

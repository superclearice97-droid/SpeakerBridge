import Foundation

/// One protocol a device advertised. Mirrors the Linux and Android models.
public struct ProtocolHit: Sendable {
    public let proto: String
    public var port: Int
    public var details: [String: String]
    public init(_ proto: String, port: Int = 0, details: [String: String] = [:]) {
        self.proto = proto; self.port = port; self.details = details
    }
}

public final class Device: Identifiable, @unchecked Sendable {
    public let ip: String
    public var name = "", manufacturer = "", model = "", deviceId = ""
    public var protocols: [String: ProtocolHit] = [:]
    public var protocolOrder: [String] = []
    public var isCastGroup = false
    public var looksLikeNonSpeaker = false
    public var status = ""
    public var notes: [String] = []

    public init(ip: String) { self.ip = ip }

    /// Identity used for saved settings; protocol ids survive DHCP changes.
    public var key: String { deviceId.isEmpty ? "ip:\(ip)" : deviceId }
    public var id: String { key }

    public func add(_ hit: ProtocolHit) {
        if var existing = protocols[hit.proto] {
            for (k, v) in hit.details where !v.isEmpty { existing.details[k] = v }
            if existing.port == 0 { existing.port = hit.port }
            protocols[hit.proto] = existing
        } else {
            protocols[hit.proto] = hit
            protocolOrder.append(hit.proto)
        }
    }

    public var dlnaLocation: String { protocols["dlna_renderer"]?.details["location"] ?? "" }
    public var castPort: Int? { protocols["googlecast"].map { $0.port > 0 ? $0.port : 8009 } }
    /// True when it has something this app can send audio over (Cast or DLNA).
    public var canPlay: Bool { castPort != nil || !dlnaLocation.isEmpty }
}

public struct ProtocolInfo: Sendable {
    public let key: String, label: String, role: String, syncTier: Int, notes: String, mdnsType: String?
}

/// Reads shared/compatibility/compatibility.json (bundled with the app) and classifies devices
/// exactly like the Linux and Android apps.
public struct Compat: Sendable {
    public let protocols: [String: ProtocolInfo]
    public let statusLabels: [String: String]
    let brandHints: [(String, [String])]
    let notSpeakerHints: [String]

    public init(json: Data) throws {
        guard let root = try JSONSerialization.jsonObject(with: json) as? [String: Any],
              let p = root["protocols"] as? [String: [String: Any]] else { throw CocoaError(.coderReadCorrupt) }
        var protos: [String: ProtocolInfo] = [:]
        for (k, o) in p {
            let disc = o["discovery"] as? [String: Any] ?? [:]
            protos[k] = ProtocolInfo(key: k, label: o["label"] as? String ?? k, role: o["role"] as? String ?? "control",
                                     syncTier: o["sync_tier"] as? Int ?? 3, notes: o["notes"] as? String ?? "",
                                     mdnsType: disc["mdns"] as? String)
        }
        protocols = protos
        brandHints = (root["brand_hints"] as? [[String: Any]] ?? []).map { ($0["brand"] as? String ?? "", $0["keywords"] as? [String] ?? []) }
        notSpeakerHints = root["not_speaker_hints"] as? [String] ?? []
        statusLabels = root["status_labels"] as? [String: String] ?? [:]
    }

    /// ["_googlecast._tcp": "googlecast", ...]
    public var mdnsTypes: [String: String] {
        Dictionary(uniqueKeysWithValues: protocols.values.compactMap { pi in pi.mdnsType.map { ($0, pi.key) } })
    }

    public func info(_ key: String) -> ProtocolInfo {
        protocols[key] ?? ProtocolInfo(key: key, label: key, role: "control", syncTier: 3, notes: "", mdnsType: nil)
    }

    public func guessBrand(_ texts: String...) -> String {
        let blob = texts.filter { !$0.isEmpty }.joined(separator: " ").lowercased() + " "
        return brandHints.first { $0.1.contains { blob.contains($0) } }?.0 ?? ""
    }

    public func looksLikeNonSpeaker(_ texts: String...) -> Bool {
        let blob = texts.joined(separator: " ").lowercased()
        return notSpeakerHints.contains { blob.contains($0) }
    }

    @discardableResult
    public func classify(_ dev: Device, verified: Set<String>) -> Device {
        let streamers = dev.protocols.keys.filter { info($0).role == "stream" }
        var notes: [String] = []
        if verified.contains(dev.key) {
            dev.status = "verified"
        } else if dev.isCastGroup {
            notes.append("This group already plays in sync across its members.")
            dev.status = "group"
        } else if !streamers.isEmpty {
            dev.status = "ready_to_test"
        } else if dev.looksLikeNonSpeaker && dev.protocols.isEmpty {
            dev.status = "not_speaker"
        } else {
            dev.status = dev.protocols.isEmpty ? "not_speaker" : "control_only"
        }
        for k in dev.protocolOrder {
            let pi = info(k)
            if !pi.notes.isEmpty { notes.append("\(pi.label): \(pi.notes)") }
        }
        if dev.protocols["googlecast"] != nil && !dev.manufacturer.isEmpty && dev.manufacturer != "Google" {
            notes.insert("\(dev.manufacturer) device with Chromecast built-in: it can join a Google Home speaker group " +
                         "with your Nest speakers for native sync.", at: 0)
        }
        if dev.status == "control_only" && ["Sony", "Vizio"].contains(dev.manufacturer) {
            notes.insert("No audio-streaming protocol was advertised. Check the soundbar's settings for " +
                         "'Chromecast built-in' or 'AirPlay' and make sure it is enabled.", at: 0)
        }
        dev.notes = notes
        return dev
    }

    /// Fills in a device's id and brand once everything about it is known.
    public func finish(_ dev: Device) {
        for (proto, field) in [("googlecast", "cast_id"), ("airplay", "deviceid"), ("raop", "deviceid"), ("dlna_renderer", "udn")] {
            if let v = dev.protocols[proto]?.details[field], !v.isEmpty { dev.deviceId = "\(proto):\(v)"; break }
        }
        if dev.isCastGroup && dev.deviceId.isEmpty { dev.deviceId = "group:\(dev.name)" }
        let guessed = guessBrand(dev.manufacturer, dev.model, dev.name)
        if !guessed.isEmpty && (dev.manufacturer.isEmpty || dev.manufacturer.localizedCaseInsensitiveContains(guessed)) {
            dev.manufacturer = guessed
        }
    }

    /// Adds what a UPnP description says to the device at that address.
    public func applyUpnp(_ dev: Device, location: String, d: Ssdp.Description) {
        let blob = (d.deviceTypes + d.serviceTypes).joined(separator: " ")
        if dev.name.isEmpty { dev.name = d.friendlyName }
        if dev.manufacturer.isEmpty { dev.manufacturer = d.manufacturer }
        if dev.model.isEmpty { dev.model = [d.modelName, d.modelNumber].filter { !$0.isEmpty }.joined(separator: " ") }
        if blob.contains("MediaRenderer") || blob.contains("AVTransport") {
            dev.add(ProtocolHit("dlna_renderer", details: ["location": location, "udn": d.udn]))
        }
        if d.raw.contains("ScalarWebAPI") { dev.add(ProtocolHit("sony_scalar", details: ["location": location])) }
        if looksLikeNonSpeaker(blob, d.friendlyName, d.manufacturer) { dev.looksLikeNonSpeaker = true }
    }

    /// Sorts devices the way every app shows them: verified, groups, ready, control-only, others.
    public static func sorted(_ devices: [Device]) -> [Device] {
        let order = ["verified": 0, "group": 1, "ready_to_test": 2, "control_only": 3, "not_speaker": 4]
        return devices.sorted { (order[$0.status] ?? 9, $0.name.lowercased()) < (order[$1.status] ?? 9, $1.name.lowercased()) }
    }
}

public enum AirPlayFeatures {
    /// AirPlay feature bit 38 (buffered audio) is only set by AirPlay 2 receivers.
    public static func isAirPlay2(_ features: String) -> Bool {
        let parts = features.split(separator: ",").compactMap { s -> UInt64? in
            let t = s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "0x", with: "").replacingOccurrences(of: "0X", with: "")
            return UInt64(t, radix: 16)
        }
        guard let first = parts.first, parts.count == features.split(separator: ",").count else { return false }
        let value = first | (parts.count > 1 ? parts[1] << 32 : 0)
        return value & (1 << 38) != 0
    }
}

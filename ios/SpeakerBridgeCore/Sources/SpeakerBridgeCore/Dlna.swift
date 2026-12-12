import Foundation

/// DLNA / UPnP text handling: device descriptions, SOAP, DIDL and replies. The networking lives
/// in the app; everything here is plain text in, text out.
public enum Dlna {
    /// The text of the first <name> element (any namespace prefix), unescaped.
    public static func tag(_ xml: String, _ name: String) -> String? {
        let pattern = "<(?:\\w+:)?\(name)(?:\\s[^>]*)?>(.*?)</(?:\\w+:)?\(name)>"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]),
              let m = re.firstMatch(in: xml, range: NSRange(xml.startIndex..., in: xml)),
              let r = Range(m.range(at: 1), in: xml) else { return nil }
        return unescape(String(xml[r]).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public static func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    public static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// (serviceType, absolute control URL) of the first service of `kind` in a description, or nil.
    public static func service(_ xml: String, location: String, kind: String) -> (type: String, control: URL)? {
        guard let loc = URL(string: location),
              let re = try? NSRegularExpression(pattern: "<(?:\\w+:)?service>.*?</(?:\\w+:)?service>", options: [.dotMatchesLineSeparators])
        else { return nil }
        let base = tag(xml, "URLBase").flatMap { $0.isEmpty ? nil : URL(string: $0) } ?? loc
        for m in re.matches(in: xml, range: NSRange(xml.startIndex..., in: xml)) {
            guard let r = Range(m.range, in: xml) else { continue }
            let block = String(xml[r])
            let type = tag(block, "serviceType") ?? ""
            let control = tag(block, "controlURL") ?? ""
            if type.contains(kind), !control.isEmpty, let url = URL(string: control, relativeTo: base)?.absoluteURL {
                return (type, url)
            }
        }
        return nil
    }

    public static func soapBody(action: String, serviceType: String, args: String, instance: Bool = true) -> String {
        "<?xml version=\"1.0\" encoding=\"utf-8\"?>" +
            "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" " +
            "s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body>" +
            "<u:\(action) xmlns:u=\"\(serviceType)\">\(instance ? "<InstanceID>0</InstanceID>" : "")\(args)</u:\(action)>" +
            "</s:Body></s:Envelope>"
    }

    /// The arguments of SetAVTransportURI for a stream at `url`.
    public static func setUriArgs(url: String, contentType: String, features: String, title: String) -> String {
        let didl = "<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\" " +
            "xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\">" +
            "<item id=\"0\" parentID=\"-1\" restricted=\"1\"><dc:title>\(escape(title))</dc:title>" +
            "<upnp:class>object.item.audioItem.musicTrack</upnp:class>" +
            "<res protocolInfo=\"http-get:*:\(contentType):\(features)\">\(escape(url))</res></item></DIDL-Lite>"
        return "<CurrentURI>\(escape(url))</CurrentURI><CurrentURIMetaData>\(escape(didl))</CurrentURIMetaData>"
    }

    /// Why the speaker refused an action, from its SOAP fault.
    public static func faultReason(_ body: String, status: Int) -> String {
        let parts = [tag(body, "errorCode"), tag(body, "errorDescription")].compactMap { $0 }
        return parts.isEmpty ? "HTTP \(status)" : parts.joined(separator: " ")
    }

    /// The protocolInfo strings from a GetProtocolInfo reply.
    public static func sinks(_ reply: String) -> [String] {
        (tag(reply, "Sink") ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// (state, status) from a GetTransportInfo reply.
    public static func transport(_ reply: String) -> (state: String, status: String)? {
        guard let s = tag(reply, "CurrentTransportState") else { return nil }
        return (s, tag(reply, "CurrentTransportStatus") ?? "")
    }

    /// (seconds played, whether it only reports whole seconds) from a GetPositionInfo reply.
    public static func position(_ reply: String) -> (seconds: Double, wholeSeconds: Bool)? {
        guard let rel = tag(reply, "RelTime"),
              let re = try? NSRegularExpression(pattern: "^(\\d+):(\\d\\d):(\\d\\d)(\\.\\d+)?$"),
              let m = re.firstMatch(in: rel, range: NSRange(rel.startIndex..., in: rel)) else { return nil }
        func g(_ i: Int) -> String? { Range(m.range(at: i), in: rel).map { String(rel[$0]) } }
        let s = Double(Int(g(1)!)! * 3600 + Int(g(2)!)! * 60 + Int(g(3)!)!)
        if let frac = g(4) { return (s + (Double(frac) ?? 0), false) }
        return (s, true)
    }

    /// The order to try stream forms in, given what the speaker says it plays. Raw L16 is the one
    /// form every DLNA audio player must accept, so it goes first unless the speaker lists WAV and
    /// not L16; the forms with a declared length come last.
    public static func order(_ sinks: [String]) -> [Variant] {
        let mimes = sinks.compactMap { s -> String? in
            let p = s.split(separator: ":", omittingEmptySubsequences: false)
            return p.count > 2 ? p[2].lowercased() : nil
        }
        let l16 = mimes.contains { $0.hasPrefix("audio/l16") }
        let wav = mimes.contains { $0.hasPrefix("audio/wav") || $0.hasPrefix("audio/x-wav") || $0.hasPrefix("audio/wave") }
        return wav && !l16 ? [.wav, .l16, .wavSized, .l16Sized] : [.l16, .wav, .l16Sized, .wavSized]
    }
}

/// SSDP (UPnP discovery) text: the search request, replies and device descriptions.
public enum Ssdp {
    public static let targets = ["ssdp:all", "urn:schemas-upnp-org:device:MediaRenderer:1"]

    public static func mSearch(_ st: String, mx: Int = 2) -> Data {
        Data(("M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: \(mx)\r\n" +
              "ST: \(st)\r\nUSER-AGENT: iOS UPnP/1.1 SpeakerBridge/0.5\r\n\r\n").utf8)
    }

    /// Lower-cased headers of an M-SEARCH reply or NOTIFY, or nil if it isn't one (or has no LOCATION).
    public static func parseResponse(_ text: String) -> [String: String]? {
        // Swift counts "\r\n" as one character, so normalise line endings before splitting.
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard let first = lines.first?.uppercased(), first.hasPrefix("HTTP/") || first.hasPrefix("NOTIFY") else { return nil }
        var h: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let i = line.firstIndex(of: ":"), i > line.startIndex else { continue }
            h[line[..<i].trimmingCharacters(in: .whitespaces).lowercased()] = line[line.index(after: i)...].trimmingCharacters(in: .whitespaces)
        }
        return h["location"] == nil ? nil : h
    }

    /// What a device description says about the device.
    public struct Description: Sendable {
        public var friendlyName = "", manufacturer = "", modelName = "", modelNumber = "", udn = ""
        public var deviceTypes: [String] = [], serviceTypes: [String] = []
        public var raw = ""
    }

    public static func parseDescription(_ xml: String) -> Description {
        var d = Description()
        d.raw = xml
        let rootDevice = xml.range(of: "<deviceList").map { String(xml[..<$0.lowerBound]) } ?? xml
        d.friendlyName = Dlna.tag(rootDevice, "friendlyName") ?? ""
        d.manufacturer = Dlna.tag(rootDevice, "manufacturer") ?? ""
        d.modelName = Dlna.tag(rootDevice, "modelName") ?? ""
        d.modelNumber = Dlna.tag(rootDevice, "modelNumber") ?? ""
        d.udn = Dlna.tag(rootDevice, "UDN") ?? ""
        d.deviceTypes = all(xml, "deviceType")
        d.serviceTypes = all(xml, "serviceType")
        return d
    }

    static func all(_ xml: String, _ name: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: "<(?:\\w+:)?\(name)>(.*?)</(?:\\w+:)?\(name)>", options: [.dotMatchesLineSeparators]) else { return [] }
        return re.matches(in: xml, range: NSRange(xml.startIndex..., in: xml)).compactMap {
            Range($0.range(at: 1), in: xml).map { xml[$0].trimmingCharacters(in: .whitespacesAndNewlines) }
        }
    }

    /// The addresses on a /24 home network to ask one by one (Apple only lets an app send to the
    /// multicast address with a special permission; asking each address directly needs none).
    public static func sweep(around ip: String) -> [String] {
        let p = ip.split(separator: ".")
        guard p.count == 4 else { return [] }
        let prefix = p[0...2].joined(separator: ".")
        return (1...254).map { "\(prefix).\($0)" }.filter { $0 != ip }
    }
}

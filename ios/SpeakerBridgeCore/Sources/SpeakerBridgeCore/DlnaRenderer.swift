import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct DlnaError: Error, CustomStringConvertible {
    public let description: String
    public init(_ d: String) { description = d }
}

/// The speaker took the stream but never got as far as playing it; another route may work.
public struct NeverPlayed: Error, CustomStringConvertible {
    public let description: String
    public init(_ d: String) { description = d }
}

/// What the stream needs from a DLNA speaker. DlnaRenderer is the real one; tests use fakes.
public protocol RendererControl: AnyObject {
    func sinks() -> [String]
    func setUri(_ url: String, contentType: String, features: String, title: String) throws
    func play() throws
    func stop()
    func transport() -> (state: String, status: String)?
    func position() -> (seconds: Double, wholeSeconds: Bool)?
}

/// Is this a numeric address on the local network? (Never a name: no DNS lookup off the LAN.)
public func isLan(_ host: String) -> Bool {
    let p = host.split(separator: ".").compactMap { Int($0) }
    guard p.count == 4, p.allSatisfy({ (0...255).contains($0) }) else { return false }
    return p[0] == 10 || (p[0] == 172 && (16...31).contains(p[1])) || (p[0] == 192 && p[1] == 168) ||
        (p[0] == 169 && p[1] == 254) || p[0] == 127
}

/// One DLNA / UPnP renderer, driven with the standard AVTransport and ConnectionManager actions.
/// Every call blocks (use a background thread) and only ever talks to local-network addresses.
public final class DlnaRenderer: RendererControl {
    private let avTransport: (type: String, control: URL)
    private let connectionManager: (type: String, control: URL)?
    private let log: (String) -> Void

    public init(location: String, log: @escaping (String) -> Void = { _ in }) throws {
        self.log = log
        guard let loc = URL(string: location), isLan(loc.host ?? "") else {
            throw DlnaError("the speaker's address is not on your local network")
        }
        let (status, xml) = try Http.request(loc, timeout: 3)
        guard status == 200 else { throw DlnaError("the speaker didn't describe itself (HTTP \(status))") }
        guard let av = Dlna.service(xml, location: location, kind: "AVTransport") else {
            throw DlnaError("this speaker doesn't offer DLNA playback (no AVTransport service)")
        }
        avTransport = av
        connectionManager = Dlna.service(xml, location: location, kind: "ConnectionManager")
        for s in [av.control, connectionManager?.control].compactMap({ $0 }) where !isLan(s.host ?? "") {
            throw DlnaError("the speaker's control address is not on your local network")
        }
    }

    public func sinks() -> [String] {
        guard let cm = connectionManager, let r = try? soap(cm, "GetProtocolInfo", "", instance: false) else { return [] }
        return Dlna.sinks(r)
    }

    public func setUri(_ url: String, contentType: String, features: String, title: String) throws {
        _ = try soap(avTransport, "SetAVTransportURI", Dlna.setUriArgs(url: url, contentType: contentType, features: features, title: title))
    }

    public func play() throws { _ = try soap(avTransport, "Play", "<Speed>1</Speed>") }
    public func stop() { _ = try? soap(avTransport, "Stop", "") }
    public func transport() -> (state: String, status: String)? {
        (try? soap(avTransport, "GetTransportInfo", "", quiet: true)).flatMap(Dlna.transport)
    }
    public func position() -> (seconds: Double, wholeSeconds: Bool)? {
        (try? soap(avTransport, "GetPositionInfo", "", quiet: true)).flatMap(Dlna.position)
    }

    private func soap(_ s: (type: String, control: URL), _ action: String, _ args: String,
                      instance: Bool = true, quiet: Bool = false) throws -> String {
        let body = Dlna.soapBody(action: action, serviceType: s.type, args: args, instance: instance)
        let (status, reply) = try Http.request(s.control, method: "POST", body: Data(body.utf8), headers: [
            "Content-Type": "text/xml; charset=\"utf-8\"", "SOAPACTION": "\"\(s.type)#\(action)\""], timeout: 5)
        guard (200..<300).contains(status) else {
            let reason = Dlna.faultReason(reply, status: status)
            if !quiet { log("dlna: \(action) refused (\(reason))") }
            throw DlnaError("the speaker rejected \(action) (\(reason))")
        }
        if !quiet { log("dlna: \(action) ok") }
        return reply
    }
}

/// A blocking HTTP request (URLSession underneath), never through a proxy.
public enum Http {
    nonisolated(unsafe) static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.connectionProxyDictionary = [:]
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    public static func request(_ url: URL, method: String = "GET", body: Data? = nil, headers: [String: String] = [:],
                               timeout: Double) throws -> (Int, String) {
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        req.httpBody = body
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: (Int, String)?
        nonisolated(unsafe) var failure: Error?
        session.dataTask(with: req) { data, resp, err in
            if let err { failure = err } else {
                result = ((resp as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: data ?? Data(), as: UTF8.self))
            }
            done.signal()
        }.resume()
        if done.wait(timeout: .now() + timeout + 1) == .timedOut { throw DlnaError("the speaker didn't answer") }
        if let failure { throw DlnaError("couldn't reach the speaker (\(failure.localizedDescription))") }
        return result ?? (0, "")
    }
}

import Foundation
import XCTest
@testable import SpeakerBridgeCore
#if canImport(Darwin)
import Darwin
private let dgram = SOCK_DGRAM
#else
import Glibc
private let dgram = Int32(SOCK_DGRAM.rawValue)
#endif

/// Outside the test class on purpose: inside an NSObject subclass on Apple platforms, "bind" means
/// Cocoa's bind(_:to:withKeyPath:options:), not the socket call.
private func bindSocket(_ fd: Int32, _ addr: UnsafePointer<sockaddr>) -> Int32 {
    bind(fd, addr, socklen_t(MemoryLayout<sockaddr_in>.size))
}

final class DiscoveryTests: XCTestCase {
    /// A UDP "speaker" on 127.0.0.1 that answers an M-SEARCH with `location`. Returns its port.
    func fakeSsdp(location: String, received: Flag) -> (Int32, Int) {
        let fd = socket(AF_INET, dgram, 0)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
        _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bindSocket(fd, $0) } }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        Thread {
            var buf = [UInt8](repeating: 0, count: 2048)
            var from = sockaddr_in()
            var flen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, 0, $0, &flen) } }
            guard n > 0, String(decoding: buf[0..<n], as: UTF8.self).hasPrefix("M-SEARCH") else { return }
            received.value = true
            let reply = Data("HTTP/1.1 200 OK\r\nCACHE-CONTROL: max-age=1800\r\nLOCATION: \(location)\r\nST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n\r\n".utf8)
            _ = reply.withUnsafeBytes { r in withUnsafePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(fd, r.baseAddress, r.count, 0, $0, flen) } } }
        }.start()
        return (fd, Int(UInt16(bigEndian: addr.sin_port)))
    }

    /// Serves one body over HTTP on 127.0.0.1 for every request. Returns its port.
    func fakeHttp(_ body: String) throws -> (Int32, Int) {
        let (fd, port) = try Net.listen(on: "127.0.0.1")
        Thread {
            while let (c, _) = Net.accept(fd) {
                _ = Net.readHead(c)
                Net.writeAll(c, Data("HTTP/1.1 200 OK\r\nContent-Type: text/xml\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)".utf8))
                Net.closeSocket(c)
            }
        }.start()
        return (fd, port)
    }

    func testFindsADlnaSpeakerByAskingItDirectlyAndReadsItsDescription() throws {
        let (http, httpPort) = try fakeHttp(lgDescription)
        defer { Net.closeSocket(http) }
        let location = "http://127.0.0.1:\(httpPort)/desc.xml"
        let asked = Flag(false)
        let (udp, udpPort) = fakeSsdp(location: location, received: asked)
        defer { close(udp) }
        let found = Discovery.ssdpSweep(["127.0.0.1"], port: udpPort, seconds: 1)
        XCTAssertTrue(asked.value)
        XCTAssertEqual(found, ["127.0.0.1": location])
        let described = Discovery.describe(found)
        XCTAssertEqual(described.first?.description.manufacturer, "LG Electronics")
    }

    func testAnswersPointingOffTheHomeNetworkAreIgnored() {
        let asked = Flag(false)
        let (udp, port) = fakeSsdp(location: "http://203.0.113.9/desc.xml", received: asked)
        defer { close(udp) }
        XCTAssertEqual(Discovery.ssdpSweep(["127.0.0.1"], port: port, seconds: 0.8), [:])
        XCTAssertTrue(asked.value)
    }

    func testBonjourAndUpnpAreMergedPerSpeakerWithGroupsKeptApart() {
        let c = CompatTests.compat
        let bonjour = [
            BonjourService(instance: "Kitchen-abc", type: "_googlecast._tcp", ip: "192.168.1.21", port: 8009,
                           txt: ["fn": "Kitchen Nest", "md": "Google Nest Mini", "id": "n1"]),
            BonjourService(instance: "Group-1", type: "_googlecast._tcp", ip: "192.168.1.21", port: 32187,
                           txt: ["fn": "Downstairs", "md": "Google Cast Group", "id": "g1"]),
            BonjourService(instance: "AABBCC@Lounge TV", type: "_raop._tcp", ip: "192.168.1.30", port: 7000, txt: [:]),
        ]
        let upnp = [UpnpFound(ip: "192.168.1.30", location: "http://192.168.1.30:1234/desc.xml", description: Ssdp.parseDescription(lgDescription))]
        let devices = Discovery.merge(bonjour, upnp, compat: c, verified: [])
        XCTAssertEqual(devices.count, 3)
        let group = devices.first { $0.isCastGroup }!
        XCTAssertEqual(group.name, "Downstairs")
        XCTAssertEqual(group.status, "group")
        XCTAssertEqual(group.castPort, 32187)                         // a group answers on its own port
        let tv = devices.first { $0.ip == "192.168.1.30" }!
        XCTAssertEqual(tv.name, "Lounge TV")
        XCTAssertEqual(tv.protocolOrder, ["raop", "dlna_renderer"])   // one speaker, both ways in
        XCTAssertTrue(tv.canPlay)
        XCTAssertEqual(devices.first { $0.name == "Kitchen Nest" }?.key, "googlecast:n1")
        XCTAssertEqual(devices.first?.status, "group")                // sorted like the other apps
    }
}

import Foundation
#if canImport(Darwin)
import Darwin
private let sockStream = SOCK_STREAM
private let sockDgram = SOCK_DGRAM
#else
import Glibc
private let sockStream = Int32(SOCK_STREAM.rawValue)
private let sockDgram = Int32(SOCK_DGRAM.rawValue)
#endif

/// Small blocking-socket helpers (plain BSD sockets, the same on iPhone and Linux).
public enum Net {
    public enum NetError: Error { case failed(String) }

    /// This device's own IPv4 address on the network that reaches `ip` (no packet is sent).
    public static func localAddress(toward ip: String) throws -> String {
        let fd = socket(AF_INET, sockDgram, 0)
        guard fd >= 0 else { throw NetError.failed("no socket") }
        defer { close(fd) }
        var to = sockaddr_in()
        to.sin_family = sa_family_t(AF_INET)
        to.sin_port = UInt16(9).bigEndian
        guard inet_pton(AF_INET, ip, &to.sin_addr) == 1 else { throw NetError.failed("not an IPv4 address: \(ip)") }
        let ok = withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Glibcish.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard ok == 0 else { throw NetError.failed("no route to \(ip)") }
        var me = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &me) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &me.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN))
        let s = String(cString: buf)
        guard s != "0.0.0.0" else { throw NetError.failed("no route to \(ip)") }
        return s
    }

    /// A listening TCP socket on `ip` (port chosen by the system). Returns (fd, port).
    public static func listen(on ip: String) throws -> (Int32, Int) {
        let fd = socket(AF_INET, sockStream, 0)
        guard fd >= 0 else { throw NetError.failed("no socket") }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        inet_pton(AF_INET, ip, &addr.sin_addr)
        let b = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard b == 0, Glibcish.listen(fd, 16) == 0 else { close(fd); throw NetError.failed("couldn't listen on \(ip)") }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        return (fd, Int(UInt16(bigEndian: addr.sin_port)))
    }

    /// Waits for a connection; returns (fd, peer address), or nil once the listener is closed.
    public static func accept(_ fd: Int32) -> (Int32, String)? {
        var peer = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let c = withUnsafeMutablePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Glibcish.accept(fd, $0, &len) } }
        if c < 0 { return nil }
        var one: Int32 = 1
        #if canImport(Darwin)
        setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))   // a speaker hanging up mustn't kill the app
        #endif
        setsockopt(c, Int32(IPPROTO_TCP), TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &peer.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN))
        return (c, String(cString: buf))
    }

    /// Reads an HTTP request head (up to the blank line), with a time limit. Returns nil on failure.
    public static func readHead(_ fd: Int32, timeout: Double = 5) -> String? {
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var data = [UInt8]()
        var byte: UInt8 = 0
        while data.count < 16_384 {
            let n = recv(fd, &byte, 1, 0)
            if n <= 0 { return nil }
            data.append(byte)
            if data.count >= 4 && data[(data.count - 4)...] == [13, 10, 13, 10] { break }
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Writes everything, or returns false if the other end has gone.
    @discardableResult
    public static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        var off = 0
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            while off < raw.count {
                #if canImport(Darwin)
                let n = send(fd, base + off, raw.count - off, 0)
                #else
                let n = send(fd, base + off, raw.count - off, Int32(MSG_NOSIGNAL))
                #endif
                if n <= 0 { return false }
                off += n
            }
            return true
        }
    }

    /// Connects to ip:port over TCP. Returns the socket.
    public static func connect(_ ip: String, _ port: Int, timeout: Double = 5) throws -> Int32 {
        let fd = socket(AF_INET, sockStream, 0)
        guard fd >= 0 else { throw NetError.failed("no socket") }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        inet_pton(AF_INET, ip, &addr.sin_addr)
        let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Glibcish.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard ok == 0 else { close(fd); throw NetError.failed("couldn't connect to \(ip):\(port)") }
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    /// Reads exactly n bytes, or nil if the other end closed (or went quiet past the timeout).
    public static func readExact(_ fd: Int32, _ n: Int) -> Data? {
        var buf = [UInt8](repeating: 0, count: n)
        var got = 0
        while got < n {
            let r = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + got, n - got, 0) }
            if r <= 0 { return nil }
            got += r
        }
        return Data(buf)
    }

    public static func closeSocket(_ fd: Int32) {
        shutdown(fd, Int32(SHUT_RDWR))
        close(fd)
    }
}

/// The C functions whose names clash with Swift ones.
enum Glibcish {
    #if canImport(Darwin)
    static func listen(_ fd: Int32, _ n: Int32) -> Int32 { Darwin.listen(fd, n) }
    static func connect(_ fd: Int32, _ a: UnsafePointer<sockaddr>, _ l: socklen_t) -> Int32 { Darwin.connect(fd, a, l) }
    static func accept(_ fd: Int32, _ a: UnsafeMutablePointer<sockaddr>, _ l: UnsafeMutablePointer<socklen_t>) -> Int32 { Darwin.accept(fd, a, l) }
    #else
    static func listen(_ fd: Int32, _ n: Int32) -> Int32 { Glibc.listen(fd, n) }
    static func connect(_ fd: Int32, _ a: UnsafePointer<sockaddr>, _ l: socklen_t) -> Int32 { Glibc.connect(fd, a, l) }
    static func accept(_ fd: Int32, _ a: UnsafeMutablePointer<sockaddr>, _ l: UnsafeMutablePointer<socklen_t>) -> Int32 { Glibc.accept(fd, a, l) }
    #endif
}

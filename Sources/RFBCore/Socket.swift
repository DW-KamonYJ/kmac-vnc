import Foundation
#if canImport(Darwin)
import Darwin
private let sysSocketStream = Int32(SOCK_STREAM)
private let sendFlags: Int32 = 0
#else
import Glibc
private let sysSocketStream = Int32(SOCK_STREAM.rawValue)
private let sendFlags = Int32(MSG_NOSIGNAL)
#endif

public struct SocketError: Error, CustomStringConvertible {
    public let message: String
    init(_ m: String, errno e: Int32 = errno) { message = "\(m): \(String(cString: strerror(e)))" }
    public init(plain m: String) { message = m }
    public var description: String { message }
}

/// Result of probing whether a TCP port can be bound.
public enum PortStatus: Equatable {
    case available
    case inUse          // something is already listening / bound (EADDRINUSE)
    case denied         // not permitted (e.g. privileged port < 1024 without rights)
    case invalid        // out of range
    case error(String)  // other failure

    public var isAvailable: Bool { self == .available }
}

/// Probes whether `port` can be bound for listening, without keeping it. Opens a socket with the
/// same options the real listener uses, tries to bind, and closes it immediately.
public func probePort(_ port: Int, localhostOnly: Bool) -> PortStatus {
    guard (1...65535).contains(port) else { return .invalid }
    let family = localhostOnly ? AF_INET : AF_INET6
    let fd = socket(family, sysSocketStream, 0)
    guard fd >= 0 else { return .error(String(cString: strerror(errno))) }
    defer { Glue.close(fd) }

    // Note: we do NOT set SO_REUSEADDR here. The real listener uses it (to allow fast restart
    // after our own process exits), but for a "is this port free?" probe we want to detect a
    // live binder, so we bind strictly.
    var off: Int32 = 0
    let rc: Int32
    if localhostOnly {
        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = in_addr_t(0x7f00_0001).bigEndian
        rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    } else {
        setsockopt(fd, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &off, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in6()
        #if canImport(Darwin)
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        #endif
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_port = in_port_t(UInt16(port).bigEndian)
        addr.sin6_addr = in6addr_any
        rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        }
    }
    if rc == 0 { return .available }
    switch errno {
    case EADDRINUSE: return .inUse
    case EACCES, EPERM: return .denied
    default: return .error(String(cString: strerror(errno)))
    }
}

/// Finds the first free port at or after `start` (scanning up to `limit` ports).
public func firstAvailablePort(from start: Int, localhostOnly: Bool, limit: Int = 64) -> Int? {
    var p = max(1, start)
    for _ in 0..<limit {
        if p > 65535 { return nil }
        if probePort(p, localhostOnly: localhostOnly).isAvailable { return p }
        p += 1
    }
    return nil
}

/// Blocking TCP listener.
public final class TCPListener {
    let fd: Int32
    let port: Int

    public init(port: Int, localhostOnly: Bool) throws {
        // Localhost-only → IPv4 127.0.0.1 (what VNC viewers and `ssh -L` use);
        // otherwise a dual-stack IPv6 socket that also accepts IPv4 clients.
        let sock = socket(localhostOnly ? AF_INET : AF_INET6, sysSocketStream, 0)
        guard sock >= 0 else { throw SocketError("socket") }
        let fd = sock
        var on: Int32 = 1, off: Int32 = 0
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        let rc: Int32
        if localhostOnly {
            var addr = sockaddr_in()
            #if canImport(Darwin)
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(UInt16(port).bigEndian)
            addr.sin_addr.s_addr = in_addr_t(0x7f00_0001).bigEndian
            rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        } else {
            setsockopt(fd, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &off, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in6()
            #if canImport(Darwin)
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            #endif
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = in_port_t(UInt16(port).bigEndian)
            addr.sin6_addr = in6addr_any
            rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
            }
        }
        guard rc == 0 else { let e = errno; Glue.close(fd); throw SocketError("bind port \(port)", errno: e) }
        guard listen(fd, 16) == 0 else { let e = errno; Glue.close(fd); throw SocketError("listen", errno: e) }
        self.fd = fd
        self.port = port
    }

    /// Blocks until a client connects. Returns nil once the listener is closed.
    public func accept() -> TCPConnection? {
        var storage = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let cfd = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Glue.accept(fd, $0, &len) }
        }
        if cfd < 0 { return nil }
        return TCPConnection(fd: cfd, peer: Glue.describe(&storage))
    }

    public func close() {
        shutdown(fd, Int32(SHUT_RDWR))
        Glue.close(fd)
    }
}

/// Blocking, buffered TCP stream. Reads happen on one thread; writes are serialised by a lock.
public final class TCPConnection {
    let fd: Int32
    public let peer: String
    private var rbuf = [UInt8](repeating: 0, count: 65536)
    private var rstart = 0, rend = 0
    private let wlock = NSLock()
    private(set) var closed = false

    init(fd: Int32, peer: String) {
        self.fd = fd
        self.peer = peer
        var on: Int32 = 1
        setsockopt(fd, Int32(IPPROTO_TCP), TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
        #if canImport(Darwin)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
        var sndbuf: Int32 = 1 << 20
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sndbuf, socklen_t(MemoryLayout<Int32>.size))
    }

    public func readExact(_ n: Int) throws -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(n)
        while out.count < n {
            if rstart == rend {
                let got = rbuf.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
                if got == 0 { throw SocketError(plain: "connection closed by peer") }
                if got < 0 {
                    if errno == EINTR { continue }
                    throw SocketError("recv")
                }
                rstart = 0; rend = got
            }
            let take = min(n - out.count, rend - rstart)
            out.append(contentsOf: rbuf[rstart..<(rstart + take)])
            rstart += take
        }
        return out
    }

    public func readU8() throws -> UInt8 { try readExact(1)[0] }

    public func write(_ bytes: [UInt8]) throws {
        wlock.lock(); defer { wlock.unlock() }
        var off = 0
        try bytes.withUnsafeBytes { buf in
            while off < buf.count {
                let n = send(fd, buf.baseAddress! + off, buf.count - off, sendFlags)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw SocketError("send")
                }
                off += n
            }
        }
    }

    public func close() {
        wlock.lock(); defer { wlock.unlock() }
        guard !closed else { return }
        closed = true
        shutdown(fd, Int32(SHUT_RDWR))
        Glue.close(fd)
    }
}

/// Name-clash helpers (methods named accept/close shadow the libc functions inside the classes).
enum Glue {
    static func accept(_ fd: Int32, _ a: UnsafeMutablePointer<sockaddr>, _ l: UnsafeMutablePointer<socklen_t>) -> Int32 {
        #if canImport(Darwin)
        return Darwin.accept(fd, a, l)
        #else
        return Glibc.accept(fd, a, l)
        #endif
    }
    static func close(_ fd: Int32) {
        #if canImport(Darwin)
        _ = Darwin.close(fd)
        #else
        _ = Glibc.close(fd)
        #endif
    }
    static func describe(_ s: UnsafeMutablePointer<sockaddr_storage>) -> String {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        var serv = [CChar](repeating: 0, count: Int(NI_MAXSERV))
        let len = socklen_t(s.pointee.ss_family == sa_family_t(AF_INET6) ? MemoryLayout<sockaddr_in6>.size
                                                                         : MemoryLayout<sockaddr_in>.size)
        let rc = s.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getnameinfo($0, len, &host, socklen_t(host.count), &serv, socklen_t(serv.count), NI_NUMERICHOST | NI_NUMERICSERV)
        }
        guard rc == 0 else { return "?" }
        var h = String(cString: host)
        if h.hasPrefix("::ffff:") { h.removeFirst(7) }
        return "\(h):\(String(cString: serv))"
    }
}

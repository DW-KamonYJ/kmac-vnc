import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Best-effort primary non-loopback IPv4 address for display in the menu.
enum PrimaryIP {
    static func address() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var candidates: [(name: String, ip: String)] = []
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(ptr.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                  let addr = ptr.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                candidates.append((String(cString: ptr.pointee.ifa_name), String(cString: host)))
            }
        }
        // Prefer en0/en1 (Wi-Fi/Ethernet) over anything else.
        return candidates.first { $0.name.hasPrefix("en") }?.ip ?? candidates.first?.ip
    }
}

import Foundation
import RFBCore

/// Local IPC between the root daemon (owns the VNC port and every client connection) and the
/// per-session agents (login window / logged-in user: capture + input). Same split as RealVNC's
/// `vncserver -service` + `vncagent`: when the session changes at login, only the agent is
/// replaced, so viewers stay connected.
///
/// Framing: [u8 type][u32 BE length][payload]. Integers are big-endian; pixels are native xRGB
/// UInt32 in host byte order (both ends are the same machine).
enum AgentWire {
    static let defaultSocketPath = "/var/run/com.hkai.kmacvnc.sock"
    static let daemonPlistPath = "/Library/LaunchDaemons/com.hkai.kmacvnc.daemon.plist"

    /// The system service is installed (whether or not it is running right now).
    static var daemonInstalled: Bool { FileManager.default.fileExists(atPath: daemonPlistPath) }

    enum Kind: UInt8 { case loginWindow = 0, user = 1 }

    enum Msg: UInt8 {
        // agent → daemon
        case hello = 1        // u8 kind, u16 nativeW, u16 nativeH
        case frame = 2        // u16 fbW, u16 fbH, u16 n, n × (u16 x,y,w,h + w*h*4 bytes)
        case cursor = 3       // u16 w,h,hotX,hotY + w*h*4 pixels + w*h mask
        case clip = 4         // UTF-8 text
        case nativeSize = 5   // u16 w, u16 h — the display mode changed
        case allowSleep = 6   // u8: 1 = let the Mac idle-sleep (user's menu setting)
        case port = 7         // u16: the VNC port the user configured in Preferences
        // daemon → agent
        case activate = 10    // u16 targetW, u16 targetH — start capturing at this size
        case deactivate = 11
        case key = 12         // u32 keysym, u8 down
        case pointer = 13     // u16 x, u16 y, u8 buttons (framebuffer coordinates)
        case clientCut = 14   // UTF-8 text
        case clients = 15     // u16 connected viewer count
        case cursorMode = 16  // u8: 1 = viewers draw the cursor themselves (leave it out of frames)
    }
}

/// A framed, bidirectional Unix-domain-socket connection. One reader thread delivers messages to
/// `onMessage`; writes are serialized by a lock and may come from any thread.
final class AgentChannel {
    let fd: Int32
    var onMessage: ((AgentWire.Msg, [UInt8]) -> Void)?
    var onClose: (() -> Void)?
    private let writeLock = NSLock()
    private var closed = false
    private let stateLock = NSLock()

    init(fd: Int32) {
        self.fd = fd
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Connects to the daemon's socket. Returns nil if no daemon is listening.
    static func connect(path: String) -> AgentChannel? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        guard AgentChannel.setPath(&addr, path) else { Darwin.close(fd); return nil }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else { Darwin.close(fd); return nil }
        return AgentChannel(fd: fd)
    }

    static func setPath(_ addr: inout sockaddr_un, _ path: String) -> Bool {
        let bytes = Array(path.utf8)
        let cap = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count < cap else { return false }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return true
    }

    func startReading(label: String) {
        let t = Thread { [weak self] in self?.readLoop() }
        t.name = label
        t.start()
    }

    func send(_ type: AgentWire.Msg, _ payload: [UInt8] = []) {
        var header = [UInt8](repeating: 0, count: 5)
        header[0] = type.rawValue
        let n = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: n) { for i in 0..<4 { header[1 + i] = $0[i] } }
        writeLock.lock(); defer { writeLock.unlock() }
        guard writeAll(header), payload.isEmpty || writeAll(payload) else { close(); return }
    }

    func close() {
        stateLock.lock()
        let was = closed; closed = true
        stateLock.unlock()
        guard !was else { return }
        shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
        onClose?()
    }

    private func writeAll(_ bytes: [UInt8]) -> Bool {
        var off = 0
        return bytes.withUnsafeBytes { raw -> Bool in
            while off < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + off, raw.count - off)
                if n < 0 { if errno == EINTR { continue }; return false }
                if n == 0 { return false }
                off += n
            }
            return true
        }
    }

    private func readExact(_ count: Int) -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: count)
        var off = 0
        let ok = buf.withUnsafeMutableBytes { raw -> Bool in
            while off < count {
                let n = Darwin.read(fd, raw.baseAddress! + off, count - off)
                if n < 0 { if errno == EINTR { continue }; return false }
                if n == 0 { return false }
                off += n
            }
            return true
        }
        return ok ? buf : nil
    }

    private func readLoop() {
        while true {
            guard let h = readExact(5) else { break }
            let len = Int(UInt32(h[1]) << 24 | UInt32(h[2]) << 16 | UInt32(h[3]) << 8 | UInt32(h[4]))
            guard len <= 256 << 20, let body = len == 0 ? [] : readExact(len) else { break }
            guard let type = AgentWire.Msg(rawValue: h[0]) else { continue }
            onMessage?(type, body)
        }
        close()
    }
}

// MARK: - Payload encoding helpers

struct WireWriter {
    var bytes: [UInt8] = []
    mutating func u8(_ v: UInt8) { bytes.append(v) }
    mutating func u16(_ v: Int) { let x = UInt16(clamping: v); bytes.append(UInt8(x >> 8)); bytes.append(UInt8(x & 0xFF)) }
    mutating func u32(_ v: UInt32) { for s in [24, 16, 8, 0] { bytes.append(UInt8((v >> UInt32(s)) & 0xFF)) } }
    mutating func pixels(_ p: [UInt32]) { p.withUnsafeBytes { bytes.append(contentsOf: $0) } }
    mutating func raw(_ b: [UInt8]) { bytes.append(contentsOf: b) }
}

struct WireReader {
    let bytes: [UInt8]
    var pos = 0
    init(_ b: [UInt8]) { bytes = b }
    var remaining: Int { bytes.count - pos }
    mutating func u8() -> UInt8? { guard remaining >= 1 else { return nil }; defer { pos += 1 }; return bytes[pos] }
    mutating func u16() -> Int? {
        guard remaining >= 2 else { return nil }
        defer { pos += 2 }
        return Int(bytes[pos]) << 8 | Int(bytes[pos + 1])
    }
    mutating func u32() -> UInt32? {
        guard remaining >= 4 else { return nil }
        defer { pos += 4 }
        return UInt32(bytes[pos]) << 24 | UInt32(bytes[pos + 1]) << 16 | UInt32(bytes[pos + 2]) << 8 | UInt32(bytes[pos + 3])
    }
    mutating func pixels(_ count: Int) -> [UInt32]? {
        guard count >= 0, remaining >= count * 4 else { return nil }
        var out = [UInt32](repeating: 0, count: count)
        out.withUnsafeMutableBytes { dst in
            bytes.withUnsafeBytes { src in dst.copyMemory(from: UnsafeRawBufferPointer(rebasing: src[pos..<pos + count * 4])) }
        }
        pos += count * 4
        return out
    }
    mutating func raw(_ count: Int) -> [UInt8]? {
        guard count >= 0, remaining >= count else { return nil }
        defer { pos += count }
        return Array(bytes[pos..<pos + count])
    }
    mutating func rest() -> [UInt8] { defer { pos = bytes.count }; return Array(bytes[pos...]) }
}

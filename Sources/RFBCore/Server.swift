import Foundation

/// Accepts TCP connections and spins up one `RFBSession` per client, all sharing one framebuffer.
/// Thread model: one accept thread, one read thread + one write thread per client.
public final class RFBServer {
    public let framebuffer: Framebuffer
    public let config: RFBConfig
    public let port: Int
    public let localhostOnly: Bool

    /// Set this to receive input events and connection notifications from every client.
    public weak var delegate: RFBServerDelegate?

    private var listener: TCPListener?
    private var acceptThread: Thread?
    private let lock = NSLock()
    private var sessions: [ObjectIdentifier: RFBSession] = [:]
    private var stopped = false

    public init(framebuffer: Framebuffer, config: RFBConfig, port: Int = 5900, localhostOnly: Bool = false) {
        self.framebuffer = framebuffer; self.config = config
        self.port = port; self.localhostOnly = localhostOnly
    }

    public func start() throws {
        let l = try TCPListener(port: port, localhostOnly: localhostOnly)
        listener = l
        RFBLog.info("listening on \(localhostOnly ? "127.0.0.1" : "0.0.0.0"):\(port) (\(config.password == nil ? "no auth" : "VNC auth"))")
        let t = Thread { [weak self] in self?.acceptLoop(l) }
        t.name = "RFBAccept"; t.stackSize = 1 << 20
        acceptThread = t
        t.start()
    }

    private func acceptLoop(_ l: TCPListener) {
        while true {
            guard let conn = l.accept() else { break }
            lock.lock(); let done = stopped; lock.unlock()
            if done { conn.close(); break }
            let session = RFBSession(connection: conn, framebuffer: framebuffer, config: config)
            session.delegate = delegate
            lock.lock(); sessions[ObjectIdentifier(session)] = session; lock.unlock()
            let worker = Thread { [weak self] in
                session.run()
                self?.lock.lock(); self?.sessions[ObjectIdentifier(session)] = nil; self?.lock.unlock()
            }
            worker.name = "RFBClient"; worker.stackSize = 8 << 20
            worker.start()
        }
    }

    /// Fan-out notifications to every live session.
    public func markDirty(_ rect: RFBRect) { forEach { $0.markDirty(rect) } }
    public func markDirtyAll() { forEach { $0.markDirtyAll() } }
    public func notifyResized() { forEach { $0.notifyResized() } }
    public func setCursor(_ c: RFBCursor) { forEach { $0.setCursor(c) } }
    public func sendBell() { forEach { $0.sendBell() } }
    public func sendServerCutText(_ t: String) { forEach { $0.sendServerCutText(t) } }
    /// True when there are clients and every one of them draws the cursor from RichCursor shapes.
    public var allClientsDrawCursor: Bool {
        lock.lock(); let all = Array(sessions.values); lock.unlock()
        return !all.isEmpty && all.allSatisfy { $0.supportsCursorShape }
    }

    /// True when every connected client can follow a framebuffer resize (vacuously true with none).
    public var allClientsSupportResize: Bool {
        lock.lock(); let all = Array(sessions.values); lock.unlock()
        return all.allSatisfy { $0.supportsResize }
    }
    public var clientCount: Int { lock.lock(); defer { lock.unlock() }; return sessions.count }

    private func forEach(_ body: (RFBSession) -> Void) {
        lock.lock(); let all = Array(sessions.values); lock.unlock()
        all.forEach(body)
    }

    public func stop() {
        lock.lock(); stopped = true; let all = Array(sessions.values); lock.unlock()
        all.forEach { $0.close() }
        listener?.close()
    }
}

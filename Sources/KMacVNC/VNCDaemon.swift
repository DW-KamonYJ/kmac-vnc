import Foundation
import RFBCore

/// `KMacVNC --daemon`: the root LaunchDaemon. Owns the VNC listener, authentication and every
/// viewer connection, and relays pixels/input to and from whichever session agent is active
/// (logged-in user preferred, else the login window). Viewers therefore survive login/logout —
/// only the agent behind the daemon changes. Mirrors RealVNC's `vncserver -service`.
///
/// Runs outside any GUI session: no AppKit, no capture, no event posting here.
final class VNCDaemon: RFBServerDelegate {
    private final class Agent {
        let channel: AgentChannel
        let uid: uid_t
        var kind: AgentWire.Kind?
        var nativeW = 0, nativeH = 0
        let since = Date()
        init(channel: AgentChannel, uid: uid_t) { self.channel = channel; self.uid = uid }
    }

    private let config: ServerConfig
    private let socketPath: String
    private let framebuffer = Framebuffer(width: 1024, height: 768)
    private var server: RFBServer!
    private var listenFD: Int32 = -1
    /// Present = the user chose "Allow Mac to Sleep". A root-owned file so the choice also holds
    /// at the login window after a reboot, before any user agent has connected.
    static let allowSleepFlag = "/Library/Application Support/KMacVNC/allow-sleep"
    /// Port chosen in the user's Preferences; overrides the plist's --port so it survives reboots
    /// and applies at the login window too.
    static let portFile = "/Library/Application Support/KMacVNC/port"
    private var port: Int

    private let lock = NSLock()
    private var agents: [ObjectIdentifier: Agent] = [:]
    private var active: Agent?
    private var lastCursorMode: Bool?
    /// Last pointer shape from the active agent, replayed to viewers that connect later.
    private var lastCursor: RFBCursor?

    init(config: ServerConfig, socketPath: String) {
        self.config = config
        self.socketPath = socketPath
        self.port = (try? String(contentsOfFile: Self.portFile, encoding: .utf8))
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .flatMap { (1024...65535).contains($0) ? $0 : nil } ?? config.port
    }

    func start() throws {
        try listenForAgents()
        let s = RFBServer(framebuffer: framebuffer, config: config.rfbConfig,
                          port: port, localhostOnly: config.localhostOnly)
        s.delegate = self
        try s.start()
        server = s
        SleepGuard.preventIdleSleep(!FileManager.default.fileExists(atPath: Self.allowSleepFlag))
        RFBLog.info("daemon: VNC on port \(port), agents via \(socketPath)")
    }

    // MARK: Agent socket

    private func listenForAgents() throws {
        unlink(socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError(plain: "agent socket: \(String(cString: strerror(errno)))") }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        guard AgentChannel.setPath(&addr, socketPath) else { throw SocketError(plain: "agent socket path too long") }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard rc == 0, listen(fd, 8) == 0 else {
            throw SocketError(plain: "agent socket bind/listen: \(String(cString: strerror(errno)))")
        }
        // World-connectable so the logged-in user's agent can reach it; who may actually act as an
        // agent is decided per connection from the peer's credentials (see authorize).
        chmod(socketPath, 0o666)
        listenFD = fd
        let t = Thread { [weak self] in self?.acceptLoop() }
        t.name = "AgentAccept"
        t.start()
    }

    private func acceptLoop() {
        while true {
            let cfd = accept(listenFD, nil, nil)
            if cfd < 0 { if errno == EINTR { continue }; break }
            var uid: uid_t = 0, gid: gid_t = 0
            guard getpeereid(cfd, &uid, &gid) == 0 else { Darwin.close(cfd); continue }
            let ch = AgentChannel(fd: cfd)
            let agent = Agent(channel: ch, uid: uid)
            let key = ObjectIdentifier(agent)
            ch.onMessage = { [weak self, weak agent] type, body in
                guard let self = self, let agent = agent else { return }
                self.handle(type, body, from: agent)
            }
            ch.onClose = { [weak self] in self?.agentGone(key) }
            lock.lock(); agents[key] = agent; lock.unlock()
            ch.startReading(label: "Agent-\(uid)")
        }
    }

    /// Login-window agents must be root; user agents must belong to the console user (or root).
    /// Anything else could otherwise feed fake screens to viewers or read their keystrokes.
    private func authorize(_ kind: AgentWire.Kind, uid: uid_t) -> Bool {
        switch kind {
        case .loginWindow: return uid == 0 || uid == getuid()
        case .user: return uid == 0 || uid == Self.consoleUID() || uid == getuid()
        }
    }

    private static func consoleUID() -> uid_t? {
        var st = stat()
        guard stat("/dev/console", &st) == 0 else { return nil }
        return st.st_uid
    }

    private func handle(_ type: AgentWire.Msg, _ body: [UInt8], from agent: Agent) {
        var r = WireReader(body)
        switch type {
        case .hello:
            guard let k = r.u8(), let kind = AgentWire.Kind(rawValue: k), let w = r.u16(), let h = r.u16() else { return }
            guard authorize(kind, uid: agent.uid) else {
                RFBLog.warn("daemon: rejected \(kind) agent from uid \(agent.uid)")
                agent.channel.close(); return
            }
            lock.lock(); agent.kind = kind; agent.nativeW = w; agent.nativeH = h; lock.unlock()
            RFBLog.info("daemon: \(kind) agent connected (uid \(agent.uid), \(w)x\(h))")
            reselect()
            var cw = WireWriter(); cw.u16(server.clientCount)
            agent.channel.send(.clients, cw.bytes)

        case .frame:
            guard isActive(agent), let fw = r.u16(), let fh = r.u16(), let n = r.u16() else { return }
            if fw != framebuffer.width || fh != framebuffer.height {
                framebuffer.resize(width: fw, height: fh)
                server.notifyResized()
            }
            for _ in 0..<n {
                guard let x = r.u16(), let y = r.u16(), let w = r.u16(), let h = r.u16(),
                      let px = r.pixels(w * h) else { return }
                let rect = RFBRect(x: x, y: y, width: w, height: h)
                px.withUnsafeBufferPointer { framebuffer.write(rect, pixels: $0) }
                server.markDirty(rect)
            }

        case .cursor:
            guard isActive(agent), let w = r.u16(), let h = r.u16(), let hx = r.u16(), let hy = r.u16(),
                  let px = r.pixels(w * h), let mask = r.raw(w * h) else { return }
            let c = RFBCursor(width: w, height: h, hotX: hx, hotY: hy, pixels: px, mask: mask)
            lock.lock(); lastCursor = c; lock.unlock()
            server.setCursor(c)

        case .nativeSize:
            guard let w = r.u16(), let h = r.u16() else { return }
            lock.lock(); agent.nativeW = w; agent.nativeH = h; let act = active === agent; lock.unlock()
            RFBLog.info("daemon: agent (uid \(agent.uid)) display is now \(w)x\(h)")
            if act { activate(agent) }

        case .allowSleep:
            // Only the logged-in user's agent speaks for the user's power preference.
            guard agent.kind == .user, let v = r.u8() else { return }
            let allow = v != 0
            if allow { FileManager.default.createFile(atPath: Self.allowSleepFlag, contents: nil) }
            else { try? FileManager.default.removeItem(atPath: Self.allowSleepFlag) }
            SleepGuard.preventIdleSleep(!allow)

        case .port:
            // Only the logged-in user's agent speaks for the user's Preferences.
            guard agent.kind == .user, let p = r.u16() else { return }
            changePort(to: p)

        case .clip:
            guard isActive(agent), let text = String(bytes: r.rest(), encoding: .utf8) else { return }
            server.sendServerCutText(text)

        default:
            break
        }
    }

    /// Binds the new port before letting go of the old one, so a bad choice (taken, invalid)
    /// leaves the service running where it was. Viewers on the old port are disconnected.
    private func changePort(to p: Int) {
        guard p != port else { return }
        guard (1024...65535).contains(p) else {
            RFBLog.warn("daemon: refusing port \(p) — use 1024–65535"); return
        }
        let s = RFBServer(framebuffer: framebuffer, config: config.rfbConfig, port: p, localhostOnly: config.localhostOnly)
        s.delegate = self
        do { try s.start() } catch {
            RFBLog.error("daemon: cannot move to port \(p): \(error) — staying on \(port)"); return
        }
        let old = server
        server = s
        old?.stop()
        RFBLog.info("daemon: moved from port \(port) to \(p)")
        port = p
        try? "\(p)\n".write(toFile: Self.portFile, atomically: true, encoding: .utf8)
    }

    private func isActive(_ a: Agent) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return active === a
    }

    private func agentGone(_ key: ObjectIdentifier) {
        lock.lock(); let a = agents.removeValue(forKey: key); lock.unlock()
        if let a = a, let k = a.kind { RFBLog.info("daemon: \(k) agent (uid \(a.uid)) disconnected") }
        reselect()
    }

    /// Picks the agent to show: the newest user-session agent, else the newest login-window agent.
    private func reselect() {
        lock.lock()
        let ready = agents.values.filter { $0.kind != nil }
        let pick = ready.filter { $0.kind == .user }.max { $0.since < $1.since }
                ?? ready.filter { $0.kind == .loginWindow }.max { $0.since < $1.since }
        let old = active
        guard pick !== old else { lock.unlock(); return }
        active = pick
        lock.unlock()

        old?.channel.send(.deactivate)
        guard let a = pick else {
            RFBLog.info("daemon: no session agent — viewers stay connected, screen frozen")
            return
        }
        activate(a)
    }

    private func activate(_ a: Agent) {
        // Keep the current size if some viewer can't follow a resize; the agent scales to it.
        let keep = server.clientCount > 0 && !server.allClientsSupportResize
        let (tw, th) = keep ? (framebuffer.width, framebuffer.height) : (a.nativeW, a.nativeH)
        RFBLog.info("daemon: switching to \(a.kind!) agent (uid \(a.uid)) at \(tw)x\(th)\(keep ? " (scaled: a viewer lacks DesktopSize)" : "")")
        var w = WireWriter(); w.u16(tw); w.u16(th)
        a.channel.send(.activate, w.bytes)
        lock.lock(); lastCursorMode = nil; lock.unlock()
        updateCursorMode()
    }

    private func activeChannel() -> AgentChannel? {
        lock.lock(); defer { lock.unlock() }
        return active?.channel
    }

    /// Tell the visible agent whether viewers draw the pointer themselves (RichCursor), so it can
    /// leave the cursor out of captured frames instead of showing a second, lagging copy.
    private func updateCursorMode() {
        let viewersDraw = server?.allClientsDrawCursor ?? false
        lock.lock()
        let ch = active?.channel
        let changed = lastCursorMode != viewersDraw
        if changed { lastCursorMode = viewersDraw }
        lock.unlock()
        guard changed, let ch = ch else { return }
        ch.send(.cursorMode, [viewersDraw ? 1 : 0])
    }

    private func broadcastClientCount() {
        lock.lock(); let all = agents.values.map { $0.channel }; lock.unlock()
        var w = WireWriter(); w.u16(server.clientCount)
        all.forEach { $0.send(.clients, w.bytes) }
    }

    // MARK: RFBServerDelegate (viewer threads)

    func rfb(_ session: RFBSession, key keysym: UInt32, down: Bool) {
        guard !config.viewOnly else { return }
        var w = WireWriter(); w.u32(keysym); w.u8(down ? 1 : 0)
        activeChannel()?.send(.key, w.bytes)
    }

    func rfb(_ session: RFBSession, pointerAt x: Int, y: Int, buttons: UInt8) {
        guard !config.viewOnly else { return }
        var w = WireWriter(); w.u16(x); w.u16(y); w.u8(buttons)
        activeChannel()?.send(.pointer, w.bytes)
    }

    func rfb(_ session: RFBSession, clientCutText text: String) {
        activeChannel()?.send(.clientCut, Array(text.utf8))
    }

    func rfbDidConnect(_ session: RFBSession) {
        RFBLog.info("daemon: viewer \(session.peer) connected (\(server.clientCount) total)")
        session.markDirtyAll()
        lock.lock(); let c = lastCursor; lock.unlock()
        if let c = c { session.setCursor(c) }
        broadcastClientCount()
        updateCursorMode()
    }

    func rfbDidDisconnect(_ session: RFBSession) {
        // Called from inside the session before RFBServer drops it from its list; recount after.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.broadcastClientCount()
            self?.updateCursorMode()
        }
    }

    func rfbDidChangeEncodings(_ session: RFBSession) {
        updateCursorMode()
    }
}

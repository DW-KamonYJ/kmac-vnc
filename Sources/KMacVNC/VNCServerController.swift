import Foundation
import AppKit
import CoreGraphics
import RFBCore

/// Owns the running server: capture → framebuffer → RFBServer, plus input and clipboard bridges.
///
/// Two modes:
///  * standalone — this process listens for viewers itself (no system service installed);
///  * agent — a root `KMacVNC --daemon` owns the port and the viewer connections; this process only
///    captures and injects for its session, talking to the daemon over a Unix socket. Viewers then
///    survive login/logout because only the agent behind the daemon changes (RealVNC's model).
@available(macOS 13.0, *)
final class VNCServerController: RFBServerDelegate {
    enum State: Equatable { case stopped, running, failed(String) }

    private(set) var state: State = .stopped {
        didSet {
            switch state {
            case .running: RFBLog.info("state → running")
            case .stopped: RFBLog.info("state → stopped")
            case .failed(let m): RFBLog.error("state → failed: \(m)")
            }
            onStateChange?(state)
        }
    }
    var onStateChange: ((State) -> Void)?

    private var config: ServerConfig
    private var framebuffer: Framebuffer?
    private var rfbServer: RFBServer?
    private var capturer: FrameSource?
    private var injector: InputInjector?
    private let clipboard = ClipboardBridge()
    private var cursorTimer: DispatchSourceTimer?

    /// Daemon socket to try first (nil = always standalone); `requireAgent` = never fall back.
    private let agentSocketPath: String?
    private let requireAgent: Bool
    private var link: AgentChannel?
    private(set) var isAgent = false
    private var agentClients = 0
    private var activation = 0
    private var lastCursor: RFBCursor?
    /// Viewers draw the pointer themselves from RichCursor shapes (daemon's cursorMode, or our
    /// own viewers in standalone mode). The capture only leaves the cursor out once a shape has
    /// actually been sent — otherwise nobody would see a pointer at all.
    private var viewersDrawCursor = false
    private var reportedNative: (Int, Int) = (0, 0)
    private var waitingForDaemon = false
    private static var askedForPermissions = false

    /// "Allow Mac to Sleep" menu setting. With the daemon it is forwarded there (it holds the power
    /// assertion); standalone, this process holds it while serving.
    var allowSleep: Bool { UserDefaults.standard.bool(forKey: "allowSleep") }

    func setAllowSleep(_ allow: Bool) {
        UserDefaults.standard.set(allow, forKey: "allowSleep")
        if isAgent { link?.send(.allowSleep, [allow ? 1 : 0]) }
        else if rfbServer != nil { SleepGuard.preventIdleSleep(!allow) }
    }
    private var displayWatchInstalled = false

    var clientCount: Int { isAgent ? agentClients : (rfbServer?.clientCount ?? 0) }
    var currentConfig: ServerConfig { config }

    init(config: ServerConfig, agentSocketPath: String? = nil, requireAgent: Bool = false) {
        self.config = config
        self.agentSocketPath = agentSocketPath
        self.requireAgent = requireAgent
    }

    func updateConfig(_ c: ServerConfig) {
        let wasRunning = (state == .running)
        config = c
        if wasRunning { stop(); start() }
    }

    /// - Parameter retryWhileBusy: seconds to keep retrying if the port is taken. Used at launch:
    ///   when a user logs in, the pre-login instance is still releasing the port for a moment.
    func start(retryWhileBusy: Int = 0) {
        guard state != .running else { return }
        let preLogin = Session.isLoginWindow
        if !waitingForDaemon { RFBLog.info("start requested (port \(config.port), session=\(preLogin ? "LoginWindow" : "user"), uid=\(getuid()), screenRecording=\(Permissions.hasScreenRecording), accessibility=\(Permissions.hasAccessibility))") }

        // Nobody can answer a permission prompt at the login window, so only ask in a user session.
        // Ask once per process: start() is retried every few seconds while waiting for the daemon.
        if !preLogin && !Self.askedForPermissions {
            Self.askedForPermissions = true
            if !Permissions.hasScreenRecording {
                // CGPreflightScreenCaptureAccess() is cached per process: a grant made in System
                // Settings after launch stays invisible to it until the app relaunches. So don't gate
                // on it — trigger the system prompt (first time only) and let the capture API, which
                // checks TCC live, be the judge below.
                Permissions.requestScreenRecording()
                RFBLog.warn("Screen Recording preflight says not granted — trying capture anyway")
            }
            if !config.viewOnly && !Permissions.hasAccessibility {
                Permissions.requestAccessibility()
                // Not fatal: input just won't work until granted. Continue in view-capable mode.
                RFBLog.warn("Accessibility not granted yet — input will be ignored until enabled")
            }
        }

        if let path = agentSocketPath {
            if let ch = AgentChannel.connect(path: path) {
                waitingForDaemon = false
                startAgent(ch, preLogin: preLogin)
                return
            }
            if requireAgent {
                if retryWhileBusy > 0 {
                    RFBLog.info("daemon not reachable at \(path) — retrying, \(retryWhileBusy)s left")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                        self?.start(retryWhileBusy: retryWhileBusy - 1)
                    }
                    return
                }
                state = .failed("KMacVNC daemon not reachable at \(path)"); return
            }
            if AgentWire.daemonInstalled {
                // The service is installed but not up (being restarted, still booting). Never fall
                // back to standalone here: we'd grab its port and lock the daemon out for good.
                if !waitingForDaemon {
                    waitingForDaemon = true
                    RFBLog.info("system service installed but not reachable — waiting for it")
                    state = .failed("Waiting for the KMacVNC system service…")
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                    guard let self = self, self.waitingForDaemon else { return }
                    self.start()
                }
                return
            }
            RFBLog.info("no KMacVNC daemon at \(path) — running standalone")
        }

        // Pre-flight: fail fast with a clear message if the port is already taken.
        switch probePort(config.port, localhostOnly: config.localhostOnly) {
        case .available: break
        case .inUse where retryWhileBusy > 0:
            RFBLog.info("port \(config.port) busy (previous instance shutting down?) — retrying, \(retryWhileBusy)s left")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.start(retryWhileBusy: retryWhileBusy - 1)
            }
            return
        case .inUse:
            let free = firstAvailablePort(from: config.port + 1, localhostOnly: config.localhostOnly)
            let hint = free.map { " Try \($0)." } ?? ""
            state = .failed("Port \(config.port) is already in use.\(hint)"); return
        case .denied:
            state = .failed("Port \(config.port) requires privileges — use a port ≥ 1024."); return
        case .invalid:
            state = .failed("Invalid port \(config.port)."); return
        case .error(let m):
            state = .failed("Port check failed: \(m)"); return
        }

        let mainID = CGMainDisplayID()
        let bounds = CGDisplayBounds(mainID)
        let fb = Framebuffer(width: Int(bounds.width), height: Int(bounds.height))
        framebuffer = fb
        injector = InputInjector(displayID: mainID)

        let server = RFBServer(framebuffer: fb, config: config.rfbConfig,
                               port: config.port, localhostOnly: config.localhostOnly)
        server.delegate = self
        rfbServer = server

        let fail: (String) -> Void = { msg in
            // Don't leave a half-started listener holding the port.
            server.stop()
            DispatchQueue.main.async {
                self.capturer?.stop(); self.capturer = nil
                self.rfbServer = nil; self.framebuffer = nil; self.injector = nil
                self.state = .failed(msg)
            }
        }
        let forceDS = ProcessInfo.processInfo.environment["KMACVNC_FORCE_DISPLAYSTREAM"] != nil  // for testing the login-window path
        startCapture(fb: fb, displayID: mainID, preferDisplayStream: preLogin || forceDS) { cap in
            guard let cap = cap else {
                fail(Permissions.hasScreenRecording || preLogin
                     ? "Screen capture could not be started"
                     : "Screen Recording permission required")
                return
            }
            self.capturer = cap
            cap.onFrame = { [weak server] rects in rects.forEach { server?.markDirty($0) } }
            cap.onResize = { [weak self] in self?.injector?.updateDisplayBounds(); self?.rfbServer?.notifyResized() }
            do { try server.start() } catch { fail("Start failed: \(error.localizedDescription)"); return }
            DispatchQueue.main.async {
                self.startClipboard()
                self.startCursorTracking()
                self.applyCursorVisibility()
                SleepGuard.preventIdleSleep(!self.allowSleep)   // standalone: we hold the assertion
                self.state = .running
            }
        }
    }

    /// ScreenCaptureKit first (user session), CGDisplayStream as fallback — and directly at the
    /// login window, where SCK has no user session to attach to (RealVNC uses CGDisplayStream there).
    private func startCapture(fb: Framebuffer, displayID: CGDirectDisplayID, preferDisplayStream: Bool,
                              outputSize: (width: Int, height: Int)? = nil,
                              completion: @escaping (FrameSource?) -> Void) {
        let fallback = {
            let ds = DisplayStreamCapturer(displayID: displayID, framebuffer: fb)
            ds.outputSize = outputSize
            ds.start(fps: self.config.fps) { err in
                if let err = err { RFBLog.error("CGDisplayStream failed: \(err)"); completion(nil) }
                else { completion(ds) }
            }
        }
        if preferDisplayStream { DispatchQueue.main.async(execute: fallback); return }

        ScreenCapturer.make(framebuffer: fb, preferredDisplayID: displayID) { result in
            switch result {
            case .failure(let e):
                RFBLog.error("ScreenCaptureKit setup failed: \(e) — trying CGDisplayStream")
                DispatchQueue.main.async(execute: fallback)
            case .success(let cap):
                cap.outputSize = outputSize
                cap.start(fps: self.config.fps) { err in
                    if let err = err {
                        RFBLog.error("ScreenCaptureKit start failed: \(err) — trying CGDisplayStream")
                        cap.stop()
                        DispatchQueue.main.async(execute: fallback)
                    } else {
                        completion(cap)
                    }
                }
            }
        }
    }

    func stop() {
        waitingForDaemon = false
        if let l = link { link = nil; l.close() }
        isAgent = false
        stopCapture()
        if rfbServer != nil { SleepGuard.preventIdleSleep(false) }
        rfbServer?.stop(); rfbServer = nil
        if case .failed = state {} else { state = .stopped }
    }

    private func stopCapture() {
        activation += 1
        cursorTimer?.cancel(); cursorTimer = nil
        clipboard.stop()
        capturer?.stop(); capturer = nil
        framebuffer = nil; injector = nil
        lastCursor = nil
    }

    // MARK: Agent mode

    private func startAgent(_ ch: AgentChannel, preLogin: Bool) {
        link = ch
        isAgent = true
        ch.onMessage = { [weak self] type, body in self?.agentMessage(type, body, preLogin: preLogin) }
        ch.onClose = { [weak self] in DispatchQueue.main.async { self?.agentLinkLost() } }
        ch.startReading(label: "AgentLink")
        let b = CGDisplayBounds(CGMainDisplayID())
        var w = WireWriter()
        w.u8(preLogin ? AgentWire.Kind.loginWindow.rawValue : AgentWire.Kind.user.rawValue)
        w.u16(Int(b.width)); w.u16(Int(b.height))
        ch.send(.hello, w.bytes)
        if !preLogin {
            ch.send(.allowSleep, [allowSleep ? 1 : 0])
            // The daemon owns the listener; tell it the port Preferences asks for (sent on every
            // connect, and Preferences' save reconnects us).
            var p = WireWriter(); p.u16(config.port)
            ch.send(.port, p.bytes)
        }
        reportedNative = (Int(b.width), Int(b.height))
        installDisplayWatch()
        RFBLog.info("agent: connected to daemon as \(preLogin ? "login-window" : "user") agent")
        state = .running
    }

    /// Display mode changes (e.g. the login window switching resolution right after it appears):
    /// tell the daemon, which re-activates us at the new size (or keeps a scaled size for viewers
    /// that can't follow a resize).
    private func installDisplayWatch() {
        guard !displayWatchInstalled else { return }
        displayWatchInstalled = true
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        CGDisplayRegisterReconfigurationCallback({ _, flags, ctx in
            guard !flags.contains(.beginConfigurationFlag), let ctx = ctx else { return }
            let me = Unmanaged<VNCServerController>.fromOpaque(ctx).takeUnretainedValue()
            // Coalesce the burst of callbacks a mode switch produces.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { me.reportNativeSizeIfChanged() }
        }, ctx)
    }

    private func reportNativeSizeIfChanged() {
        guard isAgent, let link = link else { return }
        let b = CGDisplayBounds(CGMainDisplayID())
        let now = (Int(b.width), Int(b.height))
        guard now != reportedNative else { return }
        reportedNative = now
        RFBLog.info("agent: display is now \(now.0)x\(now.1) — telling daemon")
        var w = WireWriter(); w.u16(now.0); w.u16(now.1)
        link.send(.nativeSize, w.bytes)
    }

    /// Reader thread → main queue.
    private func agentMessage(_ type: AgentWire.Msg, _ body: [UInt8], preLogin: Bool) {
        var r = WireReader(body)
        switch type {
        case .activate:
            guard let w = r.u16(), let h = r.u16() else { return }
            DispatchQueue.main.async { self.activate(width: w, height: h, preLogin: preLogin) }
        case .deactivate:
            DispatchQueue.main.async {
                RFBLog.info("agent: deactivated by daemon")
                self.stopCapture()
            }
        case .key:
            guard !config.viewOnly, let ks = r.u32(), let d = r.u8() else { return }
            DispatchQueue.main.async { self.injector?.handleKey(ks, down: d != 0) }
        case .pointer:
            guard !config.viewOnly, let x = r.u16(), let y = r.u16(), let b = r.u8() else { return }
            DispatchQueue.main.async { self.injector?.handlePointer(x: x, y: y, buttons: b) }
        case .clientCut:
            guard let text = String(bytes: r.rest(), encoding: .utf8) else { return }
            DispatchQueue.main.async { self.clipboard.setLocalClipboard(text) }
        case .cursorMode:
            guard let v = r.u8() else { return }
            DispatchQueue.main.async { self.viewersDrawCursor = v != 0; self.applyCursorVisibility() }
        case .clients:
            guard let n = r.u16() else { return }
            DispatchQueue.main.async { self.agentClients = n; self.onStateChange?(self.state) }
        default:
            break
        }
    }

    /// The daemon made us the visible session: capture at the size it asked for and stream frames.
    private func activate(width: Int, height: Int, preLogin: Bool) {
        stopCapture()
        let gen = activation
        let id = CGMainDisplayID()
        let fb = Framebuffer(width: width, height: height)
        framebuffer = fb
        let inj = InputInjector(displayID: id)
        inj.frameSize = CGSize(width: width, height: height)   // scaled against live display bounds
        injector = inj
        RFBLog.info("agent: activated at \(width)x\(height)")

        let forceDS = ProcessInfo.processInfo.environment["KMACVNC_FORCE_DISPLAYSTREAM"] != nil
        startCapture(fb: fb, displayID: id, preferDisplayStream: preLogin || forceDS,
                     outputSize: (width, height)) { [weak self] cap in
            DispatchQueue.main.async {
                guard let self = self else { cap?.stop(); return }
                guard gen == self.activation, self.isAgent else { cap?.stop(); return }   // superseded
                guard let cap = cap else { RFBLog.error("agent: capture could not be started"); return }
                self.capturer = cap
                var sentFull = false
                cap.onFrame = { [weak self, weak fb] rects in
                    guard let self = self, let fb = fb else { return }
                    // First frame after activation is always whole: the daemon's framebuffer
                    // still holds the previous session's picture.
                    let list = sentFull ? rects : [fb.bounds]
                    sentFull = true
                    self.sendFrame(fb, list)
                }
                cap.onResize = { [weak self] in
                    self?.injector?.updateDisplayBounds()
                }
                if !preLogin { self.startClipboard() }
                self.startCursorTracking()
                self.applyCursorVisibility()
            }
        }
    }

    private func sendFrame(_ fb: Framebuffer, _ rects: [RFBRect]) {
        guard let link = link else { return }
        let clipped = rects.map { $0.intersection(fb.bounds) }.filter { !$0.isEmpty }
        guard !clipped.isEmpty else { return }
        var w = WireWriter()
        w.u16(fb.width); w.u16(fb.height); w.u16(min(clipped.count, 0xFFFF))
        for r in clipped.prefix(0xFFFF) {
            w.u16(r.x); w.u16(r.y); w.u16(r.width); w.u16(r.height)
            w.pixels(fb.snapshot(r))
        }
        link.send(.frame, w.bytes)
    }

    private func agentLinkLost() {
        guard link != nil else { return }   // we closed it ourselves
        link = nil
        isAgent = false
        stopCapture()
        state = .failed("Lost connection to the KMacVNC daemon")
        // Menu-bar app: try again shortly (headless agents exit on failure and launchd restarts them).
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.start(retryWhileBusy: 30) }
    }

    // MARK: Clipboard / cursor (either mode)

    private func startClipboard() {
        clipboard.onLocalClipboardChanged = { [weak self] text in
            guard let self = self else { return }
            if self.isAgent { self.link?.send(.clip, Array(text.utf8)) }
            else { self.rfbServer?.sendServerCutText(text) }
        }
        clipboard.start()
    }

    // Poll the current system cursor and push it as a RichCursor so the client sees the real pointer.
    private func startCursorTracking() {
        // Main queue: NSCursor / AppKit drawing aren't meant for background threads.
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 0.3, repeating: 0.3)
        t.setEventHandler { [weak self] in
            guard let self = self, let cur = CursorCapture.current() else { return }
            let firstShape = self.lastCursor == nil
            defer { if firstShape { self.applyCursorVisibility() } }
            if self.isAgent {
                if let last = self.lastCursor, last.hotX == cur.hotX, last.hotY == cur.hotY,
                   last.pixels == cur.pixels, last.mask == cur.mask { return }
                self.lastCursor = cur
                var w = WireWriter()
                w.u16(cur.width); w.u16(cur.height); w.u16(cur.hotX); w.u16(cur.hotY)
                w.pixels(cur.pixels); w.raw(cur.mask)
                self.link?.send(.cursor, w.bytes)
            } else {
                self.lastCursor = cur
                self.rfbServer?.setCursor(cur)
            }
        }
        cursorTimer = t; t.resume()
    }

    // MARK: RFBServerDelegate (events arrive on client threads; forward to injector)

    func rfb(_ session: RFBSession, key keysym: UInt32, down: Bool) {
        guard !config.viewOnly else { return }
        DispatchQueue.main.async { self.injector?.handleKey(keysym, down: down) }
    }
    func rfb(_ session: RFBSession, pointerAt x: Int, y: Int, buttons: UInt8) {
        guard !config.viewOnly else { return }
        DispatchQueue.main.async { self.injector?.handlePointer(x: x, y: y, buttons: buttons) }
    }
    func rfb(_ session: RFBSession, clientCutText text: String) {
        DispatchQueue.main.async { self.clipboard.setLocalClipboard(text) }
    }
    func rfbDidConnect(_ session: RFBSession) {
        RFBLog.info("client \(session.peer) connected (\(clientCount) total)")
        if let c = CursorCapture.current() { session.setCursor(c) }
        DispatchQueue.main.async { self.onStateChange?(self.state) }
    }
    func rfbDidDisconnect(_ session: RFBSession) {
        // The session is still listed until it returns; recount shortly after.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            self.onStateChange?(self.state)
            self.updateStandaloneCursorMode()
        }
    }
    func rfbDidChangeEncodings(_ session: RFBSession) {
        DispatchQueue.main.async { self.updateStandaloneCursorMode() }
    }

    private func updateStandaloneCursorMode() {
        guard !isAgent, let server = rfbServer else { return }
        viewersDrawCursor = server.allClientsDrawCursor
        applyCursorVisibility()
    }

    /// Main queue. Leave the pointer out of frames only when viewers draw it and we've sent a shape.
    private func applyCursorVisibility() {
        capturer?.setShowsCursor(!(viewersDrawCursor && lastCursor != nil))
    }
}

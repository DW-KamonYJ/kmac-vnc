import Foundation
import AppKit
import RFBCore

// Entry point. Two modes:
//   * default: menu-bar app (LSUIElement) with GUI controls.
//   * --headless: no menu bar, runs the server from CLI/defaults (for launchd use).
//   * --help: usage.

let args = Array(CommandLine.arguments.dropFirst())

if args.contains("--help") || args.contains("-h") {
    print("""
    KMacVNC — a VNC (RFB) server for macOS (HKAI)

    Usage: KMacVNC [options]
      --headless            Run without the menu-bar UI (for launchd / SSH).
      --daemon              Root system service: owns the VNC port and viewer connections and relays
                            them to the active session agent (login window or logged-in user).
      --agent               Headless session agent for a running --daemon (no listener of its own).
      --socket PATH         Daemon/agent socket (default \(AgentWire.defaultSocketPath)).
      --port N              Listen port (default 5900).
      --name NAME           Desktop name shown to viewers.
      --password PW         VNC password (max 8 chars significant). Omit for no auth.
      --password-file PATH  Read the password from the first line of PATH (used by the pre-login agent).
      --no-auth             Explicitly disable authentication.
      --view-only           Ignore keyboard/mouse from clients.
      --localhost           Bind to 127.0.0.1 only (use with `ssh -L`).
      --fps N               Max capture frames/sec (default 30).
      --help                This help.

    Permissions required (System Settings › Privacy & Security):
      • Screen Recording  — to capture the display.
      • Accessibility     — to inject keyboard/mouse (not needed with --view-only).
    """)
    exit(0)
}

guard #available(macOS 13.0, *) else {
    FileHandle.standardError.write("KMacVNC requires macOS 13 or later.\n".data(using: .utf8)!)
    exit(1)
}

RFBLog.level = args.contains("--debug") ? .debug : .info

let socketPath: String = {
    if let i = args.firstIndex(of: "--socket"), i + 1 < args.count { return args[i + 1] }
    return AgentWire.defaultSocketPath
}()

if args.contains("--daemon") {
    // System service: no GUI session, so no NSApplication — just sockets and a dispatch main loop.
    var config = ServerConfig()
    config.applyArguments(args)
    let daemon = VNCDaemon(config: config, socketPath: socketPath)
    do { try daemon.start() } catch {
        RFBLog.error("daemon failed to start: \(error)")
        exit(1)
    }
    signal(SIGPIPE, SIG_IGN)
    signal(SIGTERM) { _ in unlink(socketPath); exit(0) }
    signal(SIGINT) { _ in unlink(socketPath); exit(0) }
    withExtendedLifetime(daemon) { dispatchMain() }
} else if args.contains("--headless") {
    // Headless: build the controller directly, no AppKit status bar. We still need a run loop
    // (ScreenCaptureKit and CGEvent require one), and an NSApplication in .accessory mode gives us that.
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)   // no Dock icon, but a real GUI app so capture/input work
    let agent = args.contains("--agent")
    var config = ServerConfig.load(includePassword: !agent)
    config.applyArguments(args)
    let controller = VNCServerController(config: config, agentSocketPath: agent ? socketPath : nil, requireAgent: agent)
    controller.onStateChange = { state in
        switch state {
        case .running: RFBLog.info("server running on port \(config.port)")
        case .failed(let m):
            RFBLog.error(m)
            // Let launchd (KeepAlive + ThrottleInterval) retry from a clean process.
            exit(1)
        case .stopped: RFBLog.info("server stopped")
        }
    }
    controller.start(retryWhileBusy: 20)
    // Standalone CLI server gets browser file transfer too (session agents leave it to the menu-bar app).
    let fileTransfer = agent ? nil : FileTransferServer.start(for: config)
    signal(SIGTERM) { _ in exit(0) }
    signal(SIGINT) { _ in exit(0) }
    withExtendedLifetime(fileTransfer) { app.run() }
} else {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)   // LSUIElement — no Dock icon
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}

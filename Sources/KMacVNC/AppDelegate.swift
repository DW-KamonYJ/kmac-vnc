import Foundation
import AppKit
import CoreGraphics
import RFBCore

@available(macOS 13.0, *)
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var controller: VNCServerController!
    private var prefsWindow: PreferencesWindowController?
    private var fileTransfer: FileTransferServer?
    /// Set when the user clicks Start, so a failure gets a visible alert instead of just an icon change.
    private var reportNextFailure = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupFileLogging()

        var config = ServerConfig.load()
        config.applyArguments(Array(CommandLine.arguments.dropFirst()))

        // If the KMacVNC system service is installed, act as its agent for this session (viewers
        // then survive login/logout); otherwise serve standalone.
        controller = VNCServerController(config: config, agentSocketPath: AgentWire.defaultSocketPath)
        // State changes only need to refresh the icon; the menu itself is rebuilt lazily every
        // time it opens (menuNeedsUpdate), which is immune to async timing.
        controller.onStateChange = { [weak self] state in
            DispatchQueue.main.async { self?.handleStateChange(state) }
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        statusItem.menu = menu
        updateIcon()

        // Auto-start unless the user disabled it.
        if !UserDefaults.standard.bool(forKey: "doNotAutoStart") {
            // Right after login the pre-login agent may still hold the port for a moment.
            controller.start(retryWhileBusy: 15)
        }
        fileTransfer = FileTransferServer.start(for: config)
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.stop()
    }

    // MARK: Status item icon

    private func updateIcon() {
        let name: String
        switch controller.state {
        case .running: name = controller.clientCount > 0 ? "bolt.horizontal.circle.fill" : "display"
        case .stopped: name = "display"
        case .failed: name = "exclamationmark.triangle.fill"
        }
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "KMacVNC")
        img?.isTemplate = true
        statusItem.button?.image = img
    }

    // MARK: NSMenuDelegate — rebuild from the live state each time the menu opens

    func menuNeedsUpdate(_ menu: NSMenu) {
        updateIcon()
        menu.removeAllItems()

        let statusLine: String
        switch controller.state {
        case .running:
            let ip = PrimaryIP.address() ?? "this Mac"
            let via = controller.isAgent ? ", via system service" : ""
            statusLine = "Running — \(ip):\(controller.currentConfig.port)  (\(controller.clientCount) connected\(via))"
        case .stopped:
            statusLine = "Stopped"
        case .failed(let msg):
            statusLine = "Error: \(msg)"
        }
        let header = NSMenuItem(title: statusLine, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        let isRunning = (controller.state == .running)
        let toggle = NSMenuItem(title: isRunning ? "Stop Server" : "Start Server",
                                action: isRunning ? #selector(stopServer) : #selector(startServer),
                                keyEquivalent: "s")
        toggle.target = self
        menu.addItem(toggle)

        let prefs = NSMenuItem(title: "Preferences…", action: #selector(openPrefs), keyEquivalent: ",")
        prefs.target = self
        menu.addItem(prefs)

        if let ft = fileTransfer {
            let ip = PrimaryIP.address() ?? "localhost"
            let url = NSMenuItem(title: "File Transfer — http://\(ip):\(ft.port)", action: #selector(openTransferPage), keyEquivalent: "")
            url.target = self; menu.addItem(url)
            let folder = NSMenuItem(title: "Open Transfer Folder", action: #selector(openTransferFolder), keyEquivalent: "")
            folder.target = self; menu.addItem(folder)
        }

        menu.addItem(.separator())
        if !Permissions.hasScreenRecording {
            let i = NSMenuItem(title: "Grant Screen Recording…", action: #selector(grantScreen), keyEquivalent: "")
            i.target = self; menu.addItem(i)
        }
        let sleep = NSMenuItem(title: "Allow Mac to Sleep", action: #selector(toggleAllowSleep), keyEquivalent: "")
        sleep.target = self
        sleep.state = controller.allowSleep ? .on : .off
        sleep.toolTip = "Off: the Mac stays awake so remote viewers can always connect (the display still sleeps)."
        menu.addItem(sleep)

        if !controller.currentConfig.viewOnly && !Permissions.hasAccessibility {
            let i = NSMenuItem(title: "Grant Accessibility (input)…", action: #selector(grantAX), keyEquivalent: "")
            i.target = self; menu.addItem(i)
        }
        if !Permissions.hasScreenRecording || (!controller.currentConfig.viewOnly && !Permissions.hasAccessibility) {
            let i = NSMenuItem(title: "Relaunch KMacVNC (after granting)", action: #selector(relaunch), keyEquivalent: "")
            i.target = self; menu.addItem(i)
        }

        menu.addItem(.separator())
        let about = NSMenuItem(title: "About KMacVNC", action: #selector(about), keyEquivalent: "")
        about.target = self; menu.addItem(about)
        let quit = NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q")
        quit.target = self; menu.addItem(quit)
    }

    // MARK: Actions

    @objc private func startServer() {
        reportNextFailure = true
        controller.start()
    }

    private func handleStateChange(_ state: VNCServerController.State) {
        updateIcon()
        switch state {
        case .running, .stopped:
            reportNextFailure = false
        case .failed(let msg):
            guard reportNextFailure else { return }
            reportNextFailure = false
            showStartFailure(msg)
        }
    }

    private func showStartFailure(_ msg: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = "KMacVNC could not start"
        let needsScreen = !Permissions.hasScreenRecording
        if needsScreen {
            a.informativeText = "\(msg).\n\nEnable KMacVNC in System Settings › Privacy & Security › Screen & System Audio Recording, then relaunch KMacVNC — macOS only applies the permission after a restart of the app."
            a.addButton(withTitle: "Relaunch KMacVNC")
            a.addButton(withTitle: "Open Settings")
            a.addButton(withTitle: "Cancel")
        } else {
            a.informativeText = msg
            a.addButton(withTitle: "OK")
        }
        let r = a.runModal()
        guard needsScreen else { return }
        if r == .alertFirstButtonReturn { relaunch() }
        else if r == .alertSecondButtonReturn { Permissions.openScreenRecordingSettings() }
    }

    @objc private func relaunch() {
        // Spawn a detached `open` that waits for us to exit, then quit.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        try? p.run()
        NSApp.terminate(nil)
    }
    @objc private func stopServer() { controller.stop() }
    @objc private func grantScreen() { Permissions.openScreenRecordingSettings() }
    @objc private func grantAX() { Permissions.requestAccessibility(); Permissions.openAccessibilitySettings() }

    @objc private func openPrefs() {
        if prefsWindow == nil {
            prefsWindow = PreferencesWindowController(
                config: controller.currentConfig,
                runningPort: { [weak self] in
                    guard let self = self, self.controller.state == .running else { return nil }
                    return self.controller.currentConfig.port
                },
                onSave: { [weak self] newConfig in
                    newConfig.save()
                    self?.controller.updateConfig(newConfig)
                    self?.fileTransfer?.stop()
                    self?.fileTransfer = FileTransferServer.start(for: newConfig)
                })
        }
        prefsWindow?.showAndFocus()
    }

    @objc private func toggleAllowSleep() { controller.setAllowSleep(!controller.allowSleep) }

    @objc private func openTransferPage() {
        guard let ft = fileTransfer, let u = URL(string: "http://localhost:\(ft.port)/") else { return }
        NSWorkspace.shared.open(u)
    }

    @objc private func openTransferFolder() {
        guard let ft = fileTransfer else { return }
        NSWorkspace.shared.open(ft.folder)
    }

    @objc private func about() {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "KMacVNC"
        a.informativeText = "A VNC (RFB) server for macOS.\nHKAI\n\nListens for standard VNC viewers over RFB 3.3-3.8 with VNC authentication.\n\nNote: standard VNC authentication is not encrypted. For encryption, enable \u{201C}Localhost only\u{201D} and use an SSH tunnel."
        a.addButton(withTitle: "OK")
        a.runModal()
    }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: Logging

    /// Mirror RFBLog to ~/Library/Logs/KMacVNC.log so a GUI launch (where stderr is invisible)
    /// still leaves a diagnosable trail.
    private func setupFileLogging() {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs", isDirectory: true)
        let url = dir.appendingPathComponent("KMacVNC.log")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        handle.seekToEndOfFile()
        let stderrSink = RFBLog.sink
        RFBLog.sink = { lvl, msg in
            stderrSink(lvl, msg)   // keep stderr too
            let ts = ISO8601DateFormatter().string(from: Date())
            handle.write("\(ts) [\(lvl.tag)] \(msg)\n".data(using: .utf8) ?? Data())
        }
        RFBLog.info("KMacVNC launched (logging to \(url.path))")
    }
}

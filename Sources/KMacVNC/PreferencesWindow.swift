import Foundation
import AppKit
import RFBCore

/// Simple programmatic preferences window (no nib) for port, name, password, and options.
final class PreferencesWindowController: NSWindowController, NSWindowDelegate {
    private let onSave: (ServerConfig) -> Void
    private var config: ServerConfig
    /// The port our own server currently occupies (if running), so we don't flag it as "in use".
    private let runningPort: () -> Int?

    private let portField = NSTextField()
    private let portStatusLabel = NSTextField(labelWithString: "")
    private let nameField = NSTextField()
    private let passwordField = NSSecureTextField()
    private let fpsField = NSTextField()
    private let viewOnlyCheck = NSButton(checkboxWithTitle: "View only (ignore keyboard & mouse)", target: nil, action: nil)
    private let localhostCheck = NSButton(checkboxWithTitle: "Localhost only (require SSH tunnel)", target: nil, action: nil)
    private let autostartCheck = NSButton(checkboxWithTitle: "Start server automatically on launch", target: nil, action: nil)

    init(config: ServerConfig, runningPort: @escaping () -> Int? = { nil },
         onSave: @escaping (ServerConfig) -> Void) {
        self.config = config; self.onSave = onSave; self.runningPort = runningPort
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 340),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "KMacVNC Preferences"
        super.init(window: w)
        w.delegate = self
        buildUI()
    }
    required init?(coder: NSCoder) { fatalError() }

    func showAndFocus() {
        loadValues()
        NSApp.activate(ignoringOtherApps: true)
        window?.center(); showWindow(nil); window?.makeKeyAndOrderFront(nil)
    }

    private func row(_ label: String, _ field: NSView, y: CGFloat) -> [NSView] {
        let l = NSTextField(labelWithString: label)
        l.frame = NSRect(x: 20, y: y, width: 110, height: 22)
        l.alignment = .right
        field.frame = NSRect(x: 140, y: y, width: 240, height: 24)
        return [l, field]
    }

    private func buildUI() {
        guard let content = window?.contentView else { return }
        var views: [NSView] = []

        // Port row: a narrow field + a "Check" button + a live status label underneath.
        let portLabel = NSTextField(labelWithString: "Port:")
        portLabel.frame = NSRect(x: 20, y: 292, width: 110, height: 22); portLabel.alignment = .right
        portField.frame = NSRect(x: 140, y: 290, width: 90, height: 24)
        portField.target = self; portField.action = #selector(portEdited)
        let checkBtn = NSButton(title: "Check", target: self, action: #selector(checkPortTapped))
        checkBtn.frame = NSRect(x: 238, y: 288, width: 70, height: 28)
        portStatusLabel.frame = NSRect(x: 140, y: 270, width: 260, height: 16)
        portStatusLabel.font = .systemFont(ofSize: 11)
        portStatusLabel.textColor = .secondaryLabelColor
        views += [portLabel, portField, checkBtn, portStatusLabel]

        views += row("Desktop name:", nameField, y: 238)
        views += row("Password:", passwordField, y: 206)
        views += row("Max FPS:", fpsField, y: 174)
        for (i, c) in [viewOnlyCheck, localhostCheck, autostartCheck].enumerated() {
            c.frame = NSRect(x: 140, y: 140 - CGFloat(i) * 26, width: 300, height: 20)
            views.append(c)
        }
        let save = NSButton(title: "Save", target: self, action: #selector(saveTapped))
        save.frame = NSRect(x: 320, y: 16, width: 80, height: 30); save.keyEquivalent = "\r"
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelTapped))
        cancel.frame = NSRect(x: 230, y: 16, width: 80, height: 30)
        views += [save, cancel]
        views.forEach { content.addSubview($0) }
    }

    // MARK: Port availability

    /// Probe the port in the field; if it's taken (and not our own), show a red note + a free one.
    @discardableResult
    private func checkPort(showWhenFine: Bool) -> Bool {
        guard let p = Int(portField.stringValue), (1...65535).contains(p) else {
            setPortStatus("Enter a port between 1 and 65535.", ok: false); return false
        }
        // Our own running server holds this port — that's fine, it will rebind on save.
        if runningPort() == p {
            setPortStatus("In use by KMacVNC (will restart on this port).", ok: true); return true
        }
        switch probePort(p, localhostOnly: localhostCheck.state == .on) {
        case .available:
            if showWhenFine { setPortStatus("Port \(p) is available.", ok: true) } else { portStatusLabel.stringValue = "" }
            return true
        case .inUse:
            let free = firstAvailablePort(from: p + 1, localhostOnly: localhostCheck.state == .on)
            let hint = free.map { " Next free: \($0)." } ?? ""
            setPortStatus("Port \(p) is already in use.\(hint)", ok: false)
            return false
        case .denied:
            setPortStatus("Port \(p) needs elevated privileges (try ≥ 1024).", ok: false); return false
        case .invalid:
            setPortStatus("Invalid port.", ok: false); return false
        case .error(let m):
            setPortStatus("Could not check: \(m)", ok: false); return false
        }
    }

    private func setPortStatus(_ text: String, ok: Bool) {
        portStatusLabel.stringValue = text
        portStatusLabel.textColor = ok ? .secondaryLabelColor : .systemRed
    }

    @objc private func checkPortTapped() { checkPort(showWhenFine: true) }
    @objc private func portEdited() { checkPort(showWhenFine: true) }

    private func loadValues() {
        portField.stringValue = String(config.port)
        nameField.stringValue = config.desktopName
        passwordField.stringValue = config.password ?? ""
        fpsField.stringValue = String(config.fps)
        viewOnlyCheck.state = config.viewOnly ? .on : .off
        localhostCheck.state = config.localhostOnly ? .on : .off
        autostartCheck.state = UserDefaults.standard.bool(forKey: "doNotAutoStart") ? .off : .on
        checkPort(showWhenFine: true)   // show availability as soon as the window opens
    }

    @objc private func saveTapped() {
        config.port = Int(portField.stringValue) ?? config.port
        config.desktopName = nameField.stringValue.isEmpty ? "KMacVNC" : nameField.stringValue
        let pw = passwordField.stringValue
        config.password = pw.isEmpty ? nil : pw
        config.fps = max(1, min(60, Int(fpsField.stringValue) ?? config.fps))
        config.viewOnly = viewOnlyCheck.state == .on
        config.localhostOnly = localhostCheck.state == .on
        UserDefaults.standard.set(autostartCheck.state == .off, forKey: "doNotAutoStart")

        // Port-in-use guard: if the chosen port is taken by another process, offer the next free one.
        if runningPort() != config.port,
           probePort(config.port, localhostOnly: config.localhostOnly) == .inUse {
            let free = firstAvailablePort(from: config.port + 1, localhostOnly: config.localhostOnly)
            let a = NSAlert()
            a.messageText = "Port \(config.port) is already in use"
            a.informativeText = free != nil
                ? "Another program is listening on port \(config.port) (you mentioned a device already on 5900). Use the next free port \(free!) instead?"
                : "Another program is listening on port \(config.port), and no free port was found nearby. Pick a different one."
            if let free = free {
                a.addButton(withTitle: "Use \(free)")
                a.addButton(withTitle: "Keep \(config.port)")
                a.addButton(withTitle: "Cancel")
                switch a.runModal() {
                case .alertFirstButtonReturn:
                    config.port = free; portField.stringValue = String(free)
                case .alertSecondButtonReturn:
                    break   // keep it anyway (user may know the other binding will free up)
                default:
                    return  // cancel
                }
            } else {
                a.addButton(withTitle: "OK")
                a.runModal()
                return
            }
        }

        if config.password == nil && !config.localhostOnly {
            let a = NSAlert()
            a.messageText = "No password set"
            a.informativeText = "Without a password anyone on the network can control this Mac. Continue?"
            a.addButton(withTitle: "Continue"); a.addButton(withTitle: "Cancel")
            if a.runModal() != .alertFirstButtonReturn { return }
        }
        onSave(config)
        window?.close()
    }

    @objc private func cancelTapped() { window?.close() }
}

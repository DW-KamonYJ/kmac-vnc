import Foundation
import AppKit
import CoreGraphics
import RFBCore
import CLegacyInput

/// Turns RFB key/pointer events into synthetic macOS input.
/// User session: CGEvent (needs the Accessibility permission). Login window: the legacy
/// CGPostKeyboardEvent / CGPostMouseEvent calls RealVNC's vncagent uses — CGEvent keyboard input
/// does not reach the login window's password field.
final class InputInjector {
    private let displayID: CGDirectDisplayID
    private var displayBounds: CGRect
    private var currentFlags: CGEventFlags = []
    private var capsLocked = false
    private var lastButtons: UInt8 = 0
    private var lastPos = CGPoint.zero
    private let source = CGEventSource(stateID: .hidSystemState)
    private let layout = KeyboardLayout()
    /// keysym → (keycode, extra flags) used on key-down, so the matching key-up hits the same key.
    private var pressed: [UInt32: (CGKeyCode, CGEventFlags)] = [:]
    /// Keycode RealVNC uses for characters the layout can't type: unassigned on Apple keyboards,
    /// so the attached Unicode string is delivered without also triggering a real key (e.g. kVK_ANSI_A = 0).
    private static let unicodeFallbackKey: CGKeyCode = 0x70
    private let legacy = Session.isLoginWindow || ProcessInfo.processInfo.environment["KMACVNC_LEGACY_INPUT"] != nil
    private var lastActivity = Date.distantPast
    /// Multi-click tracking. Synthetic CGEvents don't get a click count from the HID system, so
    /// without this every press reads as a single click and double-clicks never register.
    private var clickCount = 0
    private var lastClickTime: TimeInterval = 0
    private var lastClickPos = CGPoint.zero
    private var lastClickButton: CGMouseButton?
    /// Max pointer travel between presses that still counts as the same multi-click (points).
    private static let multiClickSlop: CGFloat = 5
    /// Size of the framebuffer viewers see. Pointer coordinates are in this space and are scaled to
    /// the display's *current* bounds on every event — the display mode can change underneath us
    /// (the login window switches resolution a moment after it appears).
    var frameSize: CGSize?

    init(displayID: CGDirectDisplayID) {
        self.displayID = displayID
        self.displayBounds = CGDisplayBounds(displayID)
        if legacy { RFBLog.info("input: using legacy CGPost* injection (login window)") }
    }

    /// Wake the display / reset idle on remote input (throttled), like RealVNC.
    private func noteActivity() {
        let now = Date()
        guard now.timeIntervalSince(lastActivity) > 5 else { return }
        lastActivity = now
        kv_declare_user_activity()
    }

    func updateDisplayBounds() { displayBounds = CGDisplayBounds(displayID) }

    // MARK: Keyboard

    func handleKey(_ keysym: UInt32, down: Bool) {
        noteActivity()
        RFBLog.debug("key 0x\(String(keysym, radix: 16)) \(down ? "down" : "up") flags=0x\(String(currentFlags.rawValue, radix: 16))")
        // Modifier keys: adjust the flag mask and emit a keycode event so flagsChanged fires.
        if let (mod, vk) = Keysym.modifier(for: keysym, altIsCommand: UserDefaults.standard.bool(forKey: "altIsCommand")) {
            let bit: CGEventFlags
            switch mod {
            case .shift: bit = .maskShift
            case .control: bit = .maskControl
            case .option: bit = .maskAlternate
            case .command: bit = .maskCommand
            case .capsLock:
                if down { capsLocked.toggle() }
                if capsLocked { currentFlags.insert(.maskAlphaShift) } else { currentFlags.remove(.maskAlphaShift) }
                postKey(vk, down: down)
                return
            }
            if down { currentFlags.insert(bit) } else { currentFlags.remove(bit) }
            postKey(vk, down: down)
            return
        }

        // Known hardware keys (arrows, F-keys, keypad, etc.)
        if let vk = Keysym.virtualKey(for: keysym) {
            postKey(vk, down: down)
            return
        }

        guard let scalar = Keysym.unicodeScalar(for: keysym) else { return }

        if !down, let (vk, extra) = pressed.removeValue(forKey: keysym) {
            postKey(vk, down: false, flags: currentFlags.union(extra))
            return
        }

        // Printable character → the physical key that types it on the current layout (RealVNC's
        // approach). Posting the real keycode is what lets ⌘C / ⌘V / ⌃C etc. reach key equivalents.
        let shortcut = !currentFlags.isDisjoint(with: [.maskCommand, .maskControl])
        var lookup = scalar
        if shortcut, let lower = String(scalar).lowercased().unicodeScalars.first,
           String(lower) != String(scalar), layout.stroke(for: lower) != nil {
            // Viewers often send "C" for ⌃C/⌘C; use the unshifted key and keep only the user's real ⇧.
            lookup = lower
        }
        if let stroke = layout.stroke(for: lookup) {
            var extra: CGEventFlags = []
            if stroke.shift { extra.insert(.maskShift) }
            if stroke.option { extra.insert(.maskAlternate) }
            // Plain typing: the layout decides ⇧/⌥ (client keysym is already the final character).
            // Shortcuts: keep every modifier the user holds.
            let flags = shortcut ? currentFlags.union(extra)
                                 : currentFlags.subtracting([.maskShift, .maskAlternate]).union(extra)
            if down { pressed[keysym] = (stroke.keyCode, flags.subtracting(currentFlags)) }
            postKey(stroke.keyCode, down: down, flags: flags)
            return
        }

        // Not typeable on this layout: inject as Unicode on an unused keycode. Skipped while ⌃/⌘ is
        // held (a Unicode string can't form a shortcut), same as RealVNC.
        if shortcut {
            RFBLog.debug("cannot enter keysym 0x\(String(keysym, radix: 16)) as a shortcut on this layout")
            return
        }
        postUnicode(scalar, down: down)
    }

    private func postKey(_ vk: CGKeyCode, down: Bool, flags: CGEventFlags? = nil) {
        if legacy { legacyKey(vk, down: down, flags: flags ?? currentFlags); return }
        guard let e = CGEvent(keyboardEventSource: source, virtualKey: vk, keyDown: down) else { return }
        e.flags = flags ?? currentFlags
        e.post(tap: .cghidEventTap)
    }

    /// The legacy API carries no flags: the system tracks modifier keys itself. So when the character
    /// needs a different ⇧/⌥ state than the one physically "held", toggle it around the key-down
    /// (RealVNC's keyboard state machine does the same).
    private func legacyKey(_ vk: CGKeyCode, down: Bool, flags: CGEventFlags) {
        guard down else { _ = kv_post_key(vk, 0); return }
        var before: [(CGKeyCode, Bool)] = [], after: [(CGKeyCode, Bool)] = []
        for (bit, modKey) in [(CGEventFlags.maskShift, CGKeyCode(0x38)), (.maskAlternate, CGKeyCode(0x3A))] {
            let want = flags.contains(bit), have = currentFlags.contains(bit)
            if want && !have { before.append((modKey, true)); after.append((modKey, false)) }
            if !want && have { before.append((modKey, false)); after.append((modKey, true)) }
        }
        before.forEach { _ = kv_post_key($0.0, $0.1 ? 1 : 0) }
        _ = kv_post_key(vk, 1)
        after.forEach { _ = kv_post_key($0.0, $0.1 ? 1 : 0) }
    }

    private func postUnicode(_ scalar: Unicode.Scalar, down: Bool) {
        guard let e = CGEvent(keyboardEventSource: source, virtualKey: Self.unicodeFallbackKey, keyDown: down) else { return }
        var utf16 = Array(String(scalar).utf16)
        e.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
        e.flags = currentFlags
        e.post(tap: .cghidEventTap)
    }

    // MARK: Pointer

    /// `x`,`y` are framebuffer coordinates (top-left origin, same as the capture).
    func handlePointer(x: Int, y: Int, buttons: UInt8) {
        displayBounds = CGDisplayBounds(displayID)
        let sx = frameSize.map { displayBounds.width / max($0.width, 1) } ?? 1
        let sy = frameSize.map { displayBounds.height / max($0.height, 1) } ?? 1
        let pt = CGPoint(x: displayBounds.origin.x + CGFloat(x) * sx, y: displayBounds.origin.y + CGFloat(y) * sy)
        lastPos = pt
        if buttons != lastButtons { noteActivity() }

        if legacy {
            // One call carries position + full button state (moves, drags and clicks alike).
            _ = kv_post_mouse(pt.x, pt.y, Int32(buttons & 1), Int32((buttons >> 2) & 1), Int32((buttons >> 1) & 1))
            let pressed = buttons & ~lastButtons
            if pressed & 0b1000 != 0 { _ = kv_post_scroll(3, 0) }
            if pressed & 0b10000 != 0 { _ = kv_post_scroll(-3, 0) }
            if pressed & 0b100000 != 0 { _ = kv_post_scroll(0, 3) }
            if pressed & 0b1000000 != 0 { _ = kv_post_scroll(0, -3) }
            lastButtons = buttons
            return
        }

        // Wheel (bits 3..6): button 4 up, 5 down, 6 left, 7 right — edge-triggered on press.
        let pressed = buttons & ~lastButtons
        if pressed & 0b1000 != 0 { scroll(dy: 3) }
        if pressed & 0b10000 != 0 { scroll(dy: -3) }
        if pressed & 0b100000 != 0 { scroll(dx: 3) }
        if pressed & 0b1000000 != 0 { scroll(dx: -3) }

        let mouseButtons = buttons & 0b111
        let lastMouse = lastButtons & 0b111
        if mouseButtons == lastMouse {
            // Movement only (possibly with a button held → drag).
            let type: CGEventType = (lastMouse & 1 != 0) ? .leftMouseDragged :
                                    (lastMouse & 4 != 0) ? .rightMouseDragged :
                                    (lastMouse & 2 != 0) ? .otherMouseDragged : .mouseMoved
            let button: CGMouseButton = (lastMouse & 1 != 0) ? .left :
                                        (lastMouse & 4 != 0) ? .right : (lastMouse & 2 != 0) ? .center : .left
            postMouse(type, pt, button: button, clickState: lastMouse != 0 ? clickCount : 0)
        } else {
            emitButtonChanges(old: lastMouse, new: mouseButtons, at: pt)
        }
        lastButtons = buttons
    }

    private func emitButtonChanges(old: UInt8, new: UInt8, at pt: CGPoint) {
        let specs: [(UInt8, CGMouseButton, CGEventType, CGEventType)] = [
            (1, .left,  .leftMouseDown,  .leftMouseUp),
            (2, .center, .otherMouseDown, .otherMouseUp),
            (4, .right, .rightMouseDown, .rightMouseUp),
        ]
        for (bit, btn, downT, upT) in specs {
            let was = old & bit != 0, now = new & bit != 0
            if now && !was { postMouse(downT, pt, button: btn, clickState: registerPress(btn, at: pt)) }
            else if !now && was { postMouse(upT, pt, button: btn, clickState: clickCount) }
        }
    }

    /// Same rule macOS applies to real mice: a press of the same button within the user's
    /// double-click interval and close to the previous one continues the sequence (2 = double,
    /// 3 = triple…); anything else starts over at 1.
    private func registerPress(_ button: CGMouseButton, at pt: CGPoint) -> Int {
        let now = ProcessInfo.processInfo.systemUptime
        let near = abs(pt.x - lastClickPos.x) <= Self.multiClickSlop && abs(pt.y - lastClickPos.y) <= Self.multiClickSlop
        if button == lastClickButton, near, now - lastClickTime <= NSEvent.doubleClickInterval {
            clickCount += 1
        } else {
            clickCount = 1
        }
        lastClickButton = button
        lastClickTime = now
        lastClickPos = pt
        return clickCount
    }

    private func postMouse(_ type: CGEventType, _ pt: CGPoint, button: CGMouseButton, clickState: Int = 0) {
        guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: pt, mouseButton: button) else { return }
        if clickState > 0 { e.setIntegerValueField(.mouseEventClickState, value: Int64(clickState)) }
        e.flags = currentFlags
        e.post(tap: .cghidEventTap)
    }

    private func scroll(dx: Int32 = 0, dy: Int32 = 0) {
        guard let e = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2,
                              wheel1: dy, wheel2: dx, wheel3: 0) else { return }
        e.post(tap: .cghidEventTap)
    }
}

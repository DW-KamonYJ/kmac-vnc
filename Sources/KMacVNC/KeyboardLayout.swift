import Foundation
import Carbon.HIToolbox
import CoreGraphics
import RFBCore

/// Reverse keymap for the *current* macOS keyboard layout: character → (virtual keycode, modifiers).
///
/// Same approach as RealVNC's vncagent: walk every keycode × {none, shift, option, shift+option}
/// through UCKeyTranslate and record which physical key produces each character. Injecting the real
/// keycode (instead of a Unicode string on a dummy key) is what makes shortcuts work — AppKit
/// matches menu key equivalents like ⌘C against the keycode/layout, not the attached string.
final class KeyboardLayout {
    struct Stroke { let keyCode: CGKeyCode; let shift: Bool; let option: Bool }

    private var map: [UInt32: Stroke] = [:]
    private let lock = NSLock()
    private var observer: NSObjectProtocol?

    init() {
        rebuild()
        observer = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil, queue: .main) { [weak self] _ in self?.rebuild() }
    }

    deinit {
        if let o = observer { DistributedNotificationCenter.default().removeObserver(o) }
    }

    func stroke(for scalar: Unicode.Scalar) -> Stroke? {
        lock.lock(); defer { lock.unlock() }
        return map[scalar.value]
    }

    func rebuild() {
        // Prefer the current layout; fall back to the ASCII-capable one (e.g. while a CJK IME is active,
        // whose input source has no UCKeyboardLayout data).
        let sources = [TISCopyCurrentKeyboardLayoutInputSource(), TISCopyCurrentASCIICapableKeyboardLayoutInputSource()]
        var layoutData: CFData?
        for src in sources {
            guard let s = src?.takeRetainedValue(),
                  let ptr = TISGetInputSourceProperty(s, kTISPropertyUnicodeKeyLayoutData) else { continue }
            layoutData = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue()
            break
        }
        guard let data = layoutData, let bytes = CFDataGetBytePtr(data) else {
            RFBLog.warn("keyboard: no Unicode layout data — falling back to Unicode injection")
            return
        }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        let kbdType = UInt32(LMGetKbdType())

        var m: [UInt32: Stroke] = [:]
        // Order matters: the first (simplest) way to type a character wins.
        let levels: [(shift: Bool, option: Bool)] = [(false, false), (true, false), (false, true), (true, true)]
        for level in levels {
            var mods: UInt32 = 0
            if level.shift { mods |= UInt32(shiftKey >> 8) }
            if level.option { mods |= UInt32(optionKey >> 8) }
            for kc in 0..<128 where !Self.isNonCharacterKey(kc) {
                var dead: UInt32 = 0
                var len = 0
                var chars = [UniChar](repeating: 0, count: 4)
                let st = UCKeyTranslate(layout, UInt16(kc), UInt16(kUCKeyActionDown), mods, kbdType,
                                        OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, chars.count, &len, &chars)
                guard st == noErr, len == 1 else { continue }
                let c = UInt32(chars[0])
                if c < 0x20 || c == 0x7F { continue }
                if m[c] == nil { m[c] = Stroke(keyCode: CGKeyCode(kc), shift: level.shift, option: level.option) }
            }
        }
        lock.lock(); map = m; lock.unlock()
        RFBLog.debug("keyboard: layout map rebuilt (\(m.count) characters)")
    }

    /// Keypad, function and modifier keys — handled by the fixed keysym table, never by layout lookup.
    private static func isNonCharacterKey(_ kc: Int) -> Bool {
        switch kc {
        case 0x24, 0x30, 0x33, 0x35, 0x36...0x3F, 0x40, 0x41, 0x43, 0x45, 0x47, 0x4B, 0x4C, 0x4E,
             0x4F, 0x50, 0x51...0x5C, 0x5F...0x7F:
            return true
        default:
            return false
        }
    }
}


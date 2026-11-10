import Foundation

/// Maps X11 keysyms (what RFB KeyEvent carries) to macOS virtual key codes.
///
/// Virtual key codes are plain `UInt16` (identical to CoreGraphics' `CGKeyCode` typealias), and
/// the mappings are expressed as `switch` statements rather than large dictionary literals: a
/// 40-entry `[UInt32: ...]` literal makes the Swift type-checker time out, while a switch is
/// trivial and fast to compile. Printable characters are injected as Unicode via CGEvent
/// (see InputInjector), so only non-character keys need a hardware keycode here.
enum Keysym {

    /// Non-character keysyms → kVK_* virtual key codes (Carbon/HIToolbox values). nil if not mapped.
    static func virtualKey(for keysym: UInt32) -> UInt16? {
        switch keysym {
        case 0xFF08: return 0x33   // BackSpace
        case 0xFF09: return 0x30   // Tab
        case 0xFF0D: return 0x24   // Return
        case 0xFF1B: return 0x35   // Escape
        case 0xFF50: return 0x73   // Home
        case 0xFF51: return 0x7B   // Left
        case 0xFF52: return 0x7E   // Up
        case 0xFF53: return 0x7C   // Right
        case 0xFF54: return 0x7D   // Down
        case 0xFF55: return 0x74   // Page_Up
        case 0xFF56: return 0x79   // Page_Down
        case 0xFF57: return 0x77   // End
        case 0xFF63: return 0x72   // Insert
        case 0xFFFF: return 0x75   // Delete (forward)
        case 0xFFBE: return 0x7A   // F1
        case 0xFFBF: return 0x78   // F2
        case 0xFFC0: return 0x63   // F3
        case 0xFFC1: return 0x76   // F4
        case 0xFFC2: return 0x60   // F5
        case 0xFFC3: return 0x61   // F6
        case 0xFFC4: return 0x62   // F7
        case 0xFFC5: return 0x64   // F8
        case 0xFFC6: return 0x65   // F9
        case 0xFFC7: return 0x6D   // F10
        case 0xFFC8: return 0x67   // F11
        case 0xFFC9: return 0x6F   // F12
        case 0xFF7F: return 0x47   // Num_Lock (→ clear)
        case 0xFF8D: return 0x4C   // KP_Enter
        case 0xFFAB: return 0x45   // KP_Add
        case 0xFFAD: return 0x4E   // KP_Subtract
        case 0xFFAA: return 0x43   // KP_Multiply
        case 0xFFAF: return 0x4B   // KP_Divide
        case 0xFFAE: return 0x41   // KP_Decimal
        case 0xFFB0: return 0x52   // KP_0
        case 0xFFB1: return 0x53   // KP_1
        case 0xFFB2: return 0x54   // KP_2
        case 0xFFB3: return 0x55   // KP_3
        case 0xFFB4: return 0x56   // KP_4
        case 0xFFB5: return 0x57   // KP_5
        case 0xFFB6: return 0x58   // KP_6
        case 0xFFB7: return 0x59   // KP_7
        case 0xFFB8: return 0x5B   // KP_8
        case 0xFFB9: return 0x5C   // KP_9
        default:     return nil
        }
    }

    enum Modifier { case shift, control, option, command, capsLock }

    /// Modifier keysyms → (which flag they toggle, the physical key's virtual keycode). nil otherwise.
    /// `altIsCommand` reproduces RealVNC's default for Windows/Linux viewers (LeftCmdKey=Alt_L,
    /// RightCmdKey=Alt_R): the PC Alt key acts as ⌘, so Alt+C copies. Off by default because Mac
    /// viewers send Alt for ⌥ and Super/Meta for ⌘.
    static func modifier(for keysym: UInt32, altIsCommand: Bool = false) -> (Modifier, UInt16)? {
        if altIsCommand {
            if keysym == 0xFFE9 { return (.command, 0x37) }   // Alt_L → left ⌘
            if keysym == 0xFFEA { return (.command, 0x36) }   // Alt_R → right ⌘
        }
        switch keysym {
        case 0xFFE1: return (.shift, 0x38)     // Shift_L
        case 0xFFE2: return (.shift, 0x3C)     // Shift_R
        case 0xFFE3: return (.control, 0x3B)   // Control_L
        case 0xFFE4: return (.control, 0x3E)   // Control_R
        case 0xFFE9: return (.option, 0x3A)    // Alt_L / Option
        case 0xFFEA: return (.option, 0x3D)    // Alt_R
        case 0xFFE7: return (.command, 0x37)   // Meta_L → Command
        case 0xFFE8: return (.command, 0x36)   // Meta_R
        case 0xFFEB: return (.command, 0x37)   // Super_L (Windows key) → Command
        case 0xFFEC: return (.command, 0x36)   // Super_R
        case 0xFE03: return (.option, 0x3D)    // ISO_Level3_Shift (AltGr) → Option, as RealVNC's "ExtendedChars"
        case 0xFF7E: return (.option, 0x3D)    // Mode_switch → Option
        case 0xFFE5: return (.capsLock, 0x39)  // Caps_Lock
        default:     return nil
        }
    }

    /// Converts a printable keysym to its Unicode scalar, or nil if it is a function/modifier key.
    static func unicodeScalar(for keysym: UInt32) -> Unicode.Scalar? {
        // Latin-1 and ASCII keysyms equal their code points.
        if (0x20...0x7E).contains(keysym) || (0xA0...0xFF).contains(keysym) {
            return Unicode.Scalar(keysym)
        }
        // Keysyms in the 0x01000000 plane are direct Unicode.
        if keysym & 0xFF000000 == 0x01000000 {
            return Unicode.Scalar(keysym & 0x00FFFFFF)
        }
        // Legacy keysyms (Latin-2…, Greek, Cyrillic, publishing marks like endash 0x0AAA, €…).
        if let u = LegacyKeysyms.unicode(for: keysym) {
            return Unicode.Scalar(u)
        }
        return nil
    }
}

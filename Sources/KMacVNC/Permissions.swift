import Foundation
import AppKit
import CoreGraphics
import ApplicationServices

/// TCC permission checks. ScreenCaptureKit needs Screen Recording; CGEvent posting needs Accessibility.
enum Permissions {
    static var hasAccessibility: Bool {
        AXIsProcessTrusted()
    }

    /// Prompts for Accessibility if not granted (shows the system dialog once).
    @discardableResult
    static func requestAccessibility() -> Bool {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    static var hasScreenRecording: Bool {
        // CGPreflightScreenCaptureAccess is available on macOS 10.15+.
        if #available(macOS 10.15, *) { return CGPreflightScreenCaptureAccess() }
        return true
    }

    @discardableResult
    static func requestScreenRecording() -> Bool {
        if #available(macOS 10.15, *) { return CGRequestScreenCaptureAccess() }
        return true
    }

    static func openPrivacyPane(_ anchor: String) {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!
        NSWorkspace.shared.open(url)
    }
    static func openAccessibilitySettings() { openPrivacyPane("Privacy_Accessibility") }
    static func openScreenRecordingSettings() { openPrivacyPane("Privacy_ScreenCapture") }
}

/// Which GUI session this process lives in.
enum Session {
    /// True at the login window (no user logged in) — where the pre-login LaunchAgent runs.
    static var isLoginWindow: Bool {
        guard let d = CGSessionCopyCurrentDictionary() as? [String: Any] else { return getuid() == 0 }
        if let done = d[kCGSessionLoginDoneKey as String] as? Bool { return !done }
        return getuid() == 0
    }
}

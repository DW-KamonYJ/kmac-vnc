import Foundation
import AppKit
import RFBCore

/// Bridges the macOS pasteboard and RFB cut-text, both directions.
/// Polls the pasteboard (there is no public change notification) at a low rate.
final class ClipboardBridge {
    private let pasteboard = NSPasteboard.general
    private var lastChangeCount: Int
    private var lastSent: String = ""
    var onLocalClipboardChanged: ((String) -> Void)?
    private var timer: DispatchSourceTimer?

    init() { lastChangeCount = pasteboard.changeCount }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "com.hkai.kmacvnc.clip"))
        t.schedule(deadline: .now() + 0.5, repeating: 0.5)
        t.setEventHandler { [weak self] in self?.poll() }
        timer = t; t.resume()
    }

    func stop() { timer?.cancel(); timer = nil }

    private func poll() {
        let cc = pasteboard.changeCount
        guard cc != lastChangeCount else { return }
        lastChangeCount = cc
        if let s = pasteboard.string(forType: .string), s != lastSent {
            lastSent = s
            onLocalClipboardChanged?(s)
        }
    }

    /// Called when a client sends cut text; write it to the local pasteboard.
    func setLocalClipboard(_ text: String) {
        lastSent = text
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        lastChangeCount = pasteboard.changeCount
    }
}

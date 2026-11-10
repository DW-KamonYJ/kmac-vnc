import Foundation
import RFBCore

// A headless VNC server with a synthetic animated framebuffer. Lets RFBCore be exercised
// end-to-end on any OS (including Linux CI) with a real VNC client.
//
// Usage: vnc-testserver [--port N] [--password PW] [--width W] [--height H] [--once]
// Lines typed on stdin are sent to clients as clipboard text.

var port = 5901
var password: String? = nil
var width = 320, height = 240
var localhost = true
var argv = Array(CommandLine.arguments.dropFirst())
var i = 0
while i < argv.count {
    switch argv[i] {
    case "--port": i += 1; port = Int(argv[i]) ?? port
    case "--password": i += 1; password = argv[i]
    case "--width": i += 1; width = Int(argv[i]) ?? width
    case "--height": i += 1; height = Int(argv[i]) ?? height
    case "--all-interfaces": localhost = false
    case "--debug": RFBLog.level = .debug
    default: FileHandle.standardError.write("unknown arg \(argv[i])\n".data(using: .utf8)!)
    }
    i += 1
}

let fb = Framebuffer(width: width, height: height)
let config = RFBConfig(desktopName: "KMacVNC test", password: password)
let server = RFBServer(framebuffer: fb, config: config, port: port, localhostOnly: localhost)

final class InputLogger: RFBServerDelegate {
    func rfb(_ s: RFBSession, key keysym: UInt32, down: Bool) {
        RFBLog.info("key \(String(format: "0x%04x", keysym)) \(down ? "down" : "up")")
    }
    func rfb(_ s: RFBSession, pointerAt x: Int, y: Int, buttons: UInt8) {
        RFBLog.debug("pointer \(x),\(y) buttons=\(buttons)")
    }
    func rfb(_ s: RFBSession, clientCutText t: String) { RFBLog.info("clipboard: \(t)") }
    func rfbDidConnect(_ s: RFBSession) { s.markDirtyAll() }
}
let logger = InputLogger()
server.delegate = logger

// Paint a frame: moving colour bars + a bouncing box, so every encoder path gets exercised.
func paint(_ t: Int) {
    fb.withMutablePixels { px, w, h in
        for y in 0..<h {
            for x in 0..<w {
                let r = UInt32((x + t) % 256)
                let g = UInt32((y + t) % 256)
                let b = UInt32((x ^ y) % 256)
                px[y * w + x] = (r << 16) | (g << 8) | b
            }
        }
        // Solid moving square (good for RLE / solid-tile paths).
        let bx = (t * 3) % max(1, w - 40), by = (t * 2) % max(1, h - 40)
        for y in by..<min(h, by + 40) {
            for x in bx..<min(w, bx + 40) { px[y * w + x] = 0x00ff_ffff }
        }
    }
}

do { try server.start() } catch { FileHandle.standardError.write("failed: \(error)\n".data(using: .utf8)!); exit(1) }

// Each stdin line is pushed to clients as clipboard text ("\\n" becomes a newline), to test cut-text sync.
Thread.detachNewThread {
    while let line = readLine() { server.sendServerCutText(line.replacingOccurrences(of: "\\n", with: "\n")) }
}

var frame = 0
while true {
    paint(frame)
    server.markDirtyAll()
    frame += 1
    Thread.sleep(forTimeInterval: 0.1)
}

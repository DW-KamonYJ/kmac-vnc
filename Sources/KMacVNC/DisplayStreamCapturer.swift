import Foundation
import CoreGraphics
import CoreVideo
import IOSurface
import RFBCore

/// Common surface of the two capture back-ends so the controller can swap them.
protocol FrameSource: AnyObject {
    var onFrame: (([RFBRect]) -> Void)? { get set }
    var onResize: (() -> Void)? { get set }
    func start(fps: Int, completion: @escaping (Error?) -> Void)
    func stop()
    /// Paint the pointer into captured frames? Off when every viewer draws it from RichCursor.
    func setShowsCursor(_ on: Bool)
}

/// CGDisplayStream capture — what RealVNC's vncagent uses. Deprecated in favour of ScreenCaptureKit,
/// but it still works in places SCK does not, notably the LoginWindow session (no user logged in),
/// where the pre-login LaunchAgent runs. Output is at the display's point size, matching the
/// coordinate space InputInjector expects.
final class DisplayStreamCapturer: FrameSource {
    let framebuffer: Framebuffer
    var onFrame: (([RFBRect]) -> Void)?
    var onResize: (() -> Void)?

    private let displayID: CGDirectDisplayID
    private var stream: CGDisplayStream?
    private let queue = DispatchQueue(label: "com.hkai.kmacvnc.displaystream")
    private var frameCount = 0
    private var fps = 30
    /// Capture size if it must differ from the display's point size (CGDisplayStream scales).
    var outputSize: (width: Int, height: Int)?
    private(set) var showsCursor = true

    init(displayID: CGDirectDisplayID, framebuffer: Framebuffer) {
        self.displayID = displayID
        self.framebuffer = framebuffer
    }

    func start(fps: Int, completion: @escaping (Error?) -> Void) {
        self.fps = fps
        let bounds = CGDisplayBounds(displayID)
        let nativeW = Int(bounds.width), nativeH = Int(bounds.height)
        let outW = outputSize?.width ?? nativeW, outH = outputSize?.height ?? nativeH
        if framebuffer.width != outW || framebuffer.height != outH {
            framebuffer.resize(width: outW, height: outH)
            onResize?()
        }

        let props: [CFString: Any] = [
            CGDisplayStream.showCursor: showsCursor,
            CGDisplayStream.minimumFrameTime: 1.0 / Double(max(fps, 1)),
            CGDisplayStream.queueDepth: 4,
        ]
        let s = CGDisplayStream(dispatchQueueDisplay: displayID, outputWidth: outW, outputHeight: outH,
                                pixelFormat: Int32(kCVPixelFormatType_32BGRA),
                                properties: props as CFDictionary, queue: queue) { [weak self] status, _, surface, update in
            guard let self = self else { return }
            switch status {
            case .frameComplete:
                guard let surface = surface else { return }
                // A display mode change (e.g. login window 1280x800 → user session 1440x900) leaves
                // the stream at the old size; rebuild it at the new one.
                let now = CGDisplayBounds(self.displayID)
                if Int(now.width) != nativeW || Int(now.height) != nativeH { self.restart(); return }
                self.handle(surface: surface, update: update, outW: outW, outH: outH)
            case .stopped:
                // Stopped by the system (display reconfigured/slept), not by us → restart.
                if self.stream != nil { self.restart() }
            default:
                break
            }
        }
        guard let stream = s else {
            completion(SocketError(plain: "CGDisplayStream unavailable (no Screen Recording access in this session?)"))
            return
        }
        let err = stream.start()
        guard err == .success else {
            completion(SocketError(plain: "CGDisplayStream start failed (\(err.rawValue))")); return
        }
        self.stream = stream
        frameCount = 0
        RFBLog.info("capture started (CGDisplayStream) \(outW)x\(outH) @ \(fps)fps")
        completion(nil)
    }

    func stop() {
        let s = stream
        stream = nil
        s?.stop()
    }

    func setShowsCursor(_ on: Bool) {
        guard on != showsCursor else { return }
        showsCursor = on
        RFBLog.info("cursor in captured frames: \(on ? "on" : "off (viewers draw it)")")
        if stream != nil { restart() }   // CGDisplayStream properties are fixed at creation
    }

    private func restart() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.stream != nil else { return }
            RFBLog.info("display changed — restarting CGDisplayStream")
            self.stop()
            self.start(fps: self.fps) { err in
                if let err = err { RFBLog.error("CGDisplayStream restart failed: \(err)") }
            }
        }
    }

    private func handle(surface: IOSurfaceRef, update: CGDisplayStreamUpdate?, outW: Int, outH: Int) {
        IOSurfaceLock(surface, .readOnly, nil)
        defer { IOSurfaceUnlock(surface, .readOnly, nil) }
        let base = IOSurfaceGetBaseAddress(surface)
        let bpr = IOSurfaceGetBytesPerRow(surface)
        let w = IOSurfaceGetWidth(surface), h = IOSurfaceGetHeight(surface)

        frameCount += 1
        if frameCount == 1 {
            // Logged once: at the login window nobody is watching, so this line is the health check.
            var peak: UInt8 = 0
            for (sx, sy) in [(w/2, h/2), (w/4, h/4), (3*w/4, 3*h/4), (10, 10)] where sx < w && sy < h {
                let px = base.advanced(by: sy * bpr + sx * 4).assumingMemoryBound(to: UInt8.self)
                for k in 0..<3 { peak = max(peak, px[k]) }
            }
            if peak == 0 { RFBLog.warn("first CGDisplayStream frame \(w)x\(h) is ALL BLACK — no Screen Recording access in this session?") }
            else { RFBLog.info("first CGDisplayStream frame \(w)x\(h) OK (peak=\(peak))") }
        }
        let full = RFBRect(x: 0, y: 0, width: w, height: h)
        var rects: [RFBRect] = [full]
        if frameCount > 1, let update = update {
            var count = 0
            if let p = update.getRects(.dirtyRects, rectCount: &count), count > 0 {
                // Dirty rects are in the stream's *output* coordinates (measured: maxX ≤ output width on
                // a 2x Retina display), so they map 1:1 onto the framebuffer — no backing-scale factor.
                rects = (0..<count).map { i in
                    let r = p[i]
                    let x0 = Int(r.minX.rounded(.down)), y0 = Int(r.minY.rounded(.down))
                    let x1 = Int(r.maxX.rounded(.up)), y1 = Int(r.maxY.rounded(.up))
                    return RFBRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0).intersection(full)
                }.filter { !$0.isEmpty }
            }
        }
        if w != framebuffer.width || h != framebuffer.height {
            framebuffer.resize(width: w, height: h)
            onResize?()
            rects = [full]
        }
        framebuffer.copyBGRA(from: base, bytesPerRow: bpr, srcWidth: w, srcHeight: h, rects: rects)
        onFrame?(rects)
    }
}

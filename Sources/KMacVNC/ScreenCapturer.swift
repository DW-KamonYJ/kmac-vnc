import Foundation
import ScreenCaptureKit
import CoreMedia
import CoreVideo
import RFBCore

/// Captures a display with ScreenCaptureKit and pushes changed regions into a Framebuffer.
/// Requires the Screen Recording permission (TCC).
@available(macOS 13.0, *)
final class ScreenCapturer: NSObject, SCStreamOutput, SCStreamDelegate, FrameSource {
    let framebuffer: Framebuffer
    /// Called with the list of dirty rects (in framebuffer pixels) after each frame.
    var onFrame: (([RFBRect]) -> Void)?
    /// Called when the capture size changes (framebuffer already resized).
    var onResize: (() -> Void)?

    private var display: SCDisplay
    private var fps = 30
    private var stopped = false
    private static var simulatedStop = false
    /// Next frame goes out whole (after a restart, the viewer's picture may be stale anywhere).
    private var needFullFrame = true
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "com.hkai.kmacvnc.capture")
    private(set) var pixelWidth: Int
    private(set) var pixelHeight: Int
    private var frameCount = 0
    /// Capture size if it must differ from the display's point size (daemon keeping a fixed size
    /// for viewers without DesktopSize). Dirty-rect metadata is then ignored: whole frames are sent.
    var outputSize: (width: Int, height: Int)?
    private(set) var showsCursor = true
    private var streamConfig: SCStreamConfiguration?
    private var scaled: Bool { outputSize.map { $0.width != display.width || $0.height != display.height } ?? false }
    private var diagDone = false

    init(display: SCDisplay, framebuffer: Framebuffer) {
        self.display = display
        self.framebuffer = framebuffer
        self.pixelWidth = framebuffer.width
        self.pixelHeight = framebuffer.height
        super.init()
    }

    /// Enumerate shareable displays and build a capturer for the main one (or `displayID`).
    static func make(framebuffer: Framebuffer, preferredDisplayID: CGDirectDisplayID?,
                     completion: @escaping (Result<ScreenCapturer, Error>) -> Void) {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { content, error in
            if let error = error { completion(.failure(error)); return }
            guard let content = content else {
                completion(.failure(SocketError(plain: "no shareable content"))); return
            }
            let display: SCDisplay?
            if let id = preferredDisplayID {
                display = content.displays.first { $0.displayID == id } ?? content.displays.first
            } else {
                display = content.displays.first
            }
            guard let d = display else { completion(.failure(SocketError(plain: "no display"))); return }
            completion(.success(ScreenCapturer(display: d, framebuffer: framebuffer)))
        }
    }

    /// Starts the stream. Asynchronous on purpose: `start` is typically called from a
    /// ScreenCaptureKit callback, and blocking that thread waiting for `startCapture`'s
    /// completion deadlocks (the completion is delivered on the same machinery).
    func start(fps: Int = 30, completion: @escaping (Error?) -> Void) {
        self.fps = fps
        stopped = false
        needFullFrame = true
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        // Capture at the display's backing-pixel resolution.
        config.width = outputSize?.width ?? display.width
        config.height = outputSize?.height ?? display.height
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.queueDepth = 5
        config.showsCursor = showsCursor
        if #available(macOS 14.0, *) { config.capturesAudio = false }

        pixelWidth = config.width
        pixelHeight = config.height
        if framebuffer.width != pixelWidth || framebuffer.height != pixelHeight {
            framebuffer.resize(width: pixelWidth, height: pixelHeight)
        }

        streamConfig = config
        let s = SCStream(filter: filter, configuration: config, delegate: self)
        do {
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        } catch {
            completion(error); return
        }
        stream = s
        s.startCapture { [weak self] err in
            guard let self = self else { return }
            if let err = err { completion(err); return }
            RFBLog.info("capture started \(self.pixelWidth)x\(self.pixelHeight) @ \(fps)fps")
            // Test hook: simulate the system ending the stream once (see test-capture-restart.sh).
            if ProcessInfo.processInfo.environment["KMACVNC_TEST_SYSTEM_STOP"] != nil, !Self.simulatedStop {
                Self.simulatedStop = true
                self.queue.asyncAfter(deadline: .now() + 3) {
                    s.stopCapture { _ in }
                    self.stream(s, didStopWithError: SocketError(plain: "simulated system stop"))
                }
            }
            self.armWatchdog()
            completion(nil)
        }
    }

    private func armWatchdog() {
        // Watchdog: if no frames arrive shortly after start, Screen Recording permission is
        // almost certainly not effective for this binary (ScreenCaptureKit delivers nothing or
        // all-black frames). Surface a clear hint in the log.
        queue.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self = self else { return }
            if self.frameCount == 0 {
                RFBLog.warn("No frames 2.5s after capture start — Screen Recording permission is likely NOT effective for this build. Re-grant it in System Settings › Privacy & Security › Screen Recording, then fully quit and relaunch KMacVNC.")
            }
        }
    }

    func setShowsCursor(_ on: Bool) {
        guard on != showsCursor else { return }
        showsCursor = on
        RFBLog.info("cursor in captured frames: \(on ? "on" : "off (viewers draw it)")")
        guard let s = stream, let cfg = streamConfig else { return }
        cfg.showsCursor = on
        s.updateConfiguration(cfg) { err in
            if let err = err { RFBLog.warn("could not update cursor visibility: \(err)") }
        }
    }

    func stop() {
        stopped = true
        stream?.stopCapture { _ in }
        stream = nil
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        // Metadata: frame status + dirty rects.
        let dirtyRects = Self.dirtyRects(from: sampleBuffer)

        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return }
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)

        frameCount += 1
        if !diagDone && frameCount <= 3 {
            // Sample a handful of pixels to tell "no real pixels (black)" from "capturing fine".
            var maxByte: UInt8 = 0
            let samples = [(w/2, h/2), (w/4, h/4), (3*w/4, 3*h/4), (10, 10)]
            for (sx, sy) in samples where sx < w && sy < h {
                let px = base.advanced(by: sy * bpr + sx * 4).assumingMemoryBound(to: UInt8.self)
                for k in 0..<3 { maxByte = max(maxByte, px[k]) }
            }
            if maxByte == 0 {
                RFBLog.warn("frame \(frameCount) \(w)x\(h) is ALL BLACK — Screen Recording permission not effective for this build (re-grant + relaunch).")
            } else {
                RFBLog.info("frame \(frameCount) \(w)x\(h) OK (non-black, peak=\(maxByte)) — capture working.")
                diagDone = true
            }
        }

        if w != framebuffer.width || h != framebuffer.height {
            framebuffer.resize(width: w, height: h)
            pixelWidth = w; pixelHeight = h
            onResize?()
        }

        let rects: [RFBRect]
        if let d = dirtyRects, d.isEmpty {
            return   // idle / non-complete frame: nothing changed
        } else if needFullFrame {
            needFullFrame = false
            rects = [RFBRect(x: 0, y: 0, width: w, height: h)]
        } else if let d = dirtyRects, !scaled {
            rects = d.map { RFBRect(x: Int($0.origin.x), y: Int($0.origin.y),
                                    width: Int($0.width), height: Int($0.height)) }
        } else {
            rects = [RFBRect(x: 0, y: 0, width: w, height: h)]
        }
        framebuffer.copyBGRA(from: base, bytesPerRow: bpr, srcWidth: w, srcHeight: h, rects: rects)
        onFrame?(rects)
    }

    /// The system can end our stream from outside — e.g. when a macOS Screen Sharing session to
    /// this Mac disconnects — which would freeze viewers on the last frame. Rebuild it.
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        RFBLog.error("capture stopped by the system: \(error) — restarting")
        queue.async {
            guard self.stream === stream, !self.stopped else { return }
            self.stream = nil
            self.restart(attempt: 1)
        }
    }

    private func restart(attempt: Int) {
        queue.asyncAfter(deadline: .now() + .seconds(min(attempt, 10))) { [weak self] in
            guard let self = self, !self.stopped else { return }
            let id = self.display.displayID
            SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { content, _ in
                self.queue.async {
                    guard !self.stopped else { return }
                    if let d = content?.displays.first(where: { $0.displayID == id }) ?? content?.displays.first {
                        self.display = d
                    }
                    self.start(fps: self.fps) { err in
                        if let err = err {
                            RFBLog.warn("capture restart attempt \(attempt) failed: \(err)")
                            self.restart(attempt: attempt + 1)
                        } else {
                            RFBLog.info("capture restarted after system stop")
                        }
                    }
                }
            }
        }
    }

    /// Pulls the changed-rect list out of the sample buffer attachments (status + SCStreamFrameInfo).
    private static func dirtyRects(from sb: CMSampleBuffer) -> [CGRect]? {
        guard let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = arr.first else { return nil }
        if let statusRaw = info[.status] as? Int, let status = SCFrameStatus(rawValue: statusRaw) {
            // Only "complete" frames carry new pixels; idle/blank frames can be skipped.
            if status != .complete { return [] }
        }
        guard let dirty = info[.dirtyRects] as? [[String: Any]] else { return nil }
        return dirty.compactMap { dict in
            guard let x = dict["X"] as? CGFloat, let y = dict["Y"] as? CGFloat,
                  let w = dict["Width"] as? CGFloat, let h = dict["Height"] as? CGFloat else {
                // Some OS versions hand back CGRect dictionaries directly.
                return CGRect(dictionaryRepresentation: dict as CFDictionary)
            }
            return CGRect(x: x, y: y, width: w, height: h)
        }
    }
}

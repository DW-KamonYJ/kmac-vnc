import Foundation
import AppKit
import RFBCore

/// Snapshots the current system cursor into an RFBCursor (native xRGB + alpha mask), sent to
/// viewers as the RichCursor pseudo-encoding so they draw the real pointer shape locally.
enum CursorCapture {
    static func current() -> RFBCursor? {
        // currentSystem = the cursor the user actually sees (arrow, I-beam, hand…), whichever app
        // set it; NSCursor.current would only be this process's own cursor.
        let cursor = NSCursor.currentSystem ?? NSCursor.arrow
        return render(cursor)
    }

    /// Draws the cursor at its point size — the framebuffer is in points too — into a known
    /// RGBA8 bitmap. Reading the image's own representations is unreliable: macOS cursor images
    /// carry up to 10x reps (e.g. 280x400 for a 28x40 cursor) in arbitrary formats.
    static func render(_ cursor: NSCursor) -> RFBCursor? {
        let image = cursor.image
        let w = Int(image.size.width.rounded(.up)), h = Int(image.size.height.rounded(.up))
        guard w > 0, h > 0, w <= 128, h <= 128 else { return nil }

        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let ok = rgba.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            image.draw(in: NSRect(x: 0, y: 0, width: w, height: h))
            NSGraphicsContext.restoreGraphicsState()
            return true
        }
        guard ok else { return nil }

        // CGContext rows run top-down in memory, matching RFB's top-left origin.
        var pixels = [UInt32](repeating: 0, count: w * h)
        var mask = [UInt8](repeating: 0, count: w * h)
        var visible = 0
        for i in 0..<(w * h) {
            let a = UInt32(rgba[i * 4 + 3])
            guard a >= 128 else { continue }   // RichCursor has a 1-bit mask
            // Un-premultiply.
            let r = min(255, UInt32(rgba[i * 4]) * 255 / a)
            let g = min(255, UInt32(rgba[i * 4 + 1]) * 255 / a)
            let b = min(255, UInt32(rgba[i * 4 + 2]) * 255 / a)
            pixels[i] = (r << 16) | (g << 8) | b
            mask[i] = 1
            visible += 1
        }
        guard visible > 0 else { return nil }

        // hotSpot is in image points with a top-left origin.
        let hx = max(0, min(w - 1, Int(cursor.hotSpot.x)))
        let hy = max(0, min(h - 1, Int(cursor.hotSpot.y)))
        return RFBCursor(width: w, height: h, hotX: hx, hotY: hy, pixels: pixels, mask: mask)
    }
}

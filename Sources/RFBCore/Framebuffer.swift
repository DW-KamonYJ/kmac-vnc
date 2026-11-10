import Foundation

/// Thread-safe server framebuffer in native xRGB format (one UInt32 per pixel, 0x??RRGGBB).
///
/// The capture backend writes into it (`withMutablePixels` / `copyBGRA`), the encoders read
/// rectangles out of it (`snapshot`). Reads copy the data under the lock so encoding never
/// blocks capture for long.
public final class Framebuffer {
    public private(set) var width: Int
    public private(set) var height: Int
    private var pixels: [UInt32]
    private let lock = NSLock()

    public init(width: Int, height: Int, fill: UInt32 = 0) {
        self.width = width; self.height = height
        pixels = [UInt32](repeating: fill, count: max(0, width * height))
    }

    public var bounds: RFBRect { RFBRect(x: 0, y: 0, width: width, height: height) }

    /// Changes the size; contents are reset to black.
    public func resize(width: Int, height: Int) {
        lock.lock(); defer { lock.unlock() }
        self.width = width; self.height = height
        pixels = [UInt32](repeating: 0, count: width * height)
    }

    /// Direct mutable access (row stride == width).
    public func withMutablePixels<T>(_ body: (UnsafeMutableBufferPointer<UInt32>, Int, Int) throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try pixels.withUnsafeMutableBufferPointer { try body($0, width, height) }
    }

    /// Writes a tightly packed native-pixel rectangle (the inverse of `snapshot`). Clipped to bounds.
    public func write(_ r: RFBRect, pixels src: UnsafeBufferPointer<UInt32>) {
        lock.lock(); defer { lock.unlock() }
        let c = r.intersection(bounds)
        guard !c.isEmpty, src.count >= r.width * r.height else { return }
        let w = width
        pixels.withUnsafeMutableBufferPointer { dst in
            for row in c.y..<c.maxY {
                let s = src.baseAddress! + (row - r.y) * r.width + (c.x - r.x)
                (dst.baseAddress! + row * w + c.x).update(from: s, count: c.width)
            }
        }
    }

    /// Copies rectangles out of a 32-bit BGRA buffer (e.g. a locked CVPixelBuffer).
    /// `rects` are in buffer pixel coordinates; nil means "the whole frame".
    public func copyBGRA(from base: UnsafeRawPointer, bytesPerRow: Int, srcWidth: Int, srcHeight: Int,
                         rects: [RFBRect]?) {
        lock.lock(); defer { lock.unlock() }
        let clip = RFBRect(x: 0, y: 0, width: min(width, srcWidth), height: min(height, srcHeight))
        let list = (rects ?? [clip]).map { $0.intersection(clip) }.filter { !$0.isEmpty }
        let w = width
        pixels.withUnsafeMutableBufferPointer { dst in
            for r in list {
                for row in r.y..<r.maxY {
                    let src = base.advanced(by: row * bytesPerRow + r.x * 4)
                    let d = UnsafeMutableRawPointer(dst.baseAddress! + row * w + r.x)
                    d.copyMemory(from: src, byteCount: r.width * 4)
                }
            }
        }
    }

    /// Copies a rectangle out as a tightly packed native pixel array.
    public func snapshot(_ r: RFBRect) -> [UInt32] {
        lock.lock(); defer { lock.unlock() }
        let c = r.intersection(bounds)
        guard !c.isEmpty else { return [] }
        var out = [UInt32](repeating: 0, count: c.width * c.height)
        pixels.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                for row in 0..<c.height {
                    let s = src.baseAddress! + (c.y + row) * width + c.x
                    (dst.baseAddress! + row * c.width).update(from: s, count: c.width)
                }
            }
        }
        return out
    }
}

/// Cursor image for the RichCursor pseudo-encoding.
public struct RFBCursor: Equatable {
    public var width: Int
    public var height: Int
    public var hotX: Int
    public var hotY: Int
    /// Native xRGB pixels, row-major.
    public var pixels: [UInt32]
    /// One byte per pixel; non-zero = opaque.
    public var mask: [UInt8]

    public init(width: Int, height: Int, hotX: Int, hotY: Int, pixels: [UInt32], mask: [UInt8]) {
        self.width = width; self.height = height; self.hotX = hotX; self.hotY = hotY
        self.pixels = pixels; self.mask = mask
    }
}

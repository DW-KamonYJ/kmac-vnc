import Foundation
import CZlib

/// RFB encoding numbers (RFC 6143 §7.7/7.8 + common pseudo-encodings).
public enum RFBEncoding {
    public static let raw: Int32 = 0
    public static let copyRect: Int32 = 1
    public static let rre: Int32 = 2
    public static let hextile: Int32 = 5
    public static let tight: Int32 = 7
    public static let zrle: Int32 = 16
    public static let cursor: Int32 = -239          // RichCursor pseudo-encoding
    public static let desktopSize: Int32 = -223     // DesktopSize pseudo-encoding
    public static let lastRect: Int32 = -224
    public static let extendedClipboard = Int32(bitPattern: 0xC0A1E5CE)
    public static let continuousUpdates: Int32 = -313
}

/// Encodes one rectangle of native pixels (`px`, row-major, `r.width * r.height`) to the wire.
protocol RectEncoder: AnyObject {
    var encoding: Int32 { get }
    func encode(_ r: RFBRect, _ px: [UInt32], _ tr: PixelTranslator, into out: inout [UInt8]) throws
}

// MARK: - Raw

final class RawEncoder: RectEncoder {
    let encoding = RFBEncoding.raw
    func encode(_ r: RFBRect, _ px: [UInt32], _ tr: PixelTranslator, into out: inout [UInt8]) {
        px.withUnsafeBufferPointer { tr.translate($0, to: &out) }
    }
}

// MARK: - Hextile (RFC 6143 §7.7.4)

final class HextileEncoder: RectEncoder {
    let encoding = RFBEncoding.hextile
    private static let rawFlag: UInt8 = 1, bgSpecified: UInt8 = 2, fgSpecified: UInt8 = 4
    private static let anySubrects: UInt8 = 8, subrectsColoured: UInt8 = 16

    func encode(_ r: RFBRect, _ px: [UInt32], _ tr: PixelTranslator, into out: inout [UInt8]) {
        var lastBG: UInt32? = nil   // background persists between tiles of the same rectangle
        var ty = 0
        while ty < r.height {
            let th = min(16, r.height - ty)
            var tx = 0
            while tx < r.width {
                let tw = min(16, r.width - tx)
                var tile = [UInt32](); tile.reserveCapacity(tw * th)
                for y in 0..<th { let base = (ty + y) * r.width + tx; tile.append(contentsOf: px[base..<(base + tw)]) }
                encodeTile(tile, tw, th, tr, &lastBG, &out)
                tx += 16
            }
            ty += 16
        }
    }

    private func encodeTile(_ t: [UInt32], _ w: Int, _ h: Int, _ tr: PixelTranslator, _ lastBG: inout UInt32?, _ out: inout [UInt8]) {
        // Count colours (stop at 3 — we only special-case 1 and 2).
        let c0 = t[0] & 0xffffff
        var c1: UInt32? = nil
        var many = false
        for p in t {
            let v = p & 0xffffff
            if v == c0 { continue }
            if c1 == nil { c1 = v } else if v != c1! { many = true; break }
        }
        if c1 == nil {                               // solid tile
            if lastBG == c0 { out.append(0) } else { out.append(HextileEncoder.bgSpecified); tr.write(c0, to: &out); lastBG = c0 }
            return
        }
        if !many {                                    // two colours: bg + mono subrects (row runs)
            var n0 = 0; for p in t where p & 0xffffff == c0 { n0 += 1 }
            let bg = n0 >= t.count - n0 ? c0 : c1!, fg = bg == c0 ? c1! : c0
            var subs: [(UInt8, UInt8)] = []
            for y in 0..<h {
                var x = 0
                while x < w {
                    if t[y * w + x] & 0xffffff == fg {
                        let sx = x
                        while x < w && t[y * w + x] & 0xffffff == fg { x += 1 }
                        subs.append((UInt8(sx << 4 | y), UInt8((x - sx - 1) << 4)))
                    } else { x += 1 }
                }
            }
            let bpp = tr.format.bytesPerPixel
            if subs.count <= 255 && 2 * bpp + 1 + subs.count * 2 < w * h * bpp {
                var flags = HextileEncoder.anySubrects | HextileEncoder.fgSpecified
                if lastBG != bg { flags |= HextileEncoder.bgSpecified }
                out.append(flags)
                if lastBG != bg { tr.write(bg, to: &out); lastBG = bg }
                tr.write(fg, to: &out)
                out.append(UInt8(subs.count))
                for s in subs { out.append(s.0); out.append(s.1) }
                return
            }
        }
        out.append(HextileEncoder.rawFlag)
        t.withUnsafeBufferPointer { tr.translate($0, to: &out) }
        lastBG = nil   // raw tile invalidates the remembered background
    }
}

// MARK: - ZRLE (RFC 6143 §7.7.6)

final class ZRLEEncoder: RectEncoder {
    let encoding = RFBEncoding.zrle
    private var stream = z_stream()
    private var ready = false

    init() {
        // One zlib stream for the lifetime of the connection, as the protocol requires.
        let rc = deflateInit_(&stream, 6, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        ready = (rc == Z_OK)
    }
    deinit { if ready { deflateEnd(&stream) } }

    func encode(_ r: RFBRect, _ px: [UInt32], _ tr: PixelTranslator, into out: inout [UInt8]) throws {
        var raw = [UInt8](); raw.reserveCapacity(r.width * r.height * 3 / 2 + 64)
        var ty = 0
        while ty < r.height {
            let th = min(64, r.height - ty)
            var tx = 0
            while tx < r.width {
                let tw = min(64, r.width - tx)
                var tile = [UInt32](); tile.reserveCapacity(tw * th)
                for y in 0..<th { let b = (ty + y) * r.width + tx; for i in b..<(b + tw) { tile.append(px[i] & 0xffffff) } }
                encodeTile(tile, tw, th, tr, &raw)
                tx += 64
            }
            ty += 64
        }
        let z = try deflate(raw)
        var w = ByteWriter(); w.u32(UInt32(z.count))
        out.append(contentsOf: w.bytes)
        out.append(contentsOf: z)
    }

    private func deflate(_ input: [UInt8]) throws -> [UInt8] {
        guard ready else { throw SocketError(plain: "zlib init failed") }
        var output = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: max(1024, input.count / 2 + 1024))
        var mutableInput = input
        try mutableInput.withUnsafeMutableBufferPointer { inBuf in
            stream.next_in = inBuf.baseAddress
            stream.avail_in = uInt(inBuf.count)
            repeat {
                let produced: Int = try chunk.withUnsafeMutableBufferPointer { cBuf in
                    stream.next_out = cBuf.baseAddress
                    stream.avail_out = uInt(cBuf.count)
                    let rc = CZlib.deflate(&stream, Z_SYNC_FLUSH)
                    if rc != Z_OK && rc != Z_BUF_ERROR { throw SocketError(plain: "deflate error \(rc)") }
                    return cBuf.count - Int(stream.avail_out)
                }
                output.append(contentsOf: chunk[0..<produced])
            } while stream.avail_out == 0
            stream.next_in = nil
        }
        return output
    }

    private func encodeTile(_ t: [UInt32], _ w: Int, _ h: Int, _ tr: PixelTranslator, _ out: inout [UInt8]) {
        let cpx = tr.cpixel.size
        // Palette (insertion-ordered) up to 127 colours, and number of runs.
        var palette: [UInt32] = [], index: [UInt32: UInt8] = [:]
        var runs = 0, prev: UInt32? = nil
        for p in t {
            if p != prev { runs += 1; prev = p }
            if index[p] == nil {
                if palette.count < 128 { index[p] = UInt8(palette.count) }
                palette.append(p)
                if palette.count > 127 { break }
            }
        }
        if palette.count == 1 { out.append(1); tr.writeCPixel(t[0], to: &out); return }

        // Estimate sizes of each candidate sub-encoding and pick the smallest.
        let n = w * h
        let rawSize = n * cpx
        var best = (kind: 0, size: rawSize)
        // Plain RLE: each run = cpixel + run-length bytes (≈1 for short runs).
        let plainRLE = runs * (cpx + 1)
        if plainRLE < best.size { best = (128, plainRLE) }
        if palette.count <= 127 {
            let palRLE = palette.count * cpx + runs * 2
            if palRLE < best.size { best = (130, palRLE) }
            if palette.count <= 16 {
                let bits = palette.count <= 2 ? 1 : (palette.count <= 4 ? 2 : 4)
                let packed = palette.count * cpx + ((w * bits + 7) / 8) * h
                if packed < best.size { best = (2, packed) }
            }
        }

        switch best.kind {
        case 2:   // packed palette
            out.append(UInt8(palette.count))
            for c in palette { tr.writeCPixel(c, to: &out) }
            let bits = palette.count <= 2 ? 1 : (palette.count <= 4 ? 2 : 4)
            for y in 0..<h {
                var byte: UInt8 = 0, nbits = 0
                for x in 0..<w {
                    byte = (byte << UInt8(bits)) | index[t[y * w + x]]!
                    nbits += bits
                    if nbits == 8 { out.append(byte); byte = 0; nbits = 0 }
                }
                if nbits > 0 { out.append(byte << UInt8(8 - nbits)) }
            }
        case 128: // plain RLE
            out.append(128)
            forEachRun(t) { c, len in tr.writeCPixel(c, to: &out); ZRLEEncoder.writeRunLength(len, &out) }
        case 130: // palette RLE
            out.append(UInt8(128 + palette.count))
            for c in palette { tr.writeCPixel(c, to: &out) }
            forEachRun(t) { c, len in
                let i = index[c]!
                if len == 1 { out.append(i) } else { out.append(i | 128); ZRLEEncoder.writeRunLength(len, &out) }
            }
        default:  // raw
            out.append(0)
            for p in t { tr.writeCPixel(p, to: &out) }
        }
    }

    private func forEachRun(_ t: [UInt32], _ body: (UInt32, Int) -> Void) {
        var i = 0
        while i < t.count {
            let c = t[i]; var j = i + 1
            while j < t.count && t[j] == c { j += 1 }
            body(c, j - i); i = j
        }
    }

    static func writeRunLength(_ len: Int, _ out: inout [UInt8]) {
        var v = len - 1
        while v >= 255 { out.append(255); v -= 255 }
        out.append(UInt8(v))
    }
}

import Foundation

/// RFB PIXEL_FORMAT (RFC 6143 §7.4).
public struct PixelFormat: Equatable, CustomStringConvertible {
    public var bitsPerPixel: UInt8
    public var depth: UInt8
    public var bigEndian: Bool
    public var trueColour: Bool
    public var redMax: UInt16, greenMax: UInt16, blueMax: UInt16
    public var redShift: UInt8, greenShift: UInt8, blueShift: UInt8

    /// The server's native format: 32bpp little-endian xRGB — exactly the memory layout of
    /// a `kCVPixelFormatType_32BGRA` buffer, so captured frames need no conversion.
    public static let native = PixelFormat(bitsPerPixel: 32, depth: 24, bigEndian: false, trueColour: true,
                                           redMax: 255, greenMax: 255, blueMax: 255,
                                           redShift: 16, greenShift: 8, blueShift: 0)

    /// Fallback used when a client asks for a colour-mapped format: BGR233 + a fixed colour map.
    static let bgr233 = PixelFormat(bitsPerPixel: 8, depth: 8, bigEndian: false, trueColour: true,
                                    redMax: 7, greenMax: 7, blueMax: 3,
                                    redShift: 0, greenShift: 3, blueShift: 6)

    public var bytesPerPixel: Int { Int(bitsPerPixel) / 8 }

    public var description: String {
        "\(bitsPerPixel)bpp depth \(depth) \(bigEndian ? "BE" : "LE") \(trueColour ? "true" : "map")" +
        " max(\(redMax),\(greenMax),\(blueMax)) shift(\(redShift),\(greenShift),\(blueShift))"
    }

    public func encode(into w: inout ByteWriter) {
        w.u8(bitsPerPixel); w.u8(depth); w.u8(bigEndian ? 1 : 0); w.u8(trueColour ? 1 : 0)
        w.u16(redMax); w.u16(greenMax); w.u16(blueMax)
        w.u8(redShift); w.u8(greenShift); w.u8(blueShift)
        w.pad(3)
    }

    static func decode(_ r: inout ByteReader) -> PixelFormat {
        let bpp = r.u8(), depth = r.u8(), be = r.u8() != 0, tc = r.u8() != 0
        let rm = r.u16(), gm = r.u16(), bm = r.u16()
        let rs = r.u8(), gs = r.u8(), bs = r.u8()
        r.skip(3)
        return PixelFormat(bitsPerPixel: bpp, depth: depth, bigEndian: be, trueColour: tc,
                           redMax: rm, greenMax: gm, blueMax: bm, redShift: rs, greenShift: gs, blueShift: bs)
    }

    var isValid: Bool {
        [8, 16, 32].contains(bitsPerPixel) && (!trueColour || (redMax > 0 && greenMax > 0 && blueMax > 0))
    }
}

/// Converts native xRGB pixels (UInt32 0x00RRGGBB) into a client pixel format.
public final class PixelTranslator {
    public let format: PixelFormat
    public let isIdentity: Bool
    private var rTab = [UInt32](repeating: 0, count: 256)
    private var gTab = [UInt32](repeating: 0, count: 256)
    private var bTab = [UInt32](repeating: 0, count: 256)

    public init(format: PixelFormat) {
        self.format = format
        isIdentity = (format == .native)
        for i in 0..<256 {
            rTab[i] = UInt32((i * Int(format.redMax) + 127) / 255) << UInt32(format.redShift)
            gTab[i] = UInt32((i * Int(format.greenMax) + 127) / 255) << UInt32(format.greenShift)
            bTab[i] = UInt32((i * Int(format.blueMax) + 127) / 255) << UInt32(format.blueShift)
        }
    }

    @inline(__always) public func pixelValue(_ p: UInt32) -> UInt32 {
        rTab[Int((p >> 16) & 0xff)] | gTab[Int((p >> 8) & 0xff)] | bTab[Int(p & 0xff)]
    }

    /// Appends one pixel in the client's wire format.
    @inline(__always) public func write(_ p: UInt32, to out: inout [UInt8]) {
        let v = isIdentity ? (p & 0x00ff_ffff) : pixelValue(p)
        switch format.bitsPerPixel {
        case 8: out.append(UInt8(truncatingIfNeeded: v))
        case 16:
            if format.bigEndian { out.append(UInt8(truncatingIfNeeded: v >> 8)); out.append(UInt8(truncatingIfNeeded: v)) }
            else { out.append(UInt8(truncatingIfNeeded: v)); out.append(UInt8(truncatingIfNeeded: v >> 8)) }
        default:
            if format.bigEndian {
                out.append(UInt8(truncatingIfNeeded: v >> 24)); out.append(UInt8(truncatingIfNeeded: v >> 16))
                out.append(UInt8(truncatingIfNeeded: v >> 8)); out.append(UInt8(truncatingIfNeeded: v))
            } else {
                out.append(UInt8(truncatingIfNeeded: v)); out.append(UInt8(truncatingIfNeeded: v >> 8))
                out.append(UInt8(truncatingIfNeeded: v >> 16)); out.append(UInt8(truncatingIfNeeded: v >> 24))
            }
        }
    }

    /// Translates a whole rectangle of native pixels (row-major, tightly packed).
    public func translate(_ px: UnsafeBufferPointer<UInt32>, to out: inout [UInt8]) {
        out.reserveCapacity(out.count + px.count * format.bytesPerPixel)
        if isIdentity {
            // Native == client: little-endian UInt32 memory is already the wire layout.
            for p in px {
                out.append(UInt8(truncatingIfNeeded: p)); out.append(UInt8(truncatingIfNeeded: p >> 8))
                out.append(UInt8(truncatingIfNeeded: p >> 16)); out.append(0)
            }
            return
        }
        for p in px { write(p, to: &out) }
    }

    // MARK: ZRLE compressed pixel (CPIXEL, RFC 6143 §7.7.6)

    /// Number of bytes per CPIXEL and which bytes of the full pixel to keep.
    public lazy var cpixel: (size: Int, offset: Int) = {
        let f = format
        guard f.trueColour, f.bitsPerPixel == 32, f.depth <= 24 else { return (f.bytesPerPixel, 0) }
        let maxBit = [(f.redMax, f.redShift), (f.greenMax, f.greenShift), (f.blueMax, f.blueShift)]
            .map { Int($0.1) + bitLength(Int($0.0)) }.max() ?? 32
        let minShift = Int(min(f.redShift, f.greenShift, f.blueShift))
        if maxBit <= 24 { return (3, f.bigEndian ? 1 : 0) }   // colour lives in the low 3 bytes
        if minShift >= 8 { return (3, f.bigEndian ? 0 : 1) }  // colour lives in the high 3 bytes
        return (4, 0)
    }()

    @inline(__always) public func writeCPixel(_ p: UInt32, to out: inout [UInt8]) {
        let c = cpixel
        if c.size == format.bytesPerPixel { write(p, to: &out); return }
        var tmp: [UInt8] = []
        tmp.reserveCapacity(4)
        write(p, to: &tmp)
        out.append(contentsOf: tmp[c.offset..<(c.offset + c.size)])
    }
}

@inline(__always) func bitLength(_ v: Int) -> Int { v == 0 ? 0 : (Int.bitWidth - v.leadingZeroBitCount) }

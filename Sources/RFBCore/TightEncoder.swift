import Foundation
#if canImport(ImageIO)
import CoreGraphics
import ImageIO
#endif

/// Tight encoding, only the two sub-encodings lossy streaming needs: a solid rectangle is sent as
/// one fill colour, anything else as a JPEG. Used when the client asks for a JPEG quality level
/// (pseudo-encodings -32 … -23); lower levels trade sharpness for far fewer bytes on slow links.
final class TightJPEGEncoder {
    #if canImport(ImageIO)
    static let available = true
    #else
    static let available = false
    #endif

    /// TigerVNC's quality-level → JPEG quality table, so levels mean the same as with its viewers.
    private static let jpegQuality: [Double] = [15, 29, 41, 42, 62, 77, 79, 86, 92, 100]

    /// JPEG needs 8 bits per channel; a client that asked for fewer colours keeps ZRLE.
    static func supports(_ f: PixelFormat) -> Bool {
        available && f.trueColour && f.bitsPerPixel == 32 && f.depth == 24
            && f.redMax == 255 && f.greenMax == 255 && f.blueMax == 255
    }

    func encode(_ r: RFBRect, _ px: [UInt32], level: Int, into out: inout [UInt8]) throws {
        if let first = px.first, px.allSatisfy({ $0 == first }) {
            out.append(0x80) // fill; TPIXEL is R, G, B
            out.append(UInt8((first >> 16) & 0xFF)); out.append(UInt8((first >> 8) & 0xFF)); out.append(UInt8(first & 0xFF))
            return
        }
        let jpeg = try Self.jpeg(px, width: r.width, height: r.height,
                                 quality: Self.jpegQuality[max(0, min(9, level))] / 100)
        out.append(0x90)
        Self.writeCompactLength(jpeg.count, &out)
        out.append(contentsOf: jpeg)
    }

    /// Tight's 1–3 byte length: 7 bits per byte, high bit = more follows.
    static func writeCompactLength(_ n: Int, _ out: inout [UInt8]) {
        if n < 0x80 { out.append(UInt8(n)); return }
        out.append(UInt8(n & 0x7F) | 0x80)
        if n < 0x4000 { out.append(UInt8(n >> 7)); return }
        out.append(UInt8((n >> 7) & 0x7F) | 0x80)
        out.append(UInt8(n >> 14))
    }

    private static func jpeg(_ px: [UInt32], width: Int, height: Int, quality: Double) throws -> [UInt8] {
        #if canImport(ImageIO)
        // Native pixels are little-endian xRGB, i.e. BGRA bytes in memory.
        let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
        guard let provider = CGDataProvider(data: px.withUnsafeBytes { Data($0) } as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info,
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw SocketError(plain: "jpeg: cannot wrap pixels") }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, "public.jpeg" as CFString, 1, nil)
        else { throw SocketError(plain: "jpeg: no encoder") }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw SocketError(plain: "jpeg: encode failed") }
        return [UInt8](data as Data)
        #else
        throw SocketError(plain: "jpeg unavailable")
        #endif
    }
}

import Foundation
import CZlib

/// Extended Clipboard pseudo-encoding (0xC0A1E5CE, as in RealVNC / TigerVNC): UTF-8 clipboard text
/// instead of the Latin-1-only plain cut-text messages. Messages are ServerCutText / ClientCutText
/// with a negative length whose payload starts with a flags word.
enum ExtendedClipboard {
    static let text: UInt32 = 1
    static let caps: UInt32 = 1 << 24, request: UInt32 = 1 << 25, peek: UInt32 = 1 << 26
    static let notify: UInt32 = 1 << 27, provide: UInt32 = 1 << 28
    static let maxText = 1 << 20

    /// Plain cut text for viewers without Extended Clipboard. The spec says Latin-1, which can't
    /// carry CJK at all, so text outside Latin-1 goes as UTF-8 — what most modern viewers (RealVNC
    /// included) decode — instead of every such character turning into "?".
    static func plainBytes(_ s: String) -> [UInt8] {
        s.unicodeScalars.allSatisfy({ $0.value < 256 })
            ? s.unicodeScalars.map { UInt8($0.value) }
            : Array(s.utf8)
    }

    /// Inverse of `plainBytes`: valid UTF-8 containing multi-byte sequences is UTF-8; anything
    /// else is Latin-1 as the spec says (Latin-1 text with accents is almost never valid UTF-8).
    static func plainText(_ b: [UInt8]) -> String {
        if b.contains(where: { $0 >= 0x80 }), let u = String(bytes: b, encoding: .utf8) { return u }
        return String(bytes: b, encoding: .isoLatin1) ?? ""
    }

    /// We understand text only, and all actions except peek.
    static func capsPayload() -> [UInt8] {
        var w = ByteWriter()
        w.u32(caps | request | notify | provide | text)
        w.u32(UInt32(maxText))
        return w.bytes
    }

    static func requestPayload() -> [UInt8] { var w = ByteWriter(); w.u32(request | text); return w.bytes }

    /// Provide: flags, then one zlib stream holding (u32 size, NUL-terminated CRLF UTF-8 text).
    static func providePayload(_ s: String) throws -> [UInt8] {
        let body = Array(s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n").utf8) + [0]
        var inner = ByteWriter(); inner.u32(UInt32(body.count)); inner.append(body)
        var w = ByteWriter(); w.u32(provide | text); w.append(try zlibCompress(inner.bytes))
        return w.bytes
    }

    /// Text from a provide payload (flags word included), or nil when it carries no text.
    static func text(fromProvide payload: [UInt8]) throws -> String? {
        guard payload.count >= 4, payload.withBE32 & text != 0 else { return nil }
        let data = try zlibInflate(Array(payload[4...]), limit: maxText + 4)
        guard data.count >= 4 else { return nil }
        let size = Int(data.withBE32)
        guard size <= data.count - 4 else { throw SocketError(plain: "clipboard text truncated") }
        var bytes = Array(data[4..<(4 + size)])
        while bytes.last == 0 { bytes.removeLast() }
        return String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
    }

    /// The text-format size limit from a caps payload, if it lists text.
    static func textLimit(fromCaps payload: [UInt8]) -> Int? {
        guard payload.count >= 8, payload.withBE32 & text != 0 else { return nil }
        return Int(payload.withBE32At(4)) // text is bit 0, so its size comes first
    }

    static func zlibCompress(_ input: [UInt8]) throws -> [UInt8] {
        var len = compressBound(uLong(input.count))
        var out = [UInt8](repeating: 0, count: Int(len))
        let rc = compress2(&out, &len, input, uLong(input.count), 6)
        guard rc == Z_OK else { throw SocketError(plain: "compress error \(rc)") }
        return Array(out[0..<Int(len)])
    }

    static func zlibInflate(_ input: [UInt8], limit: Int) throws -> [UInt8] {
        var s = z_stream()
        guard inflateInit_(&s, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw SocketError(plain: "zlib init failed")
        }
        defer { inflateEnd(&s) }
        var output = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        var inp = input
        try inp.withUnsafeMutableBufferPointer { inBuf in
            s.next_in = inBuf.baseAddress
            s.avail_in = uInt(inBuf.count)
            while true {
                var rc: Int32 = 0
                let produced = chunk.withUnsafeMutableBufferPointer { c -> Int in
                    s.next_out = c.baseAddress; s.avail_out = uInt(c.count)
                    rc = inflate(&s, Z_NO_FLUSH)
                    return c.count - Int(s.avail_out)
                }
                output.append(contentsOf: chunk[0..<produced])
                guard output.count <= limit else { throw SocketError(plain: "clipboard data too large") }
                if rc == Z_STREAM_END || (rc == Z_BUF_ERROR && s.avail_in == 0) { break }
                guard rc == Z_OK else { throw SocketError(plain: "inflate error \(rc)") }
            }
        }
        return output
    }
}

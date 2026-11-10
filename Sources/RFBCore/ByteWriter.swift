import Foundation

/// Growable big-endian ("network order") byte buffer used to build RFB messages.
public struct ByteWriter {
    public var bytes: [UInt8]

    public init(capacity: Int = 256) {
        bytes = []
        bytes.reserveCapacity(capacity)
    }

    public var count: Int { bytes.count }

    @inline(__always) public mutating func u8(_ v: UInt8) { bytes.append(v) }
    @inline(__always) public mutating func u16(_ v: UInt16) {
        bytes.append(UInt8(v >> 8)); bytes.append(UInt8(v & 0xff))
    }
    @inline(__always) public mutating func u32(_ v: UInt32) {
        bytes.append(UInt8(v >> 24)); bytes.append(UInt8((v >> 16) & 0xff))
        bytes.append(UInt8((v >> 8) & 0xff)); bytes.append(UInt8(v & 0xff))
    }
    @inline(__always) public mutating func s32(_ v: Int32) { u32(UInt32(bitPattern: v)) }
    public mutating func pad(_ n: Int) { bytes.append(contentsOf: repeatElement(0, count: n)) }
    public mutating func append(_ b: [UInt8]) { bytes.append(contentsOf: b) }
    public mutating func append<S: Sequence>(contentsOf s: S) where S.Element == UInt8 { bytes.append(contentsOf: s) }

    /// Rectangle header used inside FramebufferUpdate.
    public mutating func rectHeader(_ r: RFBRect, encoding: Int32) {
        u16(UInt16(clamping: r.x)); u16(UInt16(clamping: r.y))
        u16(UInt16(clamping: r.width)); u16(UInt16(clamping: r.height))
        s32(encoding)
    }
}

/// Big-endian reader over a byte array (used for parsing fixed-size client messages).
struct ByteReader {
    let bytes: [UInt8]
    var pos = 0
    init(_ b: [UInt8]) { bytes = b }
    mutating func u8() -> UInt8 { defer { pos += 1 }; return bytes[pos] }
    mutating func u16() -> UInt16 { defer { pos += 2 }; return UInt16(bytes[pos]) << 8 | UInt16(bytes[pos + 1]) }
    mutating func u32() -> UInt32 {
        defer { pos += 4 }
        return UInt32(bytes[pos]) << 24 | UInt32(bytes[pos + 1]) << 16 | UInt32(bytes[pos + 2]) << 8 | UInt32(bytes[pos + 3])
    }
    mutating func s32() -> Int32 { Int32(bitPattern: u32()) }
    mutating func skip(_ n: Int) { pos += n }
}

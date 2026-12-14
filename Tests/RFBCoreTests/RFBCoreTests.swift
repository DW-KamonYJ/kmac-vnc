import XCTest
@testable import RFBCore

final class DESTests: XCTestCase {
    // FIPS 46-3 / Known-answer: key=0x0123456789ABCDEF, plain=0x4E6F772069732074 → cipher=0x3FA40E8A984D4815
    func testDESKnownAnswer() {
        let des = DES(key: [0x01,0x23,0x45,0x67,0x89,0xAB,0xCD,0xEF])
        let out = des.encryptBlock([0x4E,0x6F,0x77,0x20,0x69,0x73,0x20,0x74])
        XCTAssertEqual(out, [0x3F,0xA4,0x0E,0x8A,0x98,0x4D,0x48,0x15])
    }

    // VNC auth uses bit-reversed key bytes. Verify against a well-known vectored result:
    // password "password", challenge all-zero → deterministic response.
    func testVNCAuthDeterministic() {
        let challenge = [UInt8](repeating: 0, count: 16)
        let r1 = VNCAuth.response(challenge: challenge, password: "password")
        let r2 = VNCAuth.response(challenge: challenge, password: "password")
        XCTAssertEqual(r1, r2)
        XCTAssertEqual(r1.count, 16)
        // Different password → different response.
        XCTAssertNotEqual(r1, VNCAuth.response(challenge: challenge, password: "different"))
    }

    func testVNCAuthKeyBitReversal() {
        // 'a' = 0x61 = 0b01100001 → reversed 0b10000110 = 0x86
        let k = VNCAuth.key(for: "a")
        XCTAssertEqual(k[0], 0x86)
        XCTAssertEqual(k[1], 0x00)
    }
}

final class GeometryTests: XCTestCase {
    func testSubtract() {
        let a = RFBRect(x: 0, y: 0, width: 100, height: 100)
        let b = RFBRect(x: 20, y: 20, width: 30, height: 30)
        let parts = a.subtracting(b)
        // Parts must cover exactly a minus b and not overlap.
        let coveredArea = parts.reduce(0) { $0 + $1.area }
        XCTAssertEqual(coveredArea, a.area - b.area)
        for p in parts { XCTAssertFalse(p.intersects(b)) }
    }

    func testRegionDisjoint() {
        var reg = RFBRegion()
        reg.add(RFBRect(x: 0, y: 0, width: 50, height: 50))
        reg.add(RFBRect(x: 25, y: 25, width: 50, height: 50))
        // Overlap must not be double counted.
        XCTAssertEqual(reg.area, 50*50 + 50*50 - 25*25)
    }

    func testIntersection() {
        let a = RFBRect(x: 0, y: 0, width: 10, height: 10)
        XCTAssertEqual(a.intersection(RFBRect(x: 5, y: 5, width: 10, height: 10)),
                       RFBRect(x: 5, y: 5, width: 5, height: 5))
        XCTAssertTrue(a.intersection(RFBRect(x: 20, y: 20, width: 5, height: 5)).isEmpty)
    }
}

final class PixelTests: XCTestCase {
    func testIdentityTranslate() {
        let tr = PixelTranslator(format: .native)
        XCTAssertTrue(tr.isIdentity)
        var out: [UInt8] = []
        [UInt32(0x00_11_22_33)].withUnsafeBufferPointer { tr.translate($0, to: &out) }
        // little-endian: 33 22 11 00
        XCTAssertEqual(out, [0x33, 0x22, 0x11, 0x00])
    }

    func test16bppTranslate() {
        // RGB565
        let f = PixelFormat(bitsPerPixel: 16, depth: 16, bigEndian: false, trueColour: true,
                            redMax: 31, greenMax: 63, blueMax: 31, redShift: 11, greenShift: 5, blueShift: 0)
        let tr = PixelTranslator(format: f)
        var out: [UInt8] = []
        tr.write(0x00_ff_ff_ff, to: &out)   // white → 0xFFFF
        XCTAssertEqual(out, [0xff, 0xff])
        out.removeAll()
        tr.write(0x00_ff_00_00, to: &out)   // pure red → 0xF800
        XCTAssertEqual(out, [0x00, 0xf8])
    }

    func testBitLength() {
        XCTAssertEqual(bitLength(255), 8)
        XCTAssertEqual(bitLength(7), 3)
        XCTAssertEqual(bitLength(0), 0)
    }
}

final class EncoderRoundTripTests: XCTestCase {
    // Decode helpers verify that what encoders produce can be read back to the original pixels.

    func makePattern(_ w: Int, _ h: Int) -> [UInt32] {
        (0..<(w*h)).map { i in
            let x = i % w, y = i / w
            if (x/8 + y/8) % 3 == 0 { return 0x00_ff_00_00 }        // solid-ish regions
            return UInt32((x * 7 + y * 13) & 0xff) | (UInt32((y) & 0xff) << 8)
        }
    }

    func testHextileRoundTrip() {
        let w = 40, h = 33
        let src = makePattern(w, h)
        let tr = PixelTranslator(format: .native)
        var out: [UInt8] = []
        HextileEncoder().encode(RFBRect(x:0,y:0,width:w,height:h), src, tr, into: &out)
        let dec = HextileDecoder.decode(out, w, h)
        XCTAssertEqual(dec, src.map { $0 & 0xffffff })
    }

    func testHextileSolid() {
        let w = 32, h = 32
        let src = [UInt32](repeating: 0x00_12_34_56, count: w*h)
        var out: [UInt8] = []
        HextileEncoder().encode(RFBRect(x:0,y:0,width:w,height:h), src, PixelTranslator(format: .native), into: &out)
        let dec = HextileDecoder.decode(out, w, h)
        XCTAssertEqual(dec, src.map { $0 & 0xffffff })
    }
}

final class PortProbeTests: XCTestCase {
    func testFreePortIsAvailable() {
        // Pick a high port unlikely to be used; probe should say available.
        let p = 5950
        XCTAssertEqual(probePort(p, localhostOnly: true), .available)
    }

    func testInUsePortDetected() throws {
        // Start a real server, then probe its port → must report .inUse.
        let fb = Framebuffer(width: 16, height: 16)
        let srv = RFBServer(framebuffer: fb, config: RFBConfig(), port: 5951, localhostOnly: true)
        try srv.start()
        defer { srv.stop() }
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(probePort(5951, localhostOnly: true), .inUse)
    }

    func testInvalidPort() {
        XCTAssertEqual(probePort(0, localhostOnly: true), .invalid)
        XCTAssertEqual(probePort(70000, localhostOnly: true), .invalid)
    }

    func testFirstAvailableSkipsBusy() throws {
        let fb = Framebuffer(width: 16, height: 16)
        let srv = RFBServer(framebuffer: fb, config: RFBConfig(), port: 5960, localhostOnly: true)
        try srv.start()
        defer { srv.stop() }
        Thread.sleep(forTimeInterval: 0.2)
        let found = firstAvailablePort(from: 5960, localhostOnly: true)
        XCTAssertNotNil(found)
        XCTAssertNotEqual(found, 5960)   // must skip the busy one
    }
}

final class ExtendedClipboardTests: XCTestCase {
    func testProvideRoundTripKeepsChineseAndNewlines() throws {
        let text = "你好, VNC\nline 2"
        let payload = try ExtendedClipboard.providePayload(text)
        XCTAssertEqual(payload.withBE32, ExtendedClipboard.provide | ExtendedClipboard.text)
        XCTAssertEqual(try ExtendedClipboard.text(fromProvide: payload), text)
    }

    func testCapsListsTextLimit() {
        XCTAssertEqual(ExtendedClipboard.textLimit(fromCaps: ExtendedClipboard.capsPayload()), ExtendedClipboard.maxText)
    }
}

#if canImport(ImageIO)
import ImageIO

final class TightJPEGTests: XCTestCase {
    func testCompactLength() {
        for (n, bytes) in [(5, [5]), (0x80, [0x80, 0x01]), (0x4000, [0x80, 0x80, 0x01]), (300000, [0xE0, 0xA7, 0x12])] as [(Int, [UInt8])] {
            var out = [UInt8](); TightJPEGEncoder.writeCompactLength(n, &out)
            XCTAssertEqual(out, bytes, "\(n)")
        }
    }

    func testSolidRectIsFill() throws {
        var out = [UInt8]()
        try TightJPEGEncoder().encode(RFBRect(x: 0, y: 0, width: 4, height: 2), [UInt32](repeating: 0x112233, count: 8), level: 5, into: &out)
        XCTAssertEqual(out, [0x80, 0x11, 0x22, 0x33])
    }

    func testJPEGDecodesToSameColours() throws {
        let w = 32, h = 16
        let px = (0..<(w * h)).map { $0 % w < w / 2 ? UInt32(0xFF0000) : 0x0000FF } // red | blue
        var out = [UInt8]()
        try TightJPEGEncoder().encode(RFBRect(x: 0, y: 0, width: w, height: h), px, level: 9, into: &out)
        XCTAssertEqual(out[0], 0x90)
        let len = Int(out[1] & 0x7F) | (out[1] & 0x80 != 0 ? Int(out[2] & 0x7F) << 7 : 0)
        let start = out[1] & 0x80 != 0 ? (out[2] & 0x80 != 0 ? 4 : 3) : 2
        XCTAssertEqual(out.count - start, len)
        let src = try XCTUnwrap(CGImageSourceCreateWithData(Data(out[start...]) as CFData, nil))
        let img = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
        XCTAssertEqual(img.width, w); XCTAssertEqual(img.height, h)
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = try XCTUnwrap(CGContext(data: &rgba, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        let left = Array(rgba[(8 * w + 4) * 4..<(8 * w + 4) * 4 + 3]), right = Array(rgba[(8 * w + 28) * 4..<(8 * w + 28) * 4 + 3])
        XCTAssertGreaterThan(left[0], 200); XCTAssertLessThan(left[2], 60)
        XCTAssertGreaterThan(right[2], 200); XCTAssertLessThan(right[0], 60)
    }
}
#endif

final class PlainCutTextTests: XCTestCase {
    func testLatin1StaysLatin1() {
        XCTAssertEqual(ExtendedClipboard.plainBytes("café"), [0x63, 0x61, 0x66, 0xE9])
        XCTAssertEqual(ExtendedClipboard.plainText([0x63, 0x61, 0x66, 0xE9]), "café")
    }
    func testChineseRoundTripsAsUTF8() {
        let s = "中文复制 test"
        XCTAssertEqual(ExtendedClipboard.plainBytes(s), Array(s.utf8))
        XCTAssertEqual(ExtendedClipboard.plainText(Array(s.utf8)), s)
        XCTAssertFalse(ExtendedClipboard.plainText(Array(s.utf8)).contains("?"))
    }
}

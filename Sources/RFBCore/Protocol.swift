import Foundation

/// RFB message type numbers.
enum ClientMsg {
    static let setPixelFormat: UInt8 = 0
    static let setEncodings: UInt8 = 2
    static let framebufferUpdateRequest: UInt8 = 3
    static let keyEvent: UInt8 = 4
    static let pointerEvent: UInt8 = 5
    static let clientCutText: UInt8 = 6
    static let enableContinuousUpdates: UInt8 = 150
}

enum ServerMsg {
    static let framebufferUpdate: UInt8 = 0
    static let setColourMapEntries: UInt8 = 1
    static let bell: UInt8 = 2
    static let serverCutText: UInt8 = 3
    static let endOfContinuousUpdates: UInt8 = 150
}

enum SecurityType {
    static let invalid: UInt8 = 0
    static let none: UInt8 = 1
    static let vncAuth: UInt8 = 2
}

/// Events the session delivers to the host (capture/input backend). All called on the client's
/// own read thread; implementations should be quick and thread-safe.
public protocol RFBServerDelegate: AnyObject {
    /// A key was pressed (`down`) or released. `keysym` is an X11 keysym (RFC 6143 §7.5.4).
    func rfb(_ session: RFBSession, key keysym: UInt32, down: Bool)
    /// Pointer moved / button mask changed. `buttons` bit0=left, bit1=middle, bit2=right, bit3/4=wheel.
    func rfb(_ session: RFBSession, pointerAt x: Int, y: Int, buttons: UInt8)
    /// The client sent clipboard text (latin-1).
    func rfb(_ session: RFBSession, clientCutText text: String)
    /// The client authenticated and is ready; the host may start sending updates.
    func rfbDidConnect(_ session: RFBSession)
    func rfbDidDisconnect(_ session: RFBSession)
    /// The client (re)sent SetEncodings — capabilities such as cursor shapes may have changed.
    func rfbDidChangeEncodings(_ session: RFBSession)
}

public extension RFBServerDelegate {
    func rfb(_ s: RFBSession, clientCutText t: String) {}
    func rfbDidConnect(_ s: RFBSession) {}
    func rfbDidDisconnect(_ s: RFBSession) {}
    func rfbDidChangeEncodings(_ s: RFBSession) {}
}

public struct RFBConfig {
    public var desktopName: String
    /// nil → no authentication (localhost/testing only). Otherwise VNC DES auth.
    public var password: String?
    public var viewOnly: Bool

    public init(desktopName: String = "KMacVNC", password: String? = nil, viewOnly: Bool = false) {
        self.desktopName = desktopName; self.password = password; self.viewOnly = viewOnly
    }
}

/// One connected client. Owns the handshake, the per-client encoder state, and the update loop.
public final class RFBSession {
    private let conn: TCPConnection
    private let fb: Framebuffer
    private let config: RFBConfig
    public weak var delegate: RFBServerDelegate?
    public var peer: String { conn.peer }

    // Negotiated state
    private var translator = PixelTranslator(format: .native)
    private var clientEncodings: [Int32] = []
    private var supportsCopyRect = false
    private var supportsZRLE = false, supportsHextile = false
    private var supportsCursor = false, supportsDesktopSize = false
    private var supportsExtClipboard = false
    private var clientClipTextLimit = ExtendedClipboard.maxText
    private var supportsContinuous = false
    private var jpegLevel: Int?        // Tight + a quality pseudo-encoding (-32 … -23): stream as JPEG

    // Encoders (per-connection because ZRLE keeps a zlib stream)
    private let raw = RawEncoder()
    private let hextile = HextileEncoder()
    private lazy var zrle = ZRLEEncoder()
    private let tight = TightJPEGEncoder()

    // Update bookkeeping
    private let stateLock = NSLock()
    private var dirty = RFBRegion()
    private var incremental = false
    private var pendingRequest = false
    private var continuous = false      // ContinuousUpdates on: every change is pushed without a request
    private var pendingEndContinuous = false
    private var requestedArea = RFBRect(x: 0, y: 0, width: 0, height: 0)
    private var running = true
    private var lastFBSize: (Int, Int)
    private var pendingResize = false
    private var pendingCursor: RFBCursor?
    private var latestCursor: RFBCursor?
    private var pendingBell = false
    private var pendingServerCut: String?
    private var lastServerCut: String? // re-sent when an Extended Clipboard client asks for it
    private var pendingClipCaps = false
    private var pendingClipRequest = false
    private let wake = DispatchSemaphore(value: 0)

    init(connection: TCPConnection, framebuffer: Framebuffer, config: RFBConfig) {
        self.conn = connection; self.fb = framebuffer; self.config = config
        self.lastFBSize = (framebuffer.width, framebuffer.height)
    }

    // MARK: Public API used by the host

    /// Marks a framebuffer region as changed; the update loop will send it.
    public func markDirty(_ rect: RFBRect) {
        stateLock.lock(); dirty.add(rect); stateLock.unlock(); wake.signal()
    }
    public func markDirtyAll() { markDirty(fb.bounds) }

    /// Whether this client draws the pointer itself from RichCursor shapes (so the server
    /// shouldn't also paint it into the framebuffer).
    public var supportsCursorShape: Bool { stateLock.lock(); defer { stateLock.unlock() }; return supportsCursor }

    /// Whether this client accepted the DesktopSize pseudo-encoding (can follow a framebuffer resize).
    public var supportsResize: Bool { stateLock.lock(); defer { stateLock.unlock() }; return supportsDesktopSize }

    public func notifyResized() { stateLock.lock(); pendingResize = true; stateLock.unlock(); wake.signal() }
    /// Remembers the shape even before the client has announced RichCursor support, so it can be
    /// sent as soon as SetEncodings arrives (otherwise a shape set at connect time is lost).
    public func setCursor(_ c: RFBCursor) {
        stateLock.lock(); pendingCursor = c; latestCursor = c; stateLock.unlock(); wake.signal()
    }
    public func sendBell() { stateLock.lock(); pendingBell = true; stateLock.unlock(); wake.signal() }
    public func sendServerCutText(_ t: String) { stateLock.lock(); pendingServerCut = t; stateLock.unlock(); wake.signal() }

    public func close() {
        stateLock.lock(); running = false; stateLock.unlock()
        wake.signal(); conn.close()
    }

    // MARK: Lifecycle

    /// Runs the whole session (handshake + reader loop) synchronously. Spawns one writer thread.
    public func run() {
        do {
            try handshake()
        } catch {
            RFBLog.info("[\(peer)] handshake failed: \(error)")
            conn.close(); return
        }
        delegate?.rfbDidConnect(self)
        RFBLog.info("[\(peer)] connected (\(translator.format.bitsPerPixel)bpp)")

        let writer = Thread { [weak self] in self?.writeLoop() }
        writer.stackSize = 4 << 20
        writer.start()

        readLoop()

        stateLock.lock(); running = false; stateLock.unlock()
        wake.signal()
        conn.close()
        delegate?.rfbDidDisconnect(self)
        RFBLog.info("[\(peer)] disconnected")
    }

    // MARK: Handshake (RFC 6143 §7.1)

    private func handshake() throws {
        try conn.write(Array("RFB 003.008\n".utf8))
        let clientVer = try conn.readExact(12)
        let verStr = String(bytes: clientVer, encoding: .ascii) ?? ""
        guard verStr.hasPrefix("RFB 003.") else { throw SocketError(plain: "bad version '\(verStr)'") }
        let minor = Int(verStr.dropFirst(8).prefix(3)) ?? 8

        let useAuth = config.password != nil
        if minor >= 7 {
            // Server lists security types; client picks one.
            let types: [UInt8] = useAuth ? [SecurityType.vncAuth] : [SecurityType.none]
            try conn.write([UInt8(types.count)] + types)
            let chosen = try conn.readU8()
            guard types.contains(chosen) else { try failSecurity("no acceptable security type"); return }
            if chosen == SecurityType.vncAuth { try doVNCAuth() }
        } else {
            // 3.3: server dictates the single security type as a u32.
            var w = ByteWriter(); w.u32(UInt32(useAuth ? SecurityType.vncAuth : SecurityType.none))
            try conn.write(w.bytes)
            if useAuth { try doVNCAuth(sendResult: true) }
        }
        if minor >= 7 && !useAuth {
            // SecurityResult still required for "None" in 3.8.
            if minor >= 8 { try conn.write([0, 0, 0, 0]) }
        } else if minor >= 7 && useAuth {
            // result already sent by doVNCAuth
        }

        // ClientInit → ServerInit
        _ = try conn.readU8()   // shared-flag (ignored; we always allow sharing)
        try sendServerInit()
    }

    private func failSecurity(_ reason: String) throws -> Never {
        var w = ByteWriter(); w.u32(1); w.u32(UInt32(reason.utf8.count)); w.append(Array(reason.utf8))
        try? conn.write(w.bytes)
        throw SocketError(plain: reason)
    }

    private func doVNCAuth(sendResult: Bool = true) throws {
        let challenge = VNCAuth.makeChallenge()
        try conn.write(challenge)
        let resp = try conn.readExact(16)
        let expected = VNCAuth.response(challenge: challenge, password: config.password ?? "")
        let ok = constantTimeEqual(resp, expected)
        // SecurityResult
        var w = ByteWriter(); w.u32(ok ? 0 : 1)
        if !ok {
            let msg = "Authentication failed"
            w.u32(UInt32(msg.utf8.count)); w.append(Array(msg.utf8))
        }
        try conn.write(w.bytes)
        if !ok { throw SocketError(plain: "auth failed from \(peer)") }
    }

    private func sendServerInit() throws {
        var w = ByteWriter()
        w.u16(UInt16(fb.width)); w.u16(UInt16(fb.height))
        PixelFormat.native.encode(into: &w)
        let name = Array(config.desktopName.utf8)
        w.u32(UInt32(name.count)); w.append(name)
        try conn.write(w.bytes)
    }

    // MARK: Reader loop — parse client → server messages

    private func readLoop() {
        do {
            while isRunning() {
                let type = try conn.readU8()
                switch type {
                case ClientMsg.setPixelFormat:  try handleSetPixelFormat()
                case ClientMsg.setEncodings:    try handleSetEncodings()
                case ClientMsg.framebufferUpdateRequest: try handleUpdateRequest()
                case ClientMsg.keyEvent:        try handleKeyEvent()
                case ClientMsg.pointerEvent:    try handlePointerEvent()
                case ClientMsg.clientCutText:   try handleClientCutText()
                case ClientMsg.enableContinuousUpdates: try handleEnableContinuous()
                default:
                    RFBLog.warn("[\(peer)] unknown client message \(type)")
                    throw SocketError(plain: "unknown message \(type)")
                }
            }
        } catch {
            if isRunning() { RFBLog.debug("[\(peer)] read loop ended: \(error)") }
        }
    }

    private func handleSetPixelFormat() throws {
        _ = try conn.readExact(3)
        var r = ByteReader(try conn.readExact(16))
        let f = PixelFormat.decode(&r)
        guard f.isValid else { throw SocketError(plain: "invalid pixel format") }
        stateLock.lock()
        translator = PixelTranslator(format: f)
        dirty.add(fb.bounds)   // force a full repaint in the new format
        stateLock.unlock()
        RFBLog.debug("[\(peer)] SetPixelFormat → \(f)")
    }

    private func handleSetEncodings() throws {
        _ = try conn.readU8()
        let count = Int(try conn.readExact(2).withBE16)
        var encs: [Int32] = []
        for _ in 0..<count { encs.append(Int32(bitPattern: try conn.readExact(4).withBE32)) }
        stateLock.lock()
        clientEncodings = encs
        supportsCopyRect = encs.contains(RFBEncoding.copyRect)
        supportsZRLE = encs.contains(RFBEncoding.zrle)
        supportsHextile = encs.contains(RFBEncoding.hextile)
        supportsCursor = encs.contains(RFBEncoding.cursor)
        supportsDesktopSize = encs.contains(RFBEncoding.desktopSize)
        let extClip = encs.contains(RFBEncoding.extendedClipboard)
        if extClip && !supportsExtClipboard { pendingClipCaps = true } // announce our caps once
        supportsExtClipboard = extClip
        let cu = encs.contains(RFBEncoding.continuousUpdates)
        if cu && !supportsContinuous { pendingEndContinuous = true } // EndOfContinuousUpdates announces support
        supportsContinuous = cu
        let level = encs.first { (-32 ... -23).contains($0) }.map { Int($0 + 32) }
        jpegLevel = encs.contains(RFBEncoding.tight) ? level : nil
        stateLock.unlock()
        if extClip || cu { wake.signal() }
        RFBLog.info("[\(peer)] encodings: zrle=\(supportsZRLE) hextile=\(supportsHextile) copyrect=\(supportsCopyRect) cursor=\(supportsCursor) desktopSize=\(supportsDesktopSize) jpeg=\(jpegLevel.map(String.init) ?? "off")")
        stateLock.lock(); let latest = latestCursor; stateLock.unlock()
        if supportsCursor, let c = latest { setCursor(c) }
        delegate?.rfbDidChangeEncodings(self)
    }

    private func handleUpdateRequest() throws {
        let inc = try conn.readU8() != 0
        let b = try conn.readExact(8)
        let rect = RFBRect(x: Int(b.withBE16At(0)), y: Int(b.withBE16At(2)),
                           width: Int(b.withBE16At(4)), height: Int(b.withBE16At(6)))
        stateLock.lock()
        incremental = inc
        requestedArea = rect
        pendingRequest = true
        if !inc { dirty.add(rect.intersection(fb.bounds)) }
        stateLock.unlock()
        wake.signal()
    }

    private func handleEnableContinuous() throws {
        let enable = try conn.readU8() != 0
        let b = try conn.readExact(8)
        let rect = RFBRect(x: Int(b.withBE16At(0)), y: Int(b.withBE16At(2)),
                           width: Int(b.withBE16At(4)), height: Int(b.withBE16At(6)))
        stateLock.lock()
        guard supportsContinuous else { stateLock.unlock(); throw SocketError(plain: "continuous updates not negotiated") }
        if enable {
            continuous = true; requestedArea = rect; incremental = true; pendingRequest = true
        } else if continuous {
            continuous = false; pendingEndContinuous = true // the client waits for this before requesting again
        }
        stateLock.unlock()
        wake.signal()
        RFBLog.info("[\(peer)] continuous updates \(enable ? "on" : "off")")
    }

    private func handleKeyEvent() throws {
        let b = try conn.readExact(7)
        let down = b[0] != 0
        let keysym = b.withBE32At(3)
        if !config.viewOnly { delegate?.rfb(self, key: keysym, down: down) }
    }

    private func handlePointerEvent() throws {
        let b = try conn.readExact(5)
        let buttons = b[0]
        let x = Int(b.withBE16At(1)), y = Int(b.withBE16At(3))
        if !config.viewOnly { delegate?.rfb(self, pointerAt: x, y: y, buttons: buttons) }
    }

    private func handleClientCutText() throws {
        _ = try conn.readExact(3)
        let len = Int(Int32(bitPattern: try conn.readExact(4).withBE32))
        guard len >= 0 else { return try handleExtendedClipboard(length: -len) }
        guard len <= 1 << 20 else { throw SocketError(plain: "cut text too long") }
        let data = try conn.readExact(len)
        if let s = String(bytes: data, encoding: .isoLatin1) { delegate?.rfb(self, clientCutText: s) }
    }

    private func handleExtendedClipboard(length: Int) throws {
        guard length >= 4, length <= ExtendedClipboard.maxText + 1024 else { throw SocketError(plain: "bad clipboard message") }
        let data = try conn.readExact(length)
        let flags = data.withBE32
        typealias EC = ExtendedClipboard
        if flags & EC.caps != 0 {
            let limit = EC.textLimit(fromCaps: data)
            stateLock.lock(); clientClipTextLimit = limit ?? 0; stateLock.unlock()
        } else if flags & EC.provide != 0 {
            if let s = try EC.text(fromProvide: data) { delegate?.rfb(self, clientCutText: s) }
        } else if flags & EC.notify != 0, flags & EC.text != 0 {
            stateLock.lock(); pendingClipRequest = true; stateLock.unlock(); wake.signal()
        } else if flags & EC.request != 0, flags & EC.text != 0 {
            stateLock.lock(); pendingServerCut = lastServerCut; stateLock.unlock(); wake.signal()
        }
    }

    // MARK: Writer loop — produce FramebufferUpdates

    public var currentCursor: RFBCursor?

    private func isRunning() -> Bool { stateLock.lock(); defer { stateLock.unlock() }; return running }

    private func writeLoop() {
        while isRunning() {
            wake.wait()
            guard isRunning() else { break }
            do { try drainPending() } catch {
                if isRunning() { RFBLog.debug("[\(peer)] write loop ended: \(error)") }
                close(); break
            }
        }
    }

    private func drainPending() throws {
        // Bell and cut text are standalone server messages and may be sent at any time.
        stateLock.lock()
        let bell = pendingBell; pendingBell = false
        let cut = pendingServerCut; pendingServerCut = nil
        if cut != nil { lastServerCut = cut }
        let clipCaps = pendingClipCaps, clipRequest = pendingClipRequest
        pendingClipCaps = false; pendingClipRequest = false
        let ext = supportsExtClipboard, limit = clientClipTextLimit
        let endContinuous = pendingEndContinuous; pendingEndContinuous = false
        stateLock.unlock()
        if endContinuous { try conn.write([ServerMsg.endOfContinuousUpdates]) }
        if bell { try conn.write([ServerMsg.bell]) }
        if clipCaps { try sendExtendedCut(ExtendedClipboard.capsPayload()) }
        if clipRequest { try sendExtendedCut(ExtendedClipboard.requestPayload()) }
        if let cut = cut {
            if !ext { try sendServerCut(cut) }
            else if cut.utf8.count < limit { try sendExtendedCut(try ExtendedClipboard.providePayload(cut)) }
        }

        // FramebufferUpdates — including the DesktopSize and RichCursor pseudo-rectangles — go
        // out ONLY in answer to a FramebufferUpdateRequest, all in one message. Sending them
        // unsolicited races the client's SetPixelFormat (a cursor encoded in the old format is
        // then parsed in the new one) and strict viewers such as RealVNC drop the connection.
        stateLock.lock()
        guard pendingRequest else { stateLock.unlock(); return }
        if pendingResize && !supportsDesktopSize {
            // Can't tell this client about the new size; repaint everything it can see instead.
            pendingResize = false
            dirty.add(fb.bounds)
        }
        let resize = pendingResize
        let cursor = supportsCursor ? pendingCursor : nil
        if !supportsCursor { pendingCursor = nil }   // kept in latestCursor for a later SetEncodings

        var rects: [RFBRect] = []
        if resize {
            // After DesktopSize the client re-requests the whole new framebuffer; send the
            // pixels then, so nothing here is encoded against a size it hasn't adopted yet.
            pendingResize = false
            lastFBSize = (fb.width, fb.height)
            dirty = RFBRegion(fb.bounds)
        } else {
            let region = dirty.intersection(requestedArea.intersection(fb.bounds))
            rects = region.rects
            if !rects.isEmpty {
                dirty = RFBRegion()
                for leftover in subtractRequested(requestedArea) { dirty.add(leftover) }
            }
        }
        guard resize || cursor != nil || !rects.isEmpty else { stateLock.unlock(); return }
        pendingRequest = continuous // in continuous mode the request never runs out
        if cursor != nil { pendingCursor = nil }
        let size = (fb.width, fb.height)
        let tr = translator
        let useZRLE = supportsZRLE, useHextile = supportsHextile
        let jpeg = TightJPEGEncoder.supports(tr.format) ? jpegLevel : nil
        stateLock.unlock()

        try sendUpdate(resizeTo: resize ? size : nil, cursor: cursor, rects: rects,
                       tr: tr, jpeg: jpeg, zrle: useZRLE, hextile: useHextile)
    }

    private func subtractRequested(_ clip: RFBRect) -> [RFBRect] {
        // Dirty pixels outside the requested rectangle must be kept for later requests.
        var keep = RFBRegion()
        for r in dirty.rects { keep.add(r) }
        keep.subtract(clip)
        return keep.rects
    }

    /// One FramebufferUpdate: optional DesktopSize, optional RichCursor, then pixel rectangles.
    /// The rectangle count is written last, from what was actually encoded, so a rectangle that
    /// had to be skipped (framebuffer resized mid-update) can never desynchronise the client.
    private func sendUpdate(resizeTo size: (Int, Int)?, cursor: RFBCursor?, rects: [RFBRect],
                            tr: PixelTranslator, jpeg: Int?, zrle useZRLE: Bool, hextile useHextile: Bool) throws {
        var w = ByteWriter(capacity: 64 * 1024)
        w.u8(ServerMsg.framebufferUpdate); w.pad(1); w.u16(0)   // count patched below
        var payload = w.bytes
        var count = 0
        if let (fw, fh) = size {
            var head = ByteWriter()
            head.rectHeader(RFBRect(x: 0, y: 0, width: fw, height: fh), encoding: RFBEncoding.desktopSize)
            payload.append(contentsOf: head.bytes)
            count += 1
        }
        if let c = cursor {
            appendCursor(c, tr: tr, into: &payload)
            count += 1
        }
        for r in rects {
            let px = fb.snapshot(r)
            guard px.count == r.width * r.height else { continue }
            var head = ByteWriter()
            if let level = jpeg {
                head.rectHeader(r, encoding: RFBEncoding.tight)
                payload.append(contentsOf: head.bytes)
                try tight.encode(r, px, level: level, into: &payload)
            } else if useZRLE {
                head.rectHeader(r, encoding: RFBEncoding.zrle)
                payload.append(contentsOf: head.bytes)
                try zrle.encode(r, px, tr, into: &payload)
            } else if useHextile {
                head.rectHeader(r, encoding: RFBEncoding.hextile)
                payload.append(contentsOf: head.bytes)
                hextile.encode(r, px, tr, into: &payload)
            } else {
                head.rectHeader(r, encoding: RFBEncoding.raw)
                payload.append(contentsOf: head.bytes)
                raw.encode(r, px, tr, into: &payload)
            }
            count += 1
        }
        guard count > 0 else { return }
        payload[2] = UInt8(count >> 8); payload[3] = UInt8(count & 0xFF)
        try conn.write(payload)
    }


    /// RichCursor pseudo-rectangle: pixels in the client's format, then a 1-bpp mask.
    private func appendCursor(_ c: RFBCursor, tr: PixelTranslator, into payload: inout [UInt8]) {
        currentCursor = c
        var head = ByteWriter()
        head.rectHeader(RFBRect(x: c.hotX, y: c.hotY, width: c.width, height: c.height), encoding: RFBEncoding.cursor)
        payload.append(contentsOf: head.bytes)
        c.pixels.withUnsafeBufferPointer { tr.translate($0, to: &payload) }
        // 1-bpp mask, rows padded to whole bytes, MSB first.
        let stride = (c.width + 7) / 8
        for y in 0..<c.height {
            for xb in 0..<stride {
                var byte: UInt8 = 0
                for bit in 0..<8 {
                    let x = xb * 8 + bit
                    if x < c.width, c.mask[y * c.width + x] != 0 { byte |= UInt8(0x80) >> UInt8(bit) }
                }
                payload.append(byte)
            }
        }
    }

    private func sendExtendedCut(_ payload: [UInt8]) throws {
        var w = ByteWriter()
        w.u8(ServerMsg.serverCutText); w.pad(3); w.s32(-Int32(payload.count)); w.append(payload)
        try conn.write(w.bytes)
    }

    private func sendServerCut(_ text: String) throws {
        let bytes = Array(text.unicodeScalars.map { $0.value < 256 ? UInt8($0.value) : UInt8(0x3f) })
        var w = ByteWriter()
        w.u8(ServerMsg.serverCutText); w.pad(3); w.u32(UInt32(bytes.count)); w.append(bytes)
        try conn.write(w.bytes)
    }
}

// MARK: - helpers

func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
    guard a.count == b.count else { return false }
    var diff: UInt8 = 0
    for i in 0..<a.count { diff |= a[i] ^ b[i] }
    return diff == 0
}

extension Array where Element == UInt8 {
    var withBE16: UInt16 { UInt16(self[0]) << 8 | UInt16(self[1]) }
    var withBE32: UInt32 { UInt32(self[0]) << 24 | UInt32(self[1]) << 16 | UInt32(self[2]) << 8 | UInt32(self[3]) }
    func withBE16At(_ i: Int) -> UInt16 { UInt16(self[i]) << 8 | UInt16(self[i + 1]) }
    func withBE32At(_ i: Int) -> UInt32 {
        UInt32(self[i]) << 24 | UInt32(self[i + 1]) << 16 | UInt32(self[i + 2]) << 8 | UInt32(self[i + 3])
    }
}

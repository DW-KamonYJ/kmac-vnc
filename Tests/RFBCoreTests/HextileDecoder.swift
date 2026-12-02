import Foundation
@testable import RFBCore

/// Test-only reference decoder for Hextile (native 32bpp LE). Mirrors RFC 6143 §7.7.4.
enum HextileDecoder {
    static func decode(_ data: [UInt8], _ W: Int, _ H: Int) -> [UInt32] {
        var out = [UInt32](repeating: 0, count: W * H)
        var p = 0
        func pixel() -> UInt32 {
            let v = UInt32(data[p]) | UInt32(data[p+1]) << 8 | UInt32(data[p+2]) << 16
            p += 4   // native format is 32bpp
            return v
        }
        var bg: UInt32 = 0, fg: UInt32 = 0
        var ty = 0
        while ty < H {
            let th = min(16, H - ty)
            var tx = 0
            while tx < W {
                let tw = min(16, W - tx)
                let flags = data[p]; p += 1
                if flags & 1 != 0 {   // raw
                    for y in 0..<th { for x in 0..<tw { out[(ty+y)*W + tx+x] = pixel() } }
                    tx += 16; continue
                }
                if flags & 2 != 0 { bg = pixel() }
                if flags & 4 != 0 { fg = pixel() }
                for y in 0..<th { for x in 0..<tw { out[(ty+y)*W + tx+x] = bg } }
                if flags & 8 != 0 {
                    let n = Int(data[p]); p += 1
                    let coloured = flags & 16 != 0
                    for _ in 0..<n {
                        if coloured { fg = pixel() }
                        let xy = data[p]; p += 1
                        let wh = data[p]; p += 1
                        let sx = Int(xy >> 4), sy = Int(xy & 0xf)
                        let sw = Int(wh >> 4) + 1, sh = Int(wh & 0xf) + 1
                        for yy in 0..<sh { for xx in 0..<sw { out[(ty+sy+yy)*W + tx+sx+xx] = fg } }
                    }
                }
                tx += 16
            }
            ty += 16
        }
        return out
    }
}

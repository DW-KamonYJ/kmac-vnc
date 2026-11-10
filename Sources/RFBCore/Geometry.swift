import Foundation

/// Integer rectangle in framebuffer pixel coordinates (origin top-left).
public struct RFBRect: Equatable, Hashable, CustomStringConvertible {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }

    public var isEmpty: Bool { width <= 0 || height <= 0 }
    public var maxX: Int { x + width }
    public var maxY: Int { y + height }
    public var area: Int { isEmpty ? 0 : width * height }
    public var description: String { "(\(x),\(y) \(width)x\(height))" }

    public func intersection(_ o: RFBRect) -> RFBRect {
        let nx = max(x, o.x), ny = max(y, o.y)
        let mx = min(maxX, o.maxX), my = min(maxY, o.maxY)
        if mx <= nx || my <= ny { return RFBRect(x: 0, y: 0, width: 0, height: 0) }
        return RFBRect(x: nx, y: ny, width: mx - nx, height: my - ny)
    }

    public func intersects(_ o: RFBRect) -> Bool { !intersection(o).isEmpty }

    public func union(_ o: RFBRect) -> RFBRect {
        if isEmpty { return o }
        if o.isEmpty { return self }
        let nx = min(x, o.x), ny = min(y, o.y)
        return RFBRect(x: nx, y: ny, width: max(maxX, o.maxX) - nx, height: max(maxY, o.maxY) - ny)
    }

    /// `self` minus `o`, as up to four disjoint rectangles.
    public func subtracting(_ o: RFBRect) -> [RFBRect] {
        let i = intersection(o)
        if i.isEmpty { return [self] }
        var out: [RFBRect] = []
        if i.y > y { out.append(RFBRect(x: x, y: y, width: width, height: i.y - y)) }                       // top band
        if i.maxY < maxY { out.append(RFBRect(x: x, y: i.maxY, width: width, height: maxY - i.maxY)) }      // bottom band
        if i.x > x { out.append(RFBRect(x: x, y: i.y, width: i.x - x, height: i.height)) }                 // left
        if i.maxX < maxX { out.append(RFBRect(x: i.maxX, y: i.y, width: maxX - i.maxX, height: i.height)) } // right
        return out
    }
}

/// A set of pixels represented as a list of disjoint rectangles.
/// Deliberately simple: when it fragments too much it collapses to its bounding box,
/// which is always a correct (if slightly larger) superset for "what needs repainting".
public struct RFBRegion {
    public private(set) var rects: [RFBRect] = []
    public static let maxRects = 128

    public init() {}
    public init(_ r: RFBRect) { add(r) }

    public var isEmpty: Bool { rects.isEmpty }
    public var bounds: RFBRect { rects.reduce(RFBRect(x: 0, y: 0, width: 0, height: 0)) { $0.union($1) } }

    public mutating func add(_ r: RFBRect) {
        guard !r.isEmpty else { return }
        var pieces = [r]
        for e in rects {
            pieces = pieces.flatMap { $0.subtracting(e) }
            if pieces.isEmpty { return }
        }
        rects.append(contentsOf: pieces)
        if rects.count > RFBRegion.maxRects { rects = [bounds] }
    }

    public mutating func add(_ other: RFBRegion) { for r in other.rects { add(r) } }

    public func intersection(_ clip: RFBRect) -> RFBRegion {
        var out = RFBRegion()
        out.rects = rects.map { $0.intersection(clip) }.filter { !$0.isEmpty }
        return out
    }

    public mutating func subtract(_ r: RFBRect) {
        rects = rects.flatMap { $0.subtracting(r) }
    }

    public mutating func removeAll() { rects.removeAll() }

    public var area: Int { rects.reduce(0) { $0 + $1.area } }
}

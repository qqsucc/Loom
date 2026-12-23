import Foundation

public struct Area {
    public static let nowhere = Area(left: .infinity, top: .infinity, right: -.infinity, bottom: -.infinity)

    public var left: Double, top: Double, right: Double, bottom: Double

    public init(left: Double, top: Double, right: Double, bottom: Double) {
        (self.left, self.top, self.right, self.bottom) = (left, top, right, bottom)
    }

    public init(_ r: CGRect) {
        let x = r.origin.x.native, y = r.origin.y.native, w = r.size.width.native, h = r.size.height.native
        (left, right) = w < 0 ? (x + w, x) : (x, x + w)
        (top, bottom) = h < 0 ? (y + h, y) : (y, y + h)
    }

    public var width: Double { right - left }
    public var height: Double { bottom - top }
    public var isEmpty: Bool { !(width > 0 && height > 0) }
    public var rect: CGRect { CGRect(x: left, y: top, width: width, height: height) }

    public func touches(_ o: Area, within margin: Double = 0) -> Bool {
        left - margin <= o.right && right + margin >= o.left && top - margin <= o.bottom && bottom + margin >= o.top
    }

    public func shared(_ o: Area) -> Area {
        guard touches(o) else { return .nowhere }
        return Area(left: max(left, o.left), top: max(top, o.top), right: min(right, o.right), bottom: min(bottom, o.bottom))
    }
}

public struct Affine {
    public var a = 1.0, b = 0.0, c = 0.0, d = 1.0, tx = 0.0, ty = 0.0

    public init(a: Double = 1, b: Double = 0, c: Double = 0, d: Double = 1, tx: Double = 0, ty: Double = 0) {
        (self.a, self.b, self.c, self.d, self.tx, self.ty) = (a, b, c, d, tx, ty)
    }

    public static func translation(_ x: Double, _ y: Double) -> Affine { Affine(tx: x, ty: y) }
    public static func scale(_ x: Double, _ y: Double) -> Affine { Affine(a: x, d: y) }
    public static func rotation(_ angle: Double) -> Affine { Affine(a: cos(angle), b: sin(angle), c: -sin(angle), d: cos(angle)) }

    public func then(_ t: Affine) -> Affine {
        Affine(a: a * t.a + b * t.c, b: a * t.b + b * t.d, c: c * t.a + d * t.c, d: c * t.b + d * t.d,
               tx: tx * t.a + ty * t.c + t.tx, ty: tx * t.b + ty * t.d + t.ty)
    }

    public func apply(_ x: Double, _ y: Double) -> (x: Double, y: Double) { (a * x + c * y + tx, b * x + d * y + ty) }

    public func apply(_ p: CGPoint) -> CGPoint {
        let q = apply(Double(p.x), Double(p.y))
        return CGPoint(x: q.x, y: q.y)
    }

    public var isStraight: Bool { abs(b) < 1e-9 && abs(c) < 1e-9 && a > 0 && d > 0 }
    public var isMirrored: Bool { a * d < b * c }
    public var magnitude: Double { abs(a * d - b * c).squareRoot() }

    public var inverse: Affine? {
        let k = a * d - b * c
        guard abs(k) > 1e-12 else { return nil }
        return Affine(a: d / k, b: -b / k, c: -c / k, d: a / k, tx: (c * ty - d * tx) / k, ty: (b * tx - a * ty) / k)
    }

    public func moved(_ x: Double, _ y: Double) -> Affine {
        var t = self
        (t.tx, t.ty) = (x * a + y * c + tx, x * b + y * d + ty)
        return t
    }

    public func area(_ r: CGRect) -> Area {
        let r = Area(r)
        if b == 0, c == 0, a >= 0, d >= 0 { return Area(left: a * r.left + tx, top: d * r.top + ty, right: a * r.right + tx, bottom: d * r.bottom + ty) }
        let p = apply(r.left, r.top), q = apply(r.right, r.top), u = apply(r.left, r.bottom), v = apply(r.right, r.bottom)
        return Area(left: min(p.x, q.x, u.x, v.x), top: min(p.y, q.y, u.y, v.y), right: max(p.x, q.x, u.x, v.x), bottom: max(p.y, q.y, u.y, v.y))
    }

    public func bounds(_ r: CGRect) -> CGRect { area(r).rect }
}

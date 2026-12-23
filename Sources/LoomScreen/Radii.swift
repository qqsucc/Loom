import Foundation
import LoomCore

public struct Radii: Equatable {
    public var tl = 0.0, tr = 0.0, br = 0.0, bl = 0.0

    public init() {}

    public init(_ all: Double) {
        tl = all
        tr = all
        br = all
        bl = all
    }

    public init(_ s: ElementStyle, _ size: CGSize) {
        self.init(Double(s.cornerRadius))
        if case let .record(r) = s.corners {
            let all = r["all"]?.asDouble ?? Double(s.cornerRadius)
            tl = max(0, r["topLeading"]?.asDouble ?? all)
            tr = max(0, r["topTrailing"]?.asDouble ?? all)
            bl = max(0, r["bottomLeading"]?.asDouble ?? all)
            br = max(0, r["bottomTrailing"]?.asDouble ?? all)
        }
        self = clamped(size)
    }

    public func clamped(_ size: CGSize) -> Radii {
        let limit = Double(max(0, min(size.width, size.height))) / 2
        return map { min(max(0, $0), limit) }
    }

    public func map(_ f: (Double) -> Double) -> Radii {
        var r = Radii()
        r.tl = f(tl)
        r.tr = f(tr)
        r.br = f(br)
        r.bl = f(bl)
        return r
    }

    public var isZero: Bool { tl == 0 && tr == 0 && br == 0 && bl == 0 }
}

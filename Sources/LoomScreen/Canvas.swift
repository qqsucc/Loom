import Foundation
import LoomCore

public struct Canvas {
    public var t = Affine()
    public var alpha = 1.0
    public var clip: (rect: CGRect, radii: Radii)?
    var jump = CGPoint.zero

    public init() {}

    public func rounded(_ rect: CGRect, _ radii: Radii) -> (CGRect, Radii) {
        guard let clip, !clip.radii.isZero else { return (rect, radii) }
        let shared = rect.intersection(clip.rect)
        guard !shared.isNull, shared.width > 0, shared.height > 0 else { return (.zero, radii) }
        let c = clip.rect
        func near(_ x: CGFloat, _ y: CGFloat, _ cx: CGFloat, _ cy: CGFloat, _ radius: Double) -> Double {
            abs(x - cx) < 0.5 && abs(y - cy) < 0.5 ? radius : 0
        }
        let tl = near(shared.minX, shared.minY, c.minX, c.minY, clip.radii.tl), tr = near(shared.maxX, shared.minY, c.maxX, c.minY, clip.radii.tr)
        let br = near(shared.maxX, shared.maxY, c.maxX, c.maxY, clip.radii.br), bl = near(shared.minX, shared.maxY, c.minX, c.maxY, clip.radii.bl)
        guard max(tl, tr, br, bl) > 0 else { return (rect, radii) }
        var out = radii
        out.tl = max(out.tl, tl)
        out.tr = max(out.tr, tr)
        out.br = max(out.br, br)
        out.bl = max(out.bl, bl)
        return (shared, out)
    }

    public func fill(_ rect: CGRect, _ radii: Radii, _ ink: Ink?, border: Double = 0, borderInk: Ink = .clear, shadow: ScreenShadow? = nil, into sink: ScreenSink) {
        guard rect.width > 0, rect.height > 0, alpha > 0, ink != nil || border > 0 else { return }
        let (r, c) = rounded(t.area(rect).rect, radii)
        guard r.width > 0, r.height > 0 else { return }
        sink.quad(r, c, ink?.faded(alpha), border: border, borderInk.faded(alpha), shadow: shadow)
    }

    public func gradient(_ rect: CGRect, _ radii: Radii, _ g: Gradient, into sink: ScreenSink) {
        let (r, c) = rounded(t.area(rect).rect, radii)
        guard r.width > 0, r.height > 0 else { return }
        sink.gradient(r, c, from: t.apply(g.from), to: t.apply(g.to), stops: g.stops, opacity: alpha)
    }

    public func clipping(_ rect: CGRect, _ radii: Radii, into sink: ScreenSink, _ body: (Canvas) -> Void) {
        let area = t.area(rect)
        sink.pushClip(area.rect, Radii())
        var inner = self
        if !radii.isZero {
            inner.clip = (area.rect, radii)
        } else if let clip, Area(clip.rect).touches(area) {
            inner.clip = clip
        }
        body(inner)
        sink.popClip()
    }
}

public struct Gradient {
    public var stops: [(at: Double, ink: Ink)]
    public var from: CGPoint
    public var to: CGPoint
}

import CLoomHost
import Foundation
import LoomCore

struct Gradient {
    var stops: [(at: Double, ink: Ink)]
    var angle: Double
    var radial: (center: CGPoint, radius: CGSize)?
}

struct Canvas {
    var t = Affine()
    var alpha = 1.0
    var pressFactor = 1.0
    var clip: (rect: CGRect, radii: Radii)?

    func moved(_ x: Double, _ y: Double, opacity: Double) -> Canvas {
        var canvas = self
        canvas.t = Affine.translation(x, y).then(t)
        canvas.alpha *= opacity
        return canvas
    }

    func rounded(_ rect: CGRect, _ radii: Radii) -> (CGRect, Radii) {
        guard let clip, !clip.radii.isZero else { return (rect, radii) }
        let shared = rect.intersection(clip.rect)
        guard !shared.isNull, shared.width > 0, shared.height > 0 else { return (.zero, radii) }
        let c = clip.rect
        func near(_ x: CGFloat, _ y: CGFloat, _ cx: CGFloat, _ cy: CGFloat, _ radius: Double) -> Double {
            let dx = Double(abs(x - cx)), dy = Double(abs(y - cy))
            return dx < 0.5 && dy < 0.5 ? radius : 0
        }
        let tl = near(shared.minX, shared.minY, c.minX, c.minY, clip.radii.tl)
        let tr = near(shared.maxX, shared.minY, c.maxX, c.minY, clip.radii.tr)
        let br = near(shared.maxX, shared.maxY, c.maxX, c.maxY, clip.radii.br)
        let bl = near(shared.minX, shared.maxY, c.minX, c.maxY, clip.radii.bl)
        guard max(tl, tr, br, bl) > 0 else { return (rect, radii) }
        var out = radii
        out.tl = max(out.tl, tl)
        out.tr = max(out.tr, tr)
        out.br = max(out.br, br)
        out.bl = max(out.bl, bl)
        return (shared, out)
    }

    private func shaped(_ rect: CGRect, _ radii: Radii) -> (Area, Radii) {
        let area = t.area(rect), scale = t.magnitude, radii = radii.isZero ? radii : radii.map { $0 * scale }
        guard let clip, !clip.radii.isZero else { return (area, radii) }
        let (shared, corners) = rounded(area.rect, radii)
        return (Area(shared), corners)
    }

    private func outline(_ r: CGRect, _ radii: Radii) {
        let x0 = Double(r.minX), y0 = Double(r.minY), x1 = Double(r.maxX), y1 = Double(r.maxY)
        let k = 0.5522847498
        loom_path_begin()
        move(x0 + radii.tl, y0)
        line(x1 - radii.tr, y0)
        if radii.tr > 0 { cubic(x1 - radii.tr * (1 - k), y0, x1, y0 + radii.tr * (1 - k), x1, y0 + radii.tr) }
        line(x1, y1 - radii.br)
        if radii.br > 0 { cubic(x1, y1 - radii.br * (1 - k), x1 - radii.br * (1 - k), y1, x1 - radii.br, y1) }
        line(x0 + radii.bl, y1)
        if radii.bl > 0 { cubic(x0 + radii.bl * (1 - k), y1, x0, y1 - radii.bl * (1 - k), x0, y1 - radii.bl) }
        line(x0, y0 + radii.tl)
        if radii.tl > 0 { cubic(x0, y0 + radii.tl * (1 - k), x0 + radii.tl * (1 - k), y0, x0 + radii.tl, y0) }
        loom_path_close()
    }

    func move(_ x: Double, _ y: Double) {
        let p = t.apply(x, y)
        loom_path_move(Float(p.x), Float(p.y))
    }

    func line(_ x: Double, _ y: Double) {
        let p = t.apply(x, y)
        loom_path_line(Float(p.x), Float(p.y))
    }

    func cubic(_ ax: Double, _ ay: Double, _ bx: Double, _ by: Double, _ x: Double, _ y: Double) {
        let a = t.apply(ax, ay), b = t.apply(bx, by), p = t.apply(x, y)
        loom_path_cubic(Float(a.x), Float(a.y), Float(b.x), Float(b.y), Float(p.x), Float(p.y))
    }

    private func gradient(_ g: Gradient) {
        loom_gradient(Float(g.angle))
        for stop in g.stops { loom_gradient_stop(Float(stop.at), stop.ink.faded(alpha).packed) }
    }

    func fill(_ rect: CGRect, _ ink: Ink?) { fill(rect, Radii(), ink) }

    func fill(_ rect: CGRect, _ radii: Radii, _ ink: Ink?, gradient g: Gradient? = nil, border: Double = 0, borderInk: Ink = .clear, dash: [Double] = []) {
        guard rect.width > 0, rect.height > 0, alpha > 0, ink != nil || g != nil || border > 0 else { return }
        if let g, let radial = g.radial {
            rings(rect, radii, g, radial)
            if border > 0 { fill(rect, radii, nil, border: border, borderInk: borderInk, dash: dash) }
            return
        }
        let ink = (ink ?? .clear).faded(alpha)
        let dashed = border > 0 && dash.contains { $0 > 0 }
        guard t.isStraight && !dashed else {
            outline(rect, radii)
            if ink.a > 0 || g != nil {
                if let g { gradient(g) }
                loom_path_fill(ink.packed, false)
            }
            if border > 0 {
                outline(rect.insetBy(dx: CGFloat(border / 2), dy: CGFloat(border / 2)), radii.map { max(0, $0 - border / 2) })
                for length in dash where length > 0 { loom_path_dash(Float(length * t.magnitude)) }
                loom_path_stroke(borderInk.faded(alpha).packed, Float(border * t.magnitude), 0, 0)
            }
            return
        }
        let (r, c) = shaped(rect, radii)
        guard r.width > 0, r.height > 0 else { return }
        if let g { gradient(g) }
        loom_quad(Float(r.left), Float(r.top), Float(r.width), Float(r.height), Float(c.tl), Float(c.tr), Float(c.br), Float(c.bl), ink.packed,
                  Float(border * t.magnitude), borderInk.faded(alpha).packed)
    }

    enum Rings {
        case inward([Ink]), outward([Ink]), apart([Ink])

        var inks: [Ink] {
            switch self {
            case let .inward(inks), let .outward(inks), let .apart(inks): return inks
            }
        }
    }

    static func ringCount(_ radius: Double, _ inks: [Ink]) -> Int {
        let smooth = max(16, min(96, radius / 3)).rounded(.up)
        guard inks.contains(where: { $0.a < 1 }) else { return Int(smooth) }
        func change(_ part: (Ink) -> Double) -> Double { zip(inks, inks.dropFirst()).reduce(0) { $0 + abs(part($1.0) - part($1.1)) } }
        let most = max(change { $0.a }, change { $0.r * $0.a }, change { $0.g * $0.a }, change { $0.b * $0.a })
        return Int(min(smooth, max(8, (most * 255 / 4).rounded(.up))))
    }

    static func rings(_ stops: [(at: Double, ink: Ink)], _ radius: Double) -> Rings? {
        guard let first = stops.first, let last = stops.last else { return nil }
        func ink(_ at: Double) -> Ink {
            var low = first
            for stop in stops {
                if stop.at >= at { return stop.at > low.at ? low.ink.mixed(stop.ink, max(0, min(1, (at - low.at) / (stop.at - low.at)))) : stop.ink }
                low = stop
            }
            return last.ink
        }
        func inks(_ count: Int) -> [Ink] { (0..<count).map { ink((Double($0) + 0.5) / Double(count)) } + [last.ink] }
        let count = ringCount(radius, stops.map(\.ink)), layered = inks(count)
        if let layers = overlays(layered.reversed()) { return .inward(layers) }
        if let layers = overlays(layered) { return .outward(layers) }
        return .apart(count < 24 ? inks(24) : layered)
    }

    static func overlays(_ inks: [Ink]) -> [Ink]? {
        func whole(_ v: Double) -> Double { (max(0, min(1, v)) * 255).rounded() / 255 }
        var below = Ink.clear, layers: [Ink] = []
        for ink in inks {
            let goal = Ink(ink.r * ink.a, ink.g * ink.a, ink.b * ink.a, ink.a)
            let a = below.a >= 1 || ink.a >= 1 ? whole(ink.a) : whole((ink.a - below.a) / (1 - below.a)), rest = 1 - a
            func part(_ goal: Double, _ old: Double) -> Double { a > 0 ? whole((goal - old * rest) / a) : 0 }
            let layer = Ink(part(goal.r, below.r), part(goal.g, below.g), part(goal.b, below.b), a)
            below = Ink(layer.r * a + below.r * rest, layer.g * a + below.g * rest, layer.b * a + below.b * rest, a + below.a * rest)
            guard max(abs(below.r - goal.r), abs(below.g - goal.g), abs(below.b - goal.b), abs(below.a - goal.a)) < 0.012 else { return nil }
            layers.append(layer)
        }
        return layers
    }

    private func rings(_ rect: CGRect, _ radii: Radii, _ g: Gradient, _ radial: (center: CGPoint, radius: CGSize)) {
        guard radial.radius.width > 0, radial.radius.height > 0,
              let rings = Self.rings(g.stops.map { ($0.at, $0.ink.faded(alpha)) }, Double(max(radial.radius.width, radial.radius.height)) * t.magnitude) else { return }
        let count = rings.inks.count - 1
        let area = t.bounds(rect)
        loom_clip_push(Float(area.minX), Float(area.minY), Float(area.width), Float(area.height))
        func ellipse(_ step: Int) {
            guard step > 0 else { return }
            let k = Double(step) / Double(count)
            let w = Double(radial.radius.width) * k, h = Double(radial.radius.height) * k, cx = Double(radial.center.x), cy = Double(radial.center.y), c = 0.5522847498
            move(cx + w, cy)
            cubic(cx + w, cy + h * c, cx + w * c, cy + h, cx, cy + h)
            cubic(cx - w * c, cy + h, cx - w, cy + h * c, cx - w, cy)
            cubic(cx - w, cy - h * c, cx - w * c, cy - h, cx, cy - h)
            cubic(cx + w * c, cy - h, cx + w, cy - h * c, cx + w, cy)
            loom_path_close()
        }
        func paint(_ ink: Ink, _ trace: () -> Void) {
            guard ink.a > 0 else { return }
            loom_path_begin()
            trace()
            loom_path_fill(ink.packed, true)
        }
        switch rings {
        case let .inward(layers):
            paint(layers[0]) { outline(rect, radii) }
            for step in 1...count { paint(layers[step]) { ellipse(count + 1 - step) } }
        case let .outward(layers):
            for step in 0...count {
                paint(layers[step]) {
                    outline(rect, radii)
                    ellipse(step)
                }
            }
        case let .apart(inks):
            for step in 0..<count {
                paint(inks[step]) {
                    ellipse(step + 1)
                    ellipse(step)
                }
            }
            paint(inks[count]) {
                outline(rect, radii)
                ellipse(count)
            }
        }
        loom_clip_pop()
    }

    func shadow(_ rect: CGRect, radius: Double, dx: Double, dy: Double, blur: Double, _ ink: Ink) {
        guard ink.a * alpha > 0, rect.width > 0, rect.height > 0 else { return }
        let r = t.bounds(rect), k = t.magnitude
        loom_shadow(Float(r.minX), Float(r.minY), Float(r.width), Float(r.height), Float(radius * k), Float(dx * k), Float(dy * k), Float(blur * k), 0, false, ink.faded(alpha).packed)
    }

    func text(_ block: TextBlock, x: Double, y: Double, width: Double, align: Align, tint: Ink? = nil) {
        let scale = Float(t.magnitude), ink = (tint ?? .clear).packed
        for line in 0..<block.lines {
            let p = t.apply(x + block.lead(line, width: width, align: align), y + block.baselines[line])
            loom_text_paint(block.id, UInt32(line), Float(p.x), Float(p.y), scale, Float(alpha), tint != nil, ink)
        }
    }

    func image(_ id: UInt32, _ rect: CGRect, picture: CGRect, _ radii: Radii, time: Double, tint: Ink?) -> Bool {
        let whole = t.area(picture)
        let (r, c) = shaped(rect, radii)
        guard r.width > 0, r.height > 0 else { return true }
        return loom_image_paint(id, time, Float(r.left), Float(r.top), Float(r.width), Float(r.height), Float(whole.left), Float(whole.top), Float(whole.width), Float(whole.height),
                                Float(c.tl), Float(c.tr), Float(c.br), Float(c.bl), tint?.packed ?? 0, Float(alpha))
    }

    func blurred(_ id: UInt32, _ rect: CGRect, picture: CGRect, radius: Double, time: Double, tint: Ink?) -> Bool {
        let whole = t.area(picture), r = t.area(rect), reach = CGFloat(-3 * radius)
        let (seen, c) = shaped(rect.insetBy(dx: reach, dy: reach), Radii())
        guard seen.width > 0, seen.height > 0 else { return true }
        return loom_image_blur(id, time, Float(r.left), Float(r.top), Float(r.width), Float(r.height), Float(whole.left), Float(whole.top), Float(whole.width), Float(whole.height),
                               Float(seen.left), Float(seen.top), Float(seen.width), Float(seen.height), Float(c.tl), Float(c.tr), Float(c.br), Float(c.bl),
                               Float(radius * t.magnitude), tint?.packed ?? 0, Float(alpha))
    }

    func clipping(_ rect: CGRect, _ radii: Radii, _ body: (Canvas) -> Void) {
        let area = t.area(rect)
        loom_clip_push(Float(area.left), Float(area.top), Float(area.width), Float(area.height))
        var inner = self
        if !radii.isZero {
            inner.clip = (area.rect, radii.map { $0 * t.magnitude })
        } else if let clip, Area(clip.rect).touches(area) {
            inner.clip = clip
        }
        body(inner)
        loom_clip_pop()
    }
}

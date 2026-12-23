import Foundation
import LoomCore
import LoomCoreAnimation

public final class Painter {
    private unowned let sink: ScreenSink
    private unowned let content: ScreenContent
    public var scale = 2.0
    public var generation = 0
    public private(set) var time = 0.0
    public private(set) var animates = false
    public private(set) var isAtRest = false
    public private(set) var walked = 0
    public private(set) var reused = 0
    public private(set) var isCovered = true
    private let coverage: ScreenCoverage
    private var visits = 0
    private var structural: LoomCurve?
    private var isStill = false
    private var animatesEverything = false
    private var clock = Motion.waiting
    private var waiting: [Look] = []
    private var busy = false
    private var stayed = false
    private var unit: Look?
    private var scrolls: [ObjectIdentifier: Look] = [:]
    private var pinned: [ObjectIdentifier: Double] = [:]
    private static let margin = 60.0

    public init(sink: ScreenSink, content: ScreenContent, nodes: [Node] = []) {
        self.sink = sink
        self.content = content
        coverage = ScreenCoverage(nodes)
    }

    public func keepsMoving() { busy = true }
    public var currentUnit: Look? { unit }

    public func look(_ e: Element) -> Look {
        if e.kind.isScroll {
            let id = ObjectIdentifier(e)
            if let known = scrolls[id] { return current(known, e) }
            let made = made(e)
            scrolls[id] = made
            return made
        }
        if let known = e.renderObject as? Look { return current(known, e) }
        let made = made(e)
        e.renderObject = made
        return made
    }

    private func made(_ e: Element) -> Look {
        let look = Look(e, content, generation)
        if look.playback != nil { wait(for: look) }
        return look
    }

    private func current(_ look: Look, _ e: Element) -> Look {
        guard look.stamp != e.styleStamp || look.generation != generation else { return look }
        let from = look.stance(at: time), surface = look.surface(at: time), rest = look.stance, repaints = look.generation == generation
        look.refresh(e, content, generation)
        if look.placed != nil {
            let mixes = repaints && surface.mixed(look.surface, 0) != nil
            if look.stance != rest || mixes {
                let curve = isStill ? nil : Self.curve(of: e) ?? (animatesEverything ? structural : nil)
                look.motion = look.motion ?? Motion()
                look.motion?.change = curve.map { Change(from: from, surface: mixes ? surface : nil, curve: $0, begin: clock) }
                if look.motion?.isEmpty == true { look.motion = nil }
            }
        }
        if look.isWaiting { wait(for: look) }
        return look
    }

    private func wait(for look: Look) {
        if clock == Motion.waiting { waiting.append(look) } else { look.start(at: clock) }
    }

    private static func curve(of e: Element) -> LoomCurve? {
        let duration = e.style.animation
        return duration > 0 ? e.style.animationCurve ?? .timed("default", duration) : nil
    }

    public func update(_ root: Element, lists: [Element], near screen: CGRect, removed: [Element], animation: Double, curve: LoomCurve? = nil, animatesEverything: Bool = false, isStill: Bool = false) {
        self.isStill = isStill
        self.animatesEverything = animatesEverything
        structural = isStill ? nil : animation > 0 ? curve ?? .timed("easeOut", animation) : structural
        for e in removed {
            if !isStill { retire(e, animation) }
            drop(e)
        }
        settle(root)
        for list in lists { approach(list, near: screen) }
    }

    public func shiftRows(of list: Element, by distance: CGFloat) {
        for row in list.children {
            guard !row.kind.isTransparent else {
                shiftRows(of: row, by: distance)
                continue
            }
            if let look = row.renderObject as? Look, let placed = look.placed { look.placed = placed.offsetBy(dx: 0, dy: distance) }
        }
    }

    public func shiftExits(in scroll: ObjectIdentifier, by distance: CGFloat) {
        guard let look = scrolls[scroll] else { return }
        for i in look.ghosts.indices { look.ghosts[i].frame.origin.y += distance }
    }

    public func drift(_ scroll: ObjectIdentifier, by distance: CGFloat) {
        guard let look = scrolls[scroll], let structural else { return }
        look.drift = Track(from: Double(distance) + (look.drift?.value(at: time) ?? 0), to: 0, curve: structural, begin: Motion.waiting)
        wait(for: look)
    }

    private func approach(_ list: Element, near screen: CGRect) {
        guard let parent = list.layoutParent else { return }
        let origin = originOnScreen(parent)
        let near = screen.offsetBy(dx: -origin.x, dy: -origin.y)
        for row in list.children where row.touched && (row.kind.isTransparent ? row.layoutChildren.contains { $0.frame.intersects(near) } : row.frame.intersects(near)) { settle(row) }
    }

    private func originOnScreen(_ e: Element) -> CGPoint {
        var x = CGFloat.zero, y = CGFloat.zero, next: Element? = e
        while let e = next {
            if e.kind.isScroll {
                x -= e.scrollOffset.x
                y -= e.scrollOffset.y
            }
            if !e.kind.isTransparent {
                x += e.frame.minX
                y += e.frame.minY
            } else if !pinned.isEmpty, let shift = pinned[ObjectIdentifier(e)] {
                y += CGFloat(shift)
            }
            next = e.parent
        }
        return CGPoint(x: x, y: y)
    }

    public func rectOnScreen(_ e: Element) -> CGRect {
        guard let origin = e.parent.map(originOnScreen) else { return e.frame }
        return e.frame.offsetBy(dx: origin.x, dy: origin.y)
    }

    private func retire(_ e: Element, _ animation: Double) {
        if e.kind.isScroll { scrolls[ObjectIdentifier(e)] = nil }
        func tops(_ x: Element) {
            if x.kind.isTransparent { return x.children.forEach(tops) }
            guard let look = x.renderObject as? Look, var host = look.owner, var frame = look.placed, look.run == nil || look.visited == visits else { return }
            host.isFresh = false
            while !host.isHost, let owner = host.owner, let placed = host.placed {
                frame.origin = CGPoint(x: frame.minX + placed.minX, y: frame.minY + placed.minY)
                host = owner
                host.isFresh = false
            }
            guard let ghost = ghost(x, look, frame, animation) else { return }
            host.ghosts.append(ghost)
            wait(for: host)
            while let owner = host.owner {
                host = owner
                host.isFresh = false
            }
        }
        tops(e)
    }

    private func ghost(_ e: Element, _ look: Look, _ frame: CGRect, _ animation: Double) -> Look.Ghost? {
        func fade(_ curve: LoomCurve) -> Track { Track(from: look.stance(at: time).opacity, to: 0, curve: curve, begin: Motion.waiting) }
        guard let side = LoomTransition(e.style.transition).exit else {
            return animation > 0 ? Look.Ghost(element: e, look: look, life: look.life, frame: frame, slide: look.motion?.slide, opacity: fade(.timed("linear", animation))) : nil
        }
        guard !side.isImmediate else { return nil }
        let curve = Self.sideCurve(e)
        let scale = side.name == "shrink" ? Track(from: 1, to: Double(side.scale ?? 0.2), curve: curve, begin: Motion.waiting) : nil
        return Look.Ghost(element: e, look: look, life: look.life, frame: frame, slide: look.motion?.slide, opacity: fade(curve), scale: scale)
    }

    private static func sideCurve(_ e: Element) -> LoomCurve {
        let own = e.style.animation, duration = own > 0 ? own : 0.2
        guard var curve = e.style.animationCurve, case .timing = curve.kind else { return .timed("easeInOut", duration) }
        curve.duration = duration
        return curve
    }

    private func drop(_ e: Element) {
        if let look = e.renderObject as? Look, look.content != nil { content.retire(look) }
        e.children.forEach(drop)
    }

    @discardableResult
    private func settle(_ e: Element) -> Bool {
        guard e.touched || !e.rendered else { return false }
        let look = e.kind.isTransparent ? nil : look(e)
        if let look, e.dirty.contains(.created) {
            if look.content != nil { content.retire(look) }
            look.renew()
        }
        let differs = look?.settle(e) ?? e.dirty.contains(.created), moved = e.dirty.contains(.moved)
        var changed = differs || !e.rendered || !e.dirty.subtracting(.moved).isEmpty
        if let look {
            if let structural, look.isHost, e.dirty.contains(.created), look.placed == nil, content.appears(e) { appear(e, look, structural.duration) }
            if e.kind.isScroll { content.prepareScroll(e) }
            if changed, look.draws { content.prepare(e, look) }
        }
        if differs, !coverage.covers(e) { isCovered = false }
        if !e.isLazy {
            for child in e.children where settle(child) { changed = true }
        }
        if changed {
            look?.isFresh = false
            look?.holdsScroll = nil
            look?.players = nil
        }
        e.touched = false
        e.dirty = Dirty(rawValue: 0)
        e.rendered = true
        return changed || moved
    }

    private func appear(_ e: Element, _ look: Look, _ animation: Double) {
        if e.style.transition.isEmpty, inheritsNoEntrance(e) { return }
        let side = LoomTransition(e.style.transition).enter
        func rise(_ from: Double, _ curve: LoomCurve) -> Track { Track(from: from, to: 1, curve: curve, begin: Motion.waiting) }
        switch side.name {
        case "none": return
        case "pop", "scale": look.motion = Motion(opacity: rise(0, .timed("linear", 0.2)), scale: rise(0.6, .pop))
        case "grow":
            let curve = Self.sideCurve(e)
            look.motion = Motion(opacity: rise(0, curve), scale: rise(Double(side.scale ?? 0.2), curve))
        case "fade", "opacity": look.motion = Motion(opacity: rise(0, e.style.animationCurve ?? .timed("linear", max(0.2, animation))))
        default: look.motion = Motion(opacity: rise(0, .timed("easeOut", animation)))
        }
        wait(for: look)
    }

    private func inheritsNoEntrance(_ e: Element) -> Bool {
        var parent = e.parent
        while let x = parent {
            if x.style.transition == "none" { return true }
            if x.renderObject != nil { return false }
            parent = x.parent
        }
        return false
    }

    private func holdsScroll(_ e: Element) -> Bool {
        if e.kind.isScroll || e.isLazy { return true }
        return e.kind.isTransparent ? e.children.contains(where: holdsScroll) : holdsScroll(e, look(e))
    }

    private func holdsScroll(_ e: Element, _ look: Look) -> Bool {
        if let known = look.holdsScroll { return known }
        let holds = e.kind.isScroll || e.children.contains(where: holdsScroll)
        look.holdsScroll = holds
        return holds
    }

    public func paint(_ root: Element, size: CGSize, background: Ink, time: Double, atRest: Bool = false) {
        self.time = time
        isAtRest = atRest
        if atRest { structural = nil }
        clock = time
        for look in waiting { look.start(at: time) }
        waiting.removeAll(keepingCapacity: true)
        visits += 1
        animates = false
        walked = 0
        reused = 0
        let bounds = CGRect(origin: .zero, size: size)
        let canvas = Canvas()
        if !pinned.isEmpty { pinned.removeAll(keepingCapacity: true) }
        canvas.fill(bounds, Radii(), background, into: sink)
        stage(root, nil, canvas, Area(bounds))
        structural = nil
        isStill = false
        clock = Motion.waiting
    }

    private func snapped(_ v: Double) -> Double { (v * scale).rounded() / scale }

    private func enter(_ look: Look) -> Bool {
        defer { look.visited = visits }
        return look.visited == visits - 1
    }

    private func place(_ e: Element, _ look: Look, _ canvas: Canvas, stayed: Bool) -> (frame: CGRect, jump: CGPoint) {
        let rest = e.frame
        var jump = CGPoint.zero
        if !stayed, look.placed != nil {
            look.motion = nil
            look.drift = nil
            look.ghosts.removeAll()
            look.placed = rest
        }
        if look.placed != rest || canvas.jump != .zero {
            if let placed = look.placed {
                if !look.isHost {
                    jump = CGPoint(x: canvas.jump.x + placed.minX - rest.minX, y: canvas.jump.y + placed.minY - rest.minY)
                } else if !isStill, let curve = Self.curve(of: e) ?? structural {
                    let shown = look.motion?.slide?.frame(placed, at: time) ?? placed
                    look.motion = look.motion ?? Motion()
                    look.motion?.slide = Slide(shown.offsetBy(dx: canvas.jump.x, dy: canvas.jump.y), to: rest, curve, begin: time)
                }
            }
            look.placed = rest
        }
        return (settled(e, look), jump)
    }

    private func settled(_ e: Element, _ look: Look) -> CGRect {
        guard look.motion != nil else { return e.frame }
        look.motion?.drop(endedBy: time)
        guard let motion = look.motion, !motion.isEmpty else {
            look.motion = nil
            return e.frame
        }
        return motion.slide?.frame(e.frame, at: time) ?? e.frame
    }

    private func stage(_ e: Element, _ owner: Look?, _ canvas: Canvas, _ visible: Area) {
        if e.kind.isTransparent { return stages(e, owner, canvas, visible) }
        if e.touched {
            guard canvas.t.area(e.frame).touches(visible, within: Self.margin) else { return }
            settle(e)
        }
        let look = look(e)
        guard !look.skipped else { return }
        if look.owner !== owner { look.owner = owner }
        guard holdsScroll(e, look) else { return unit(e, look, canvas, visible) }
        walked += 1
        let (frame, jump) = place(e, look, canvas, stayed: enter(look))
        if look.motion != nil { animates = true }
        var c = canvas
        c.jump = jump
        let opacity = look.stance(at: time).opacity * (look.motion?.opacity?.value(at: time) ?? 1)
        guard opacity > 0.001 else { return }
        if opacity < 1 { sink.pushOpacity(opacity) }
        defer { if opacity < 1 { sink.popOpacity() } }
        c.t = canvas.t.moved(Double(frame.minX), Double(frame.minY))
        let bounds = CGRect(origin: .zero, size: frame.size), radii = look.radii(e, frame.size, at: time)
        box(e, look, c, bounds, radii)
        guard e.kind.isScroll else {
            stages(e, look, c, visible)
            return ghosts(look, c)
        }
        let offset = content.scrollOffset(e), area = c.t.area(bounds)
        sink.pushClip(area.rect, Radii())
        if look.drift?.ends(by: time) == true { look.drift = nil }
        let x = snapped(c.t.tx - Double(offset.x)), y = snapped(c.t.ty - Double(offset.y)) + (look.drift?.value(at: time) ?? 0)
        if look.drift != nil { animates = true }
        sink.pushTransform(.translation(x, y))
        let inner = Canvas(), shown = visible.shared(area)
        stages(e, look, inner, Area(left: shown.left - x, top: shown.top - y, right: shown.right - x, bottom: shown.bottom - y))
        ghosts(look, inner)
        sink.popTransform()
        sink.popClip()
    }

    private func stages(_ e: Element, _ owner: Look?, _ canvas: Canvas, _ visible: Area) {
        guard let pin = pin(e, top: visible.top) else {
            for child in e.children { stage(child, owner, canvas, visible) }
            return
        }
        for child in e.children where child !== pin.row { stage(child, owner, canvas, visible) }
        var shifted = canvas
        shifted.t = canvas.t.moved(0, pin.shift)
        pinned[ObjectIdentifier(pin.row)] = pin.shift
        stage(pin.row, owner, shifted, visible)
    }

    private func pin(_ e: Element, top: Double) -> (row: Element, shift: Double)? {
        guard e.stickyRows != nil, let list = e.layoutParent, let pin = e.stickyHeader(top: CGFloat(top) - list.frame.minY - list.style.padding.top + e.stickyTopInset),
              let rows = e.lazyRows, rows.indices.contains(pin.row), let row = rows[pin.row] else { return nil }
        return (row, max(0, snapped(Double(pin.y - e.rowOffsets[pin.row]))))
    }

    public func forEachPlayer(in root: Element, _ body: (_ player: Look, _ area: CGRect, _ shown: CGRect) -> Void) { players(root, .zero, .zero, top: 0, body) }

    private func players(_ e: Element, _ origin: CGPoint, _ lead: CGPoint, top: Double, _ body: (Look, CGRect, CGRect) -> Void) {
        guard !e.kind.isTransparent else {
            let pin = pin(e, top: top)
            for child in e.children { players(child, CGPoint(x: origin.x, y: origin.y + (child === pin?.row ? CGFloat(pin?.shift ?? 0) : 0)), lead, top: top, body) }
            return
        }
        guard !e.touched, let look = e.kind.isScroll ? scrolls[ObjectIdentifier(e)] : e.renderObject as? Look, !look.skipped else { return }
        var at = CGPoint(x: origin.x + e.frame.minX, y: origin.y + e.frame.minY), lead = lead, top = top - Double(e.frame.minY)
        guard holdsScroll(e, look) else {
            for player in playersInside(e, look) {
                let area = player.area.offsetBy(dx: at.x, dy: at.y)
                body(player.look, area, area.offsetBy(dx: lead.x, dy: lead.y))
            }
            return
        }
        if e.kind.isScroll {
            let offset = content.playbackOffset(e), shown = content.scrollOffset(e)
            lead = CGPoint(x: lead.x + offset.x - shown.x, y: lead.y + offset.y - shown.y)
            at = CGPoint(x: at.x - offset.x, y: at.y - offset.y)
            top = max(0, top) + Double(offset.y)
        }
        for child in e.children { players(child, at, lead, top: top, body) }
    }

    private func playersInside(_ unit: Element, _ look: Look) -> [(look: Look, area: CGRect)] {
        if let known = look.players { return known }
        var found: [(look: Look, area: CGRect)] = []
        func visit(_ e: Element, _ origin: CGPoint) {
            if e.kind == .media, let look = e.renderObject as? Look { found.append((look, CGRect(origin: origin, size: e.frame.size))) }
            for child in e.children { visit(child, child.kind.isTransparent ? origin : CGPoint(x: origin.x + child.frame.minX, y: origin.y + child.frame.minY)) }
        }
        visit(unit, .zero)
        look.players = found
        return found
    }

    private func unit(_ e: Element, _ look: Look, _ canvas: Canvas, _ visible: Area) {
        stayed = enter(look)
        let (frame, jump) = place(e, look, canvas, stayed: stayed)
        let area = canvas.t.area(frame)
        guard area.touches(visible, within: Self.margin) else { return }
        let shown = shown(e, look, frame)
        if shown.isMoving { animates = true }
        let opacity = shown.opacity
        guard opacity > 0.001 else { return }
        let left = canvas.t.tx + Double(frame.minX), top = canvas.t.ty + Double(frame.minY), slides = look.motion?.slide != nil
        let x = slides ? left : snapped(left), y = slides ? top : snapped(top)
        sink.pushTransform(shown.turn.then(.translation(x, y)))
        if opacity < 1 { sink.pushOpacity(opacity) }
        let run = look.run ?? sink.makeRun()
        look.run = run
        if jump != .zero, structural != nil || look.holdsCurves { look.isFresh = false }
        if !look.redraws, advance(look, run, isShown: area.touches(visible)) {
            reused += 1
            sink.reuse(run)
        } else {
            record(e, look, run, frame.size, jump)
        }
        if opacity < 1 { sink.popOpacity() }
        sink.popTransform()
    }

    private func shown(_ e: Element, _ look: Look, _ frame: CGRect) -> (turn: Affine, opacity: Double, isMoving: Bool, fades: Bool) {
        guard look.motion != nil || look.playback != nil || e.kind == .radialProgress || look.stance.pose != Pose() else { return (Affine(), look.stance.opacity, false, false) }
        let motion = look.motion, sample = look.sample(at: time), stance = look.stance(at: time), size = frame.size
        var turn = Affine()
        if e.kind == .radialProgress { turn = Pose(degrees: time.truncatingRemainder(dividingBy: 2) * 180).affine(size) }
        if let pose = sample?.pose, !pose.isRest { turn = turn.then(pose.affine(size)) }
        if let scale = motion?.scale?.value(at: time) { turn = turn.then(Pose(scaleX: scale, scaleY: scale).affine(size)) }
        if !stance.pose.isRest { turn = turn.then(stance.pose.affine(size)) }
        return (turn, (sample?.opacity ?? stance.opacity) * (motion?.opacity?.value(at: time) ?? 1), motion != nil || sample != nil || e.kind == .radialProgress,
                sample?.opacity != nil || motion?.opacity != nil || motion?.change.map { $0.from.opacity != look.stance.opacity } == true)
    }

    private func record(_ e: Element, _ look: Look, _ run: ScreenRun, _ size: CGSize, _ jump: CGPoint) {
        var canvas = Canvas()
        canvas.jump = jump
        busy = false
        look.holdsCurves = false
        unit = look
        look.media.removeAll(keepingCapacity: true)
        look.movers.removeAll(keepingCapacity: true)
        sink.record(run) { body(e, look, canvas, size) }
        unit = nil
        look.isFresh = !busy
        if busy || !look.movers.isEmpty { animates = true }
    }

    private func advance(_ unit: Look, _ run: ScreenRun, isShown: Bool) -> Bool {
        guard unit.isFresh, sink.holds(run), !isShown || unit.media.allSatisfy({ content.refresh($0, in: run) }) else { return false }
        for mover in unit.movers {
            let frame = settled(mover.element, mover.look), shown = shown(mover.element, mover.look, frame)
            guard shown.isMoving else { return false }
            sink.move(run, at: mover.place, to: shown.turn.then(.translation(Double(frame.minX), Double(frame.minY))).then(mover.origin))
        }
        if !unit.movers.isEmpty { animates = true }
        return true
    }

    private func body(_ e: Element, _ look: Look, _ canvas: Canvas, _ size: CGSize) {
        walked += 1
        let bounds = CGRect(origin: .zero, size: size), radii = look.radii(e, size, at: time)
        box(e, look, canvas, bounds, radii)
        if look.draws {
            let p = look.padding
            let inner = CGRect(x: p.leading, y: p.top, width: max(0, size.width - p.horizontal), height: max(0, size.height - p.vertical))
            content.draw(e, look, in: inner, radii: radii, canvas: canvas, painter: self)
        }
        guard !e.children.isEmpty || !look.ghosts.isEmpty else { return }
        if look.clips {
            canvas.clipping(bounds, radii, into: sink) { children(e, look, $0) }
        } else {
            children(e, look, canvas)
        }
    }

    private func children(_ e: Element, _ look: Look, _ canvas: Canvas) {
        for child in e.children { draw(child, look, canvas) }
        ghosts(look, canvas)
    }

    private func ghosts(_ look: Look, _ canvas: Canvas) {
        guard !look.ghosts.isEmpty else { return }
        look.ghosts.removeAll { $0.isOver || $0.opacity.ends(by: time) }
        guard !look.ghosts.isEmpty else { return }
        (busy, animates) = (true, true)
        for ghost in look.ghosts {
            let frame = ghost.slide?.frame(ghost.frame, at: time) ?? ghost.frame, scale = ghost.scale?.value(at: time) ?? 1
            sink.pushTransform(Pose(scaleX: scale, scaleY: scale).affine(frame.size).then(canvas.t.moved(Double(frame.minX), Double(frame.minY))))
            sink.pushOpacity(ghost.opacity.value(at: time))
            body(ghost.element, ghost.look, Canvas(), frame.size)
            sink.popOpacity()
            sink.popTransform()
        }
    }

    private func draw(_ e: Element, _ owner: Look, _ canvas: Canvas) {
        if e.kind.isTransparent { return e.children.forEach { draw($0, owner, canvas) } }
        let look = look(e)
        guard !look.skipped else { return }
        if look.owner !== owner { look.owner = owner }
        if e.style.animation > 0 { unit?.holdsCurves = true }
        let (frame, jump) = place(e, look, canvas, stayed: stayed), shown = shown(e, look, frame)
        if look.redraws || shown.fades { busy = true }
        var c = canvas
        c.jump = jump
        guard shown.opacity > 0.001 else { return }
        if shown.opacity < 1 { sink.pushOpacity(shown.opacity) }
        defer { if shown.opacity < 1 { sink.popOpacity() } }
        guard shown.isMoving || !look.stance.pose.isRest else {
            c.t = canvas.t.moved(Double(frame.minX), Double(frame.minY))
            return body(e, look, c, frame.size)
        }
        let corners = canvas.clip.flatMap { $0.radii.isZero ? nil : $0 }
        if let corners { sink.pushClip(corners.rect, corners.radii) }
        if shown.isMoving { unit?.movers.append(Look.Mover(place: sink.place, element: e, look: look, origin: canvas.t)) }
        sink.pushTransform(shown.turn.then(.translation(Double(frame.minX), Double(frame.minY))).then(canvas.t))
        var inner = Canvas()
        inner.jump = jump
        body(e, look, inner, frame.size)
        sink.popTransform()
        if corners != nil { sink.popClip() }
    }

    private func box(_ e: Element, _ look: Look, _ c: Canvas, _ bounds: CGRect, _ radii: Radii) {
        switch look.surface(at: time) {
        case .none: return
        case let .plain(ink, border, line): c.fill(bounds, radii, ink, border: border, borderInk: line, into: sink)
        case let .custom(custom):
            if custom.isWallpaper { return content.wallpaper(e, in: c.t.area(bounds).rect, opacity: c.alpha) }
            if let blur = custom.blur {
                sink.backdrop(c.t.area(bounds).rect, radii, blur, tint: custom.ink?.faded(c.alpha))
                c.fill(bounds, radii, nil, border: custom.border, borderInk: custom.line, into: sink)
            } else if let gradient = custom.gradient(bounds) {
                c.gradient(bounds, radii, gradient, into: sink)
            } else {
                c.fill(bounds, radii, custom.ink ?? .clear, border: custom.border, borderInk: custom.line, shadow: custom.shadow, into: sink)
            }
            guard let sides = custom.sides else { return }
            c.fill(CGRect(x: 0, y: 0, width: bounds.width, height: sides.top), Radii(), custom.line, into: sink)
            c.fill(CGRect(x: 0, y: bounds.height - sides.bottom, width: bounds.width, height: sides.bottom), Radii(), custom.line, into: sink)
            c.fill(CGRect(x: 0, y: 0, width: sides.leading, height: bounds.height), Radii(), custom.line, into: sink)
            c.fill(CGRect(x: bounds.width - sides.trailing, y: 0, width: sides.trailing, height: bounds.height), Radii(), custom.line, into: sink)
        }
    }
}

import Foundation
import LoomCore

extension LoomLayerScrollMotion {
    var glideTime: TimeInterval {
        if let now = glide.now { return now() }
        let now = LoomHostClock.now
        guard let clock = view?.frameClock, clock.frameTarget > 0 else { return now }
        let period = clock.framePeriod > 0 ? clock.framePeriod : 1.0 / 60
        var t = clock.frameTarget
        if t < now { t += ceil((now - t) / period) * period }
        return t
    }

    func reportGlidePath(of layer: ScrollLayer, _ e: Element) {
        guard layer.glideChanged == nil else { return }
        layer.glideChanged = { [weak view = view, weak e] in
            guard let view, let e else { return }
            view.onGlidePath?(e)
        }
    }

    func blendPacedStep(_ e: Element, from before: CGFloat, by dy: CGFloat?) {
        guard !glide.owned, let view, let clock = view.frameClock, clock.rateDivisor > 1, clock.framePeriod > 0,
              let layer = e.renderObject as? ScrollLayer, layer.glideTrack == nil, e.overscrollY == 0 else { return }
        let moved = e.scrollOffset.y - before
        guard abs(moved) > 0.5, dy.map({ abs(moved - $0) < 0.5 }) ?? true else { return }
        let native = clock.framePeriod / Double(clock.rateDivisor)
        let now = LoomHostClock.now
        var target = clock.frameTarget
        if target < now { target += ceil((now - target) / clock.framePeriod) * clock.framePeriod }
        reportGlidePath(of: layer, e)
        layer.blendTracking(by: moved, from: max(target - native, now), duration: clock.framePeriod)
    }

    func glidePlan(_ e: Element, _ layer: ScrollLayer, at t: TimeInterval, from y: CGFloat, velocity v: CGFloat) -> LoomGlidePlan {
        LoomGlidePlan(at: t, from: y, velocity: v, maxY: e.maxScrollOffset, clipHeight: e.frame.height,
                      bounceTop: bounces(e, top: true), bounceBottom: bounces(e, top: false), scale: layer.contentsScale,
                      frames: glideFrames(at: t))
    }

    func glideFrames(at t: TimeInterval) -> LoomGlideFrames {
        if glide.now != nil { return LoomGlideFrames(phase: t, period: LoomGlidePlan.replayFramePeriod) }
        let rate = view?.screenRate ?? LoomView.mainScreenRate
        let period = 1 / Double(max(1, rate))
        guard let clock = view?.frameClock, clock.frameTarget > 0 else { return LoomGlideFrames(phase: t, period: period) }
        return LoomGlideFrames(phase: clock.frameTarget, period: period)
    }

    func tickGlide() -> Bool {
        guard glide.owned else { return false }
        guard let e = glide.element, e.rendered, let layer = e.renderObject as? ScrollLayer else {
            LoomGlideTrace.log("stop reason=element-gone")
            if let layer = glide.element?.renderObject as? ScrollLayer { layer.dropGlide() }
            finishGlideStream()
            return false
        }
        let t = glideTime
        if glide.issued, layer.glideTrack == nil {
            if LoomGlideTrace.enabled, let view { LoomGlideTrace.log("stop reason=dropped-by-residual-freeze model=\(LoomGlideTrace.f(e.scrollOffset.y)) shown=\(LoomGlideTrace.f(view.glideShown(e).shown))") }
            finishGlideStream()
            return false
        }
        let maxY = e.maxScrollOffset
        let moved = e.scrollOffset.y - glide.lastModel
        rebaseGlide(e, layer, by: moved)
        if glide.releaseAfterImpact {
            stopGlide(touching: false, reason: "edge-moved-during-impact")
            return true
        }
        if let until = glide.projectedUntil, layer.glideTrack != nil, t + LoomLayerScrolling.projectionInterval * glide.reachFraction / 2 >= until {
            glide.issued = false
            glide.reason = "lookahead"
        }
        if glide.reachFraction < 1, layer.glideTrack != nil {
            glide.reachFraction = min(1, glide.reachFraction + LoomLayerScrolling.glideRampStep)
            glide.issued = false
            glide.reason = "ramp"
        }
        guard let plan = glide.plan else {
            finishGlideStream()
            return false
        }
        lastInput = LoomHostClock.now
        if t >= plan.finish {
            glide.based = false
            LoomGlideTrace.log("finish rest=\(LoomGlideTrace.f(plan.rest)) model=\(LoomGlideTrace.f(e.scrollOffset.y))")
            layer.dropGlide()
            glide.issued = false
            _ = setGlideModel(e, plan.rest, maxY: maxY)
            glide.lastModel = e.scrollOffset.y
            glide.plan = nil
            finishGlideStream()
            return true
        }
        let y = plan.offset(at: t)
        if glide.based { layer.glideLead = y - glide.base }
        updateLookahead(layer, plan, at: t, model: y)
        glide.settingModel = true
        let inner = setGlideModel(e, y, maxY: maxY, prepare: !glide.based)
        glide.settingModel = false
        rebaseGlide(e, layer, by: inner)
        glide.lastModel = e.scrollOffset.y
        guard let current = glide.plan else { return true }
        if !glide.issued || layer.glideTrack == nil {
            issueGlide(current, on: e, layer, at: min(t, glide.now?() ?? LoomHostClock.now))
        }
        layer.holdGlidePins(model: e.scrollOffset.y)
        if LoomGlideTrace.enabled, let view {
            let o = view.glideShown(e)
            let readAt = LoomHostClock.now
            let frameOffset = layer.glideTrack.map {
                $0.offset(at: layer.content.convertTime(t, from: nil)) + $0.position - layer.content.position.y
            } ?? o.model
            LoomGlideTrace.log("tick t=\(String(format: "%.4f", t - LoomTraceClock.origin)) readAt=\(String(format: "%.4f", readAt - LoomTraceClock.origin)) frameOffset=\(LoomGlideTrace.f(frameOffset)) model=\(LoomGlideTrace.f(o.model)) shown=\(LoomGlideTrace.f(o.shown)) track=\(LoomGlideTrace.f(o.track)) lead=\(LoomGlideTrace.f(o.lead)) v=\(LoomGlideTrace.f(current.speed(at: t))) end=\(LoomGlideTrace.f(current.rest)) reach=\(LoomGlideTrace.f(layer.glideReach)) content=\(LoomGlideTrace.f(e.contentSize.height)) \(view.glideRowStats(e, shown: frameOffset))")
        }
        return true
    }

    private func issueGlide(_ plan: LoomGlidePlan, on e: Element, _ layer: ScrollLayer, at time: TimeInterval) {
        let horizon = time + LoomLayerScrolling.projectionInterval * glide.reachFraction
        glide.projectedUntil = glide.projectsLazyRows && plan.finish > horizon && abs(plan.offset(at: horizon) - plan.rest) > 0.5 ? horizon : nil
        let join = min(max(time, plan.anchorTime), glide.projectedUntil ?? plan.finish)
        let old = layer.glideTrack
        let start = old == nil ? time : max(time, join)
        let sampled = plan.samples(from: start, until: glide.projectedUntil)
        var times = sampled.times.map { layer.content.convertTime($0, from: nil) }
        var offsets = sampled.offsets
        if let old, start > time, let end = times.first {
            let begin = layer.content.convertTime(time, from: nil)
            let prefix = [begin] + old.times.filter { $0 > begin && $0 < end }
            times = prefix + times
            offsets = prefix.map { old.offset(at: $0) + old.position - layer.content.position.y } + offsets
        }
        glide.base = e.scrollOffset.y - layer.glideLead
        glide.based = true
        layer.issueGlide(LoomGlideTrack(times: times, offsets: offsets, position: layer.content.position.y), screenRate: view?.screenRate ?? 60)
        if LoomGlideTrace.enabled, let view {
            LoomGlideTrace.log("issue reason=\(glide.reason) oldEnd=\(glide.issuedEnd.map { LoomGlideTrace.f($0) } ?? "-") newEnd=\(LoomGlideTrace.f(plan.rest)) shown=\(LoomGlideTrace.f(view.glideShown(e).shown)) model=\(LoomGlideTrace.f(e.scrollOffset.y)) position=\(LoomGlideTrace.f(layer.content.position.y)) samples=\(times.count) span=\(String(format: "%.3f", (times.last ?? 0) - (times.first ?? 0)))")
        }
        glide.issued = true
        glide.issuedEnd = plan.rest
        glide.noteIssue()
    }

    private func updateLookahead(_ layer: ScrollLayer, _ plan: LoomGlidePlan, at t: TimeInterval, model y: CGFloat) {
        let interval = LoomLayerScrolling.projectionInterval * glide.reachFraction
        let travel = abs(plan.offset(at: t + interval) - y)
        let reach = min(max(travel, plan.speed(at: t) * interval), abs(plan.rest - y))
        layer.glideReach = reach > 1 ? reach * (plan.rest >= y ? 1 : -1) : 0
        let now = min(t, glide.now?() ?? LoomHostClock.now)
        layer.glideBehind = plan.offset(at: now) - y
    }

    func rebaseGlide(_ e: Element, _ layer: ScrollLayer, by delta: CGFloat? = nil) {
        guard glide.owned, glide.element === e, !glide.settingModel else { return }
        let moved = delta ?? (e.scrollOffset.y - glide.lastModel)
        let maxY = e.maxScrollOffset
        guard abs(moved) > 0.000001 || maxY != glide.lastMaxY else { return }
        glide.base += moved
        glide.lastModel = e.scrollOffset.y
        glide.lastMaxY = maxY
        glide.noteShift(moved)
        guard let plan = glide.plan else { return }
        let shifted = plan.translated(by: moved, maxY: maxY)
        glide.plan = shifted
        if layer.glideTrack != nil {
            layer.glideTrack?.translation += moved
            layer.glideTrack?.position -= moved
            let now = glide.now?() ?? LoomHostClock.now
            let bounceMoved = (shifted.bounceTime == nil) != (plan.bounceTime == nil) || abs((shifted.bounceTime ?? 0) - (plan.bounceTime ?? 0)) > 1e-9
            if bounceMoved || abs(shifted.rest - (plan.rest + moved)) > 0.001 {
                if plan.isBouncing(at: now) {
                    glide.releaseAfterImpact = true
                } else if let hit = shifted.bounceTime, hit < (plan.bounceTime ?? .infinity) {
                    glide.reason = "edge"
                    issueGlide(shifted, on: e, layer, at: now)
                } else {
                    glide.reason = "edge"
                    glide.issued = false
                }
            } else if !glide.projectsLazyRows, moved != moved.rounded(), !plan.isBouncing(at: now) {
                glide.reason = "rebase"
                glide.issued = false
            }
        }
    }

    private func setGlideModel(_ e: Element, _ y: CGFloat, maxY: CGFloat, prepare: Bool = false) -> CGFloat {
        let clamped = min(max(0, y), maxY)
        var inner: CGFloat = 0
        if y == clamped {
            if prepare || e.scrollOffset.y != y || e.overscrollY != 0 {
                e.scrollOffset.y = y
                place(e, y, force: true)
                inner = e.scrollOffset.y - y
            }
        } else {
            place(e, y)
        }
        (e.renderObject as? ScrollLayer)?.flashIndicator()
        return inner
    }

    func stopGlide(touching: Bool, at sampleTime: TimeInterval? = nil, reason: @autoclosure () -> String = "") {
        guard glide.owned else { return }
        if LoomGlideTrace.enabled, let e = glide.element, let view {
            let o = view.glideShown(e)
            LoomGlideTrace.log("stop reason=\(reason()) touching=\(touching) at=\(LoomGlideTrace.f(glide.plan?.offset(at: glideTime) ?? e.scrollOffset.y)) model=\(LoomGlideTrace.f(o.model)) shown=\(LoomGlideTrace.f(o.shown))")
        }
        let element = glide.element
        let shift = (element?.scrollOffset.y ?? 0) - glide.lastModel
        glide.release()
        guard let e = element, e.rendered, let layer = e.renderObject as? ScrollLayer else { return }
        let s = state(e)
        let now = sampleTime ?? glide.now?() ?? LoomHostClock.now
        let y = layer.glideTrack?.offset(at: layer.content.convertTime(now, from: nil)) ?? e.scrollOffset.y
        let maxY = e.maxScrollOffset
        LoomFrameCommit.frame(bracket: true) {
            layer.dropGlide()
            _ = setGlideModel(e, y + shift, maxY: maxY)
        }
        latched = nil
        endLive(s, e)
        if e.overscrollY != 0, !touching, !startPhysicsGlide(e, velocity: 0) {
            place(e, min(max(0, e.scrollOffset.y), e.maxScrollOffset), force: true)
        }
        view?.resumeDirectPlayback()
    }

    private func finishGlideStream() {
        LoomGlideTrace.log("stream.end model=\(glide.element.map { LoomGlideTrace.f($0.scrollOffset.y) } ?? "-")")
        guard let e = glide.element else {
            glide.release()
            return
        }
        let s = state(e)
        glide.release()
        latched = nil
        endLive(s, e)
        view?.resumeDirectPlayback()
    }

    func resetGlide(_ e: Element) {
        guard glide.element === e else { return }
        stopGlide(touching: true, reason: "programmatic-scroll")
    }
}

extension LoomView {
    @_spi(LoomBench) public func setGlideReplayClock(_ clock: (() -> TimeInterval)?) {
        layerScrollMotion.glide.now = clock
    }

    @_spi(LoomBench) public func stepGlideReplay(_ interval: TimeInterval) {
        layerScrollMotion.tick(interval)
    }

    public static var glideActive: Bool { LoomTraceClock.glideActive }
    public static var glideAnimationKey: String { LoomLayerScrolling.glideKey }

    public func glidePath(of e: Element) -> LoomGlidePath? {
        guard let layer = e.renderObject as? ScrollLayer else { return nil }
        if let track = layer.glideTrack, !track.times.isEmpty {
            let base = track.position - layer.glideLead
            return LoomGlidePath(times: track.times, offsets: track.times.map { track.offset(at: $0) + base }, content: layer.content)
        }
        guard let blend = layer.trackingBlend, layer.content.convertTime(LoomHostClock.now, from: nil) < blend.end else { return nil }
        return LoomGlidePath(times: [blend.begin, blend.end], offsets: [-layer.glideLead - blend.from, -layer.glideLead], content: layer.content)
    }
    @_spi(LoomBench) public func glidePlanProbe(_ e: Element) -> LoomGlidePlanProbe? {
        guard let glide = layerScroll?.glide, glide.owned, glide.element === e, let plan = glide.plan else { return nil }
        return LoomGlidePlanProbe(plan: plan, shifted: glide.shifted)
    }

    public var glideIssues: Int { layerScroll?.glide.issues ?? 0 }
    public var glideShifted: CGFloat { layerScroll?.glide.shifted ?? 0 }
}

extension LoomView {
    func glideShown(_ e: Element) -> (model: CGFloat, shown: CGFloat, track: CGFloat, lead: CGFloat) {
        guard let layer = e.renderObject as? ScrollLayer else { return (e.scrollOffset.y, e.scrollOffset.y, e.scrollOffset.y, 0) }
        let shown = -(layer.content.presentation()?.position.y ?? layer.content.position.y)
        return (e.scrollOffset.y, shown, e.scrollOffset.y + layer.residualOffsetY(), layer.glideLead)
    }

    func glideRowStats(_ scroll: Element, shown: CGFloat) -> String {
        var rows = 0, unrealized = 0, noLayer = 0, unpaintedFlatRows = 0
        for fe in runtime.lazyForEaches {
            guard let (s, top) = verticalListTop(fe), s === scroll, fe.rowOffsets.count == fe.rowCount, fe.rowHeightList.count == fe.rowCount else { continue }
            let lo = shown - top, hi = lo + scroll.frame.height
            let offsets = fe.rowOffsets, heights = fe.rowHeightList
            var a = 0, b = offsets.count
            while a < b {
                let m = (a + b) / 2
                if offsets[m] + heights[m] <= lo { a = m + 1 } else { b = m }
            }
            var i = a
            while i < offsets.count, offsets[i] < hi {
                rows += 1
                if let slots = fe.lazyRows, i < slots.count, let row = slots[i] {
                    let layers = Renderer.topLayers(row).filter { $0.superlayer != nil && !$0.isHidden }
                    if layers.isEmpty { noLayer += 1 } else if !layers.contains(where: { $0.hasRowContent }) { unpaintedFlatRows += 1 }
                } else {
                    unrealized += 1
                }
                i += 1
            }
        }
        return "rows=\(rows) unrealized=\(unrealized) nolayer=\(noLayer) unpainted=\(unpaintedFlatRows) empty=\(rows == unrealized + noLayer + unpaintedFlatRows ? 1 : 0)"
    }

    func traceGlideShift(_ s: Element, _ d: CGFloat, source: @autoclosure () -> String) {
        guard LoomGlideTrace.enabled, d != 0, let l = s.renderObject as? ScrollLayer, l.glideTrack != nil else { return }
        let o = glideShown(s)
        LoomGlideTrace.log("shift source=\(source()) d=\(LoomGlideTrace.f(d)) model=\(LoomGlideTrace.f(o.model)) shown=\(LoomGlideTrace.f(o.shown)) lead=\(LoomGlideTrace.f(o.lead)) content=\(LoomGlideTrace.f(s.contentSize.height))")
    }

    func traceGlideUpdate(_ phase: @autoclosure () -> String) {
        guard LoomGlideTrace.enabled, let m = layerScroll, m.glide.owned, let e = m.glide.element, let layer = e.renderObject as? ScrollLayer else { return }
        let o = glideShown(e)
        LoomGlideTrace.log("update.\(phase()) model=\(LoomGlideTrace.f(o.model)) shown=\(LoomGlideTrace.f(o.shown)) track=\(LoomGlideTrace.f(o.track)) lead=\(LoomGlideTrace.f(o.lead)) position=\(LoomGlideTrace.f(layer.content.position.y)) content=\(LoomGlideTrace.f(e.contentSize.height)) maxY=\(LoomGlideTrace.f(e.maxScrollOffset)) residuals=\(layer.hasResiduals) navigation=\(layer.activeNavigation != nil)")
    }
}

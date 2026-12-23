import AppKit
import LoomCore

public protocol LoomHostedLayer: AnyObject {
    var layer: CALayer { get }
    func update(_ element: Element, size: CGSize, scale: CGFloat, space: CGColorSpace, theme: LoomTheme)
    func hosted(in view: NSView?)
    var playsMedia: Bool { get }
    var playbackVisibleAncestorID: String? { get }
    var playsInBackgroundWindow: Bool { get }
    func setPlayable(_ playable: Bool)
}

public extension LoomHostedLayer {
    func hosted(in view: NSView?) {}
    var playsMedia: Bool { false }
    var playbackVisibleAncestorID: String? { nil }
    var playsInBackgroundWindow: Bool { false }
    func setPlayable(_ playable: Bool) {}
}

public protocol LoomHostedPlaybackLayer: LoomHostedLayer {
    var onPlaybackEvent: ((Value) -> Void)? { get set }
}

public protocol LoomHostedHitShape: LoomHostedLayer {
    func takesPointer(at point: CGPoint) -> Bool
}

extension LoomView {
    @inline(__always) static func inHitShape(_ e: Element, _ p: CGPoint) -> Bool {
        if e.kind == .media, let shape = (e.renderObject as? LoomLayer)?.hosted as? LoomHostedHitShape {
            return shape.takesPointer(at: p)
        }
        return !e.style.roundHit || inHitCircle(e.frame.size, p)
    }
}

public protocol LoomHostedMotionLayer: LoomHostedLayer {
    func resize(to size: CGSize, curve: LoomCurve?)
    func setShown(_ shown: Bool)
}

public extension LoomHostedMotionLayer {
    func setShown(_ shown: Bool) {}
}

public enum LoomLayerProperty: String {
    case position, bounds, transform, sublayerTransform, opacity, contents, backgroundColor
    case cornerRadius, borderWidth, borderColor, shadowOpacity, shadowRadius, shadowOffset, shadowColor, shadowPath
}

public extension LoomCurve {
    static func update(_ layer: CALayer, properties: [LoomLayerProperty], curve: LoomCurve?, changes: () -> Void) {
        update([(layer, properties)], curve: curve, changes: changes)
    }

    internal static func update(_ layers: [(CALayer, [LoomLayerProperty])], curve: LoomCurve?, changes: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let curve, curve.duration > 0, curve.duration.isFinite else {
            changes()
            for (layer, properties) in layers {
                for property in properties { layer.removeAnimation(forKey: property.rawValue) }
            }
            return
        }
        var values: [(CALayer, String, NSObject?, NSObject?)] = []
        for (layer, properties) in layers {
            let shown = layer.presentation() ?? layer
            for property in properties {
                let key = property.rawValue
                let model = layer.value(forKey: key) as? NSObject
                values.append((layer, key, model, shown === layer ? model : shown.value(forKey: key) as? NSObject))
            }
        }
        changes()
        for (layer, key, model, from) in values {
            let to = layer.value(forKey: key) as? NSObject
            guard model != to else { continue }
            guard from != to else {
                layer.removeAnimation(forKey: key)
                continue
            }
            layer.add(curve.animation(keyPath: key, from: from, to: to), forKey: key)
        }
    }

    static func place(_ layer: CALayer, in frame: CGRect, curve: LoomCurve?) {
        update(layer, properties: [.position, .bounds], curve: curve) { layer.frame = frame }
    }
}

public typealias LoomHostedLayerFactory = (_ element: Element) -> LoomHostedLayer?
public typealias LoomHostedLayerFilter = (_ element: Element) -> Bool

final class NativePlayback {
    weak var control: LoomNativePlaybackControl?
    weak var element: Element?
    var playing = false
    var visibleSince: CFTimeInterval = 0

    init(_ control: LoomNativePlaybackControl) {
        self.control = control
    }
}

extension Renderer {
    func hostMedia(_ e: Element, _ l: LoomLayer) {
        let key = e.style.image
        if l.hostedKey != key, l.hosted is LoomHostedPlaybackLayer, let old = l.hostedKey,
           let previous = LoomMediaSource(old), let next = LoomMediaSource(key), previous.identity == next.identity {
            l.hostedKey = key
        }
        if l.hostedKey != key {
            stopHosted(l)
            if let old = l.hosted?.layer, old.superlayer === l {
                if l.surface?.sampling.isEmpty == false { LoomSurfaceValues.applySampling("", to: old) }
                old.removeFromSuperlayer()
            }
            l.hosted = offersHostedLayer(e) ? hostedLayers?(e) : nil
            l.hostedKey = key
            if let h = l.hosted {
                l.insertSublayer(h.layer, at: 0)
                if let sampling = l.surface?.sampling, !sampling.isEmpty { LoomSurfaceValues.applySampling(sampling, to: h.layer) }
                h.hosted(in: mediaOwnerView)
                if h is LoomHostedMotionLayer { motionHosts.add(l) }
                if let player = h as? LoomHostedPlaybackLayer {
                    player.onPlaybackEvent = { [weak self, weak l] event in
                        guard let self, let element = l?.owner else { return }
                        self.onMediaPlaybackEvent?(element, event)
                    }
                }
                if h.playsMedia {
                    if h.playsInBackgroundWindow { playsInBackgroundWindow = true }
                    if let ancestorID = h.playbackVisibleAncestorID {
                        var ancestor = e.parent
                        while let candidate = ancestor, candidate.style.id != ancestorID {
                            ancestor = candidate.parent
                        }
                        l.hostedPlaybackAncestor = ancestor
                        viewportPlaybackHosts.add(l)
                    } else {
                        l.hostedGeneration = -1
                        addPlayingHost(l)
                    }
                    inlineMediaAdded()
                }
            }
        }
        guard let h = l.hosted else {
            dataHostedLayers.remove(l)
            return
        }
        if LoomMediaSource(key)?.isData == true { dataHostedLayers.add(l) } else { dataHostedLayers.remove(l) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let motion = h as? LoomHostedMotionLayer {
            let size = l.bounds.size
            if l.hostedSize != size {
                let curve = l.hostedSize == nil || !l.animating ? nil : l.curve.flatMap { $0.duration > 0 ? $0 : nil }
                l.hostedSize = size
                motion.resize(to: size, curve: curve)
            }
        } else if h.layer.frame != l.bounds {
            h.layer.frame = l.bounds
        }
        h.update(e, size: l.bounds.size, scale: scale, space: space, theme: theme)
        CATransaction.commit()
        if h is LoomHostedMotionLayer { showHosted(l, hostsShown) }
    }

    var hostsShown: Bool {
        if hostView is LoomView { return (hostView as? LoomView)?.showsHostedLayers ?? false }
        return layerHostShown
    }

    func updateHostedVisibility() {
        guard motionHosts.count > 0 else { return }
        let shown = hostsShown
        for l in motionHosts.allObjects { showHosted(l, shown) }
    }

    private func showHosted(_ l: LoomLayer, _ shown: Bool) {
        guard let motion = l.hosted as? LoomHostedMotionLayer, l.hostedShown != shown else { return }
        l.hostedShown = shown
        motion.setShown(shown)
    }

    func reloadHostedMedia(dataID: String) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for l in dataHostedLayers.allObjects {
            guard let h = l.hosted, let e = l.owner, e.kind == .media, LoomMediaSource(e.style.image)?.dataID == dataID else { continue }
            h.update(e, size: l.bounds.size, scale: scale, space: space, theme: theme)
        }
        CATransaction.commit()
    }

    func rehostMedia(under root: CALayer) {
        let view = mediaOwnerView
        var stack: [CALayer] = [root]
        while let layer = stack.popLast() {
            if let l = layer as? LoomLayer, let h = l.hosted, h.layer.superlayer === l { h.hosted(in: view) }
            if let text = layer as? TextLayer { text.rehostEmoji(in: view) }
            if let sublayers = layer.sublayers { stack.append(contentsOf: sublayers) }
        }
    }

    func unhost(_ l: LoomLayer) {
        stopHosted(l)
        if let old = l.hosted?.layer, old.superlayer === l {
            if l.surface?.sampling.isEmpty == false { LoomSurfaceValues.applySampling("", to: old) }
            old.removeFromSuperlayer()
        }
        l.hosted = nil
        l.hostedKey = nil
        dataHostedLayers.remove(l)
    }

    private func stopHosted(_ l: LoomLayer) {
        if let motion = l.hosted as? LoomHostedMotionLayer {
            motionHosts.remove(l)
            l.hostedSize = nil
            if l.hostedShown {
                l.hostedShown = false
                if motion.layer.superlayer === l { motion.setShown(false) }
            }
        }
        removePlayingHost(l)
        guard let h = l.hosted, h.playsMedia else { return }
        activeHosts.remove(l)
        viewportPlaybackHosts.remove(l)
        l.hostedPlaybackAncestor = nil
        if l.hostedPlaying {
            l.hostedPlaying = false
            if h.layer.superlayer === l { h.setPlayable(false) }
        }
    }

    var hostsLeaveTheirTree: Bool { !raised.isEmpty || !lowered.isEmpty || !presentations.isEmpty }

    func noteHostGeometry(_ e: Element, _ l: LoomLayer, fresh: Bool) {
        if !hostsLeaveTheirTree, e.children.isEmpty || (fresh && !e.children.contains { $0.rendered }) {
            l.hostedGeneration = -1
        } else {
            LoomLayer.geometryGeneration &+= 1
        }
    }

    func updateHostedPlayback(visible: CGRect?) {
        var scrollOrigins: [ObjectIdentifier: CGPoint?] = [:]
        let dwell = visible == nil ? 0 : hostedStartDwell
        let now = dwell > 0 ? hostedStartClock() : 0
        var budget = dwell > 0 ? hostedStartBudget : Int.max
        let scansIdle = visible != nil && scansIdleHosts(dwell: dwell, waiting: activeHosts.count < playingHosts.count)
        let previousVisible = lastHostedPlaybackVisible
        let geometryStable = lastHostedPlaybackGeneration == LoomLayer.geometryGeneration && lastHostedPlaybackBackground == backgroundPlayback
        for l in scansIdle ? playingHosts : activeHosts.allObjects {
            guard let h = l.hosted, h.playsMedia else {
                removePlayingHost(l)
                activeHosts.remove(l)
                continue
            }
            var playable = false
            var leaves = false
            if backgroundPlayback, !h.playsInBackgroundWindow {
                playable = false
            } else if visible != nil, let target = playbackPresentation(for: l) {
                playable = Self.attachedScrollContent(l, to: target) != nil
            } else if let visible {
                if l.hostedGeneration != LoomLayer.geometryGeneration {
                    l.hostedGeneration = LoomLayer.geometryGeneration
                    l.hostedScrollContent = nil
                    l.hostedScrollID = nil
                    if let content = Renderer.attachedScrollContent(l, to: root) {
                        if content === root {
                            l.hostedRect = l.convert(l.bounds, to: root)
                        } else {
                            l.hostedRect = l.convert(l.bounds, to: content)
                            l.hostedScrollContent = content
                            l.hostedScrollID = ObjectIdentifier(content)
                        }
                    } else {
                        l.hostedRect = raisedFrame(l, frame: l.bounds) ?? .null
                    }
                }
                if Renderer.skipsStableHostedPlayback, dwell == 0, geometryStable, let previousVisible, previousVisible.size == visible.size,
                   l.hostedGeneration == LoomLayer.geometryGeneration, !l.hostedRect.isNull,
                   hostedPlaybackUnchanged(l, visible: visible, previous: previousVisible, scrollOrigins: &scrollOrigins) {
                    hostedPlaybackSkips &+= 1
                    continue
                }
                var rect = l.hostedRect
                if let id = l.hostedScrollID, !rect.isNull {
                    if let origin = hostedScrollOrigin(l, id: id, scrollOrigins: &scrollOrigins) {
                        rect = rect.offsetBy(dx: origin.x, dy: origin.y)
                    } else {
                        rect = l.hostedScrollContent?.convert(rect, to: root) ?? .null
                    }
                }
                hostedPlaybackChecks &+= 1
                let area = hostedPlaybackArea(visible, playing: l.hostedPlaying && dwell == 0)
                playable = !rect.isNull && rect.intersects(area)
                if playable, dwell > 0, !l.hostedPlaying { leaves = leavesBeforeFirstFrame(rect, visible: visible) }
            }
            if !playable { l.hostedVisibleSince = 0 }
            guard playable != l.hostedPlaying else { continue }
            if playable && dwell > 0 {
                guard startsHosted(after: &l.hostedVisibleSince, now: now, dwell: dwell, leaves: leaves, budget: &budget) else { continue }
            }
            l.hostedPlaying = playable
            if playable { activeHosts.add(l) } else { activeHosts.remove(l) }
            h.setPlayable(playable)
        }
        lastHostedPlaybackVisible = visible
        lastHostedPlaybackGeneration = LoomLayer.geometryGeneration
        lastHostedPlaybackBackground = backgroundPlayback
    }

    func scansIdleHosts(dwell: CFTimeInterval, waiting: Bool) -> Bool {
        guard dwell > 0 else { return true }
        hostedStartScans &+= 1
        if hostedStartBudget > 0, hostedStartScans % Renderer.idleHostScanInterval == 0 { return true }
        if waiting { heldHostedStarts = true }
        return false
    }

    func startsHosted(after visibleSince: inout CFTimeInterval, now: CFTimeInterval, dwell: CFTimeInterval, leaves: Bool, budget: inout Int) -> Bool {
        if visibleSince == 0 { visibleSince = now }
        guard now - visibleSince >= dwell, budget > 0, !leaves else {
            heldHostedStarts = true
            return false
        }
        budget -= 1
        return true
    }

    func hostedPlaybackArea(_ visible: CGRect, playing: Bool) -> CGRect {
        playing ? visible.insetBy(dx: -visible.width * 0.5, dy: -max(200, visible.height * 0.5)) : visible
    }

    private func hostedScrollOrigin(_ l: LoomLayer, id: ObjectIdentifier, scrollOrigins: inout [ObjectIdentifier: CGPoint?]) -> CGPoint? {
        if let cached = scrollOrigins[id] { return cached }
        guard let content = l.hostedScrollContent else {
            scrollOrigins[id] = .some(nil)
            return nil
        }
        let zero = content.convert(CGPoint.zero, to: root)
        let unit = content.convert(CGPoint(x: 1, y: 1), to: root)
        let origin = abs(unit.x - zero.x - 1) < 0.0001 && abs(unit.y - zero.y - 1) < 0.0001 ? zero : nil
        scrollOrigins[id] = .some(origin)
        return origin
    }

    private func hostedPlaybackUnchanged(_ l: LoomLayer, visible: CGRect, previous: CGRect, scrollOrigins: inout [ObjectIdentifier: CGPoint?]) -> Bool {
        var oldVisible = previous
        var newVisible = visible
        if let id = l.hostedScrollID {
            guard let origin = hostedScrollOrigin(l, id: id, scrollOrigins: &scrollOrigins) else { return false }
            oldVisible = previous.offsetBy(dx: -origin.x, dy: -origin.y)
            newVisible = visible.offsetBy(dx: -origin.x, dy: -origin.y)
        }
        let rect = l.hostedRect
        if l.hostedPlaying {
            return hostedPlaybackContains(hostedPlaybackArea(oldVisible, playing: true), rect)
                && hostedPlaybackContains(hostedPlaybackArea(newVisible, playing: true), rect)
        }
        return !rect.intersects(oldVisible) && !rect.intersects(newVisible)
    }

    private func hostedPlaybackContains(_ area: CGRect, _ rect: CGRect) -> Bool {
        rect.minX >= area.minX && rect.minY >= area.minY && rect.maxX <= area.maxX && rect.maxY <= area.maxY
    }

    static let idleHostScanInterval = 3

    func updateViewportHostedPlayback(visible: CGRect?) {
        guard let view = hostView as? LoomView else { return }
        for l in viewportPlaybackHosts.allObjects {
            guard let h = l.hosted else {
                viewportPlaybackHosts.remove(l)
                continue
            }
            let playable = visible.map { viewport in
                if let target = playbackPresentation(for: l) {
                    return Self.attachedScrollContent(l, to: target) != nil
                }
                guard let anchor = l.hostedPlaybackAncestor, Self.attachedScrollContent(l, to: root) != nil else { return false }
                return Self.viewportIntersectsElement(anchor, visible: viewport, view: view)
            } ?? false
            if playable || l.hostedPlaying {
                l.hostedPlaying = playable
                h.setPlayable(playable)
            }
        }
    }

    private func playbackPresentation(for layer: LoomLayer) -> CALayer? {
        guard !presentations.isEmpty, let element = layer.owner, let host = presentationHost(for: element),
              let window = (hostView as? NSView)?.window, host.window === window else { return nil }
        return host.layer
    }

    private static func viewportIntersectsElement(_ target: Element, visible: CGRect, view: LoomView) -> Bool {
        guard !target.style.hidden else { return false }
        var visible = visible
        var ancestor = target.layoutParent
        while let parent = ancestor {
            if parent.style.hidden { return false }
            if parent.kind.isScroll {
                visible = visible.intersection(view.rect(of: parent))
                if visible.isEmpty { return false }
            }
            ancestor = parent.layoutParent
        }
        return !view.rect(of: target).intersection(visible).isEmpty
    }

    private static func attachedScrollContent(_ l: CALayer, to root: CALayer) -> CALayer? {
        var content: CALayer?
        var current: CALayer? = l
        while let layer = current {
            if layer === root { return content ?? root }
            if layer.isHidden { return nil }
            let parent = layer.superlayer
            if content == nil, ScrollLayer.holding(layer) != nil { content = layer }
            current = parent
        }
        return nil
    }

}

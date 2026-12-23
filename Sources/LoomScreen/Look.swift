import Foundation
import LoomCore

public final class Look {
    enum Surface {
        case none
        case plain(Ink?, border: Double, Ink)
        case custom(Custom)

        func mixed(_ o: Surface, _ t: Double) -> Surface? {
            guard case let .plain(ink, border, line) = self, case let .plain(newInk, newBorder, newLine) = o, ink != newInk || border != newBorder || line != newLine else { return nil }
            let fill = newInk.flatMap { new in ink.map { $0.mixed(new, t) } } ?? newInk
            return .plain(fill, border: border + (newBorder - border) * t, line.mixed(newLine, t))
        }
    }

    struct Mover {
        let place: Int
        let element: Element
        let look: Look
        let origin: Affine
    }

    public struct Ghost {
        let element: Element
        let look: Look
        let life: Int
        var frame: CGRect
        let slide: Slide?
        var opacity: Track
        var scale: Track?

        var isOver: Bool { look.life != life }
    }

    private(set) var stamp: UInt32
    private(set) var generation: Int
    private(set) var hidden = false
    private(set) var skipped = false
    private(set) var raised = false
    private(set) var draws = false
    private(set) var clips = false
    private(set) var stance = Stance()
    public private(set) var padding = Insets()
    private(set) var surface = Surface.none
    private var rounded = false
    private var hasOwnCorners = false
    private var corners: (size: CGSize, radii: Radii)?
    private var settled: (stamp: UInt32, size: CGSize, text: AnyObject?)?

    private(set) var life = 0
    private(set) var isHost = false
    weak var owner: Look?
    var drift: Track?
    var holdsCurves = false
    var placed: CGRect?
    var motion: Motion?
    var ghosts: [Ghost] = []
    var run: ScreenRun?
    var movers: [Mover] = []
    var isFresh = false
    var holdsScroll: Bool?
    var visited = 0
    var players: [(look: Look, area: CGRect)]?
    public var media: [Look] = []
    public var content: AnyObject?
    private(set) var playback: Playback?

    init(_ e: Element, _ content: ScreenContent, _ generation: Int) {
        stamp = e.styleStamp
        self.generation = generation
        read(e, content)
        playback = e.style.keyframes.map { Playback($0, begin: Motion.waiting) }
    }

    func refresh(_ e: Element, _ content: ScreenContent, _ generation: Int) {
        stamp = e.styleStamp
        self.generation = generation
        isFresh = false
        corners = nil
        read(e, content)
        let frames = e.style.keyframes
        if frames != playback?.frames { playback = frames.map { Playback($0, begin: Motion.waiting) } }
    }

    var isWaiting: Bool { motion != nil || playback?.begin == Motion.waiting || drift != nil || !ghosts.isEmpty }

    func start(at time: Double) {
        motion?.start(at: time)
        if drift?.begin == Motion.waiting { drift?.begin = time }
        if playback?.begin == Motion.waiting { playback?.begin = time }
        for i in ghosts.indices where ghosts[i].opacity.begin == Motion.waiting {
            ghosts[i].opacity.begin = time
            ghosts[i].scale?.begin = time
        }
    }

    private func read(_ e: Element, _ content: ScreenContent) {
        let s = e.style, scrolls = e.kind.isScroll
        isHost = e.ownsLayer
        hidden = s.hidden
        skipped = s.hidden || s.maskContent
        raised = s.zIndex != 0
        draws = Self.draws(e.kind)
        clips = (s.clip || scrolls || s.backdrop != .null) && s.shadow == 0 && s.pathData.isEmpty
        let pose = Pose(scaleX: Double(s.scale * s.scaleX), scaleY: Double(s.scale * s.scaleY), degrees: Double(s.rotation), x: Double(s.offsetX), y: Double(s.offsetY))
        stance = Stance(pose: pose, opacity: Double(s.opacity), corner: Double(s.cornerRadius))
        padding = s.padding
        surface = Self.surface(e, content)
        hasOwnCorners = s.corners != .null
        rounded = s.cornerRadius != 0 || hasOwnCorners
    }

    public func expire() { isFresh = false }

    func renew() {
        life += 1
        placed = nil
        motion = nil
        drift = nil
        content = nil
        settled = nil
        playback = playback.map { Playback($0.frames, begin: Motion.waiting) }
        isFresh = false
        holdsScroll = nil
        ghosts.removeAll()
        movers.removeAll(keepingCapacity: true)
        media.removeAll(keepingCapacity: true)
        players = nil
    }

    func settle(_ e: Element) -> Bool {
        defer { settled = (e.styleStamp, e.frame.size, e.textLayout) }
        guard let settled else { return true }
        return settled.stamp != e.styleStamp || settled.size != e.frame.size || settled.text !== e.textLayout
    }

    func stance(at time: Double) -> Stance {
        guard let change = motion?.change else { return stance }
        return change.from.mixed(stance, change.curve.progress(at: time - change.begin))
    }

    func surface(at time: Double) -> Surface {
        guard let change = motion?.change, let from = change.surface else { return surface }
        return from.mixed(surface, change.curve.progress(at: time - change.begin)) ?? surface
    }

    func sample(at time: Double) -> (pose: Pose, opacity: Double?)? {
        guard let playback else { return nil }
        return playback.sample(at: time)
    }

    private static func draws(_ kind: NodeKind) -> Bool {
        switch kind {
        case .vstack, .hstack, .zstack, .spacer, .button, .scroll, .hscroll, .list, .hlist, .grid, .wrap, .fits, .rect, .circle, .conditional, .forEach, .group, .bind: return false
        default: return true
        }
    }

    private static func surface(_ e: Element, _ content: ScreenContent) -> Surface {
        let s = e.style
        guard s.shadow <= 0, s.shadowStyle == .null, s.pathData.isEmpty, s.gradient == .null, s.backdrop == .null,
              s.borderSides == .null, s.mask == .null, s.pressColor == nil, s.hoverColor == nil else { return .custom(Custom(e, content)) }
        let ink: Ink?
        switch e.kind {
        case .circle, .rect: ink = content.ink(s.background ?? s.foreground)
        case .divider, .slider, .progress, .toggle, .segments, .stepSlider: ink = nil
        default: ink = content.ink(s.background)
        }
        let border = Double(s.borderWidth)
        if ink == nil || ink?.a == 0, border <= 0 { return .none }
        return .plain(ink, border: border, border > 0 ? content.ink(s.borderColor, "separator") : .clear)
    }

    var redraws: Bool {
        guard let motion else { return false }
        return motion.slide?.resizes == true && showsSize || motion.change.map { $0.surface != nil || $0.from.corner != stance.corner } == true
    }

    var showsSize: Bool {
        if case .none = surface { return draws || clips }
        return true
    }

    func radii(_ e: Element, _ size: CGSize, at time: Double) -> Radii {
        if e.kind == .circle { return Radii(Double(min(size.width, size.height) / 2)) }
        if let change = motion?.change, change.from.corner != stance.corner, !hasOwnCorners { return Radii(stance(at: time).corner).clamped(size) }
        guard rounded else { return Radii() }
        if let corners, corners.size == size { return corners.radii }
        let radii = Radii(e.style, size)
        corners = (size, radii)
        return radii
    }
}

struct Custom {
    let ink: Ink?
    let border: Double
    let line: Ink
    let shadow: ScreenShadow?
    let sides: Insets?
    let blur: ScreenBlur?
    let isWallpaper: Bool
    private let stops: [(at: Double, ink: Ink)]
    private let angle: Double

    init(_ e: Element, _ content: ScreenContent) {
        let s = e.style
        var inks: [Ink] = [], degrees = 90.0, wallpaper = false
        if case let .record(g) = s.gradient {
            wallpaper = g["type"]?.asString == "wallpaper"
            degrees = g["angle"]?.asDouble ?? 90
            if !wallpaper { inks = (g["colors"]?.asList ?? []).map { content.ink(ColorRef($0), "clear") } }
        }
        isWallpaper = wallpaper
        blur = s.backdrop == .null ? nil : ScreenBlur(s.backdrop)
        angle = degrees * .pi / 180
        stops = inks.enumerated().map { (Double($0.offset) / Double(max(1, inks.count - 1)), $0.element) }
        ink = inks.isEmpty ? content.ink(e.kind == .circle || e.kind == .rect ? s.background ?? s.foreground : s.background) : nil
        if case let .record(fields) = s.borderSides {
            func side(_ name: String) -> CGFloat { CGFloat(max(0, fields[name]?.asDouble ?? 0)) }
            sides = Insets(top: side("top"), leading: side("leading"), bottom: side("bottom"), trailing: side("trailing"))
        } else {
            sides = nil
        }
        border = sides == nil ? Double(s.borderWidth) : 0
        line = border > 0 || sides != nil ? content.ink(s.borderColor, "separator") : .clear
        if case let .record(r) = s.shadowStyle {
            let radius = r["radius"]?.asDouble ?? 6
            let tint = content.ink(r["color"].flatMap { ColorRef($0) }, "black").faded(r["opacity"]?.asDouble ?? 0.18)
            shadow = ScreenShadow(x: r["x"]?.asDouble ?? 0, y: r["y"]?.asDouble ?? radius / 3, blur: radius, ink: tint)
        } else {
            shadow = s.shadow > 0 ? ScreenShadow(x: 0, y: Double(s.shadow) / 3, blur: Double(s.shadow), ink: Ink(0, 0, 0, 0.18)) : nil
        }
    }

    func gradient(_ bounds: CGRect) -> Gradient? {
        guard stops.count > 1 else { return nil }
        let w = Double(bounds.width), h = Double(bounds.height)
        return Gradient(stops: stops, from: CGPoint(x: (0.5 - cos(angle) / 2) * w, y: (0.5 - sin(angle) / 2) * h), to: CGPoint(x: (0.5 + cos(angle) / 2) * w, y: (0.5 + sin(angle) / 2) * h))
    }
}

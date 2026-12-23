import Foundation
import LoomCore
import LoomCoreAnimation

struct Track {
    let from: Double
    let to: Double
    let curve: LoomCurve
    var begin: Double

    func ends(by time: Double) -> Bool { curve.ends(from: begin, by: time) }
    func value(at time: Double) -> Double { from + (to - from) * curve.progress(at: time - begin) }
}

struct Slide {
    let from: CGRect
    let curve: LoomCurve
    var begin: Double

    init?(_ shown: CGRect, to rest: CGRect, _ curve: LoomCurve, begin: Double) {
        from = CGRect(x: shown.minX - rest.minX, y: shown.minY - rest.minY, width: shown.width - rest.width, height: shown.height - rest.height)
        guard max(abs(from.origin.x), abs(from.origin.y), abs(from.size.width), abs(from.size.height)) > 0.01 else { return nil }
        self.curve = curve
        self.begin = begin
    }

    var resizes: Bool { from.size != .zero }

    func frame(_ rest: CGRect, at time: Double) -> CGRect {
        let left = CGFloat(1 - curve.progress(at: time - begin))
        return CGRect(x: rest.minX + from.origin.x * left, y: rest.minY + from.origin.y * left,
                      width: max(0, rest.width + from.size.width * left), height: max(0, rest.height + from.size.height * left))
    }
}

struct Pose: Equatable {
    var scaleX = 1.0
    var scaleY = 1.0
    var degrees = 0.0
    var x = 0.0
    var y = 0.0

    var isRest: Bool { self == Pose() }

    func mixed(_ o: Pose, _ t: Double) -> Pose {
        Pose(scaleX: scaleX + (o.scaleX - scaleX) * t, scaleY: scaleY + (o.scaleY - scaleY) * t,
             degrees: degrees + (o.degrees - degrees) * t, x: x + (o.x - x) * t, y: y + (o.y - y) * t)
    }

    func affine(_ size: CGSize) -> Affine {
        let w = Double(size.width) / 2, h = Double(size.height) / 2
        return Affine.translation(-w, -h).then(.rotation(degrees * .pi / 180)).then(.scale(scaleX, scaleY)).then(.translation(w + x, h + y))
    }
}

struct Stance: Equatable {
    var pose = Pose()
    var opacity = 1.0
    var corner = 0.0

    func mixed(_ o: Stance, _ t: Double) -> Stance {
        Stance(pose: pose.mixed(o.pose, t), opacity: opacity + (o.opacity - opacity) * t, corner: corner + (o.corner - corner) * t)
    }
}

struct Change {
    let from: Stance
    let surface: Look.Surface?
    let curve: LoomCurve
    var begin: Double
}

struct Playback {
    let frames: LoomKeyframes
    var begin: Double
    private let tracks: [(name: String, track: LoomKeyframeTrack)]

    static let names: Set<String> = ["opacity", "scale", "scaleX", "scaleY", "rotation", "x", "y"]

    init(_ frames: LoomKeyframes, begin: Double) {
        self.frames = frames
        self.begin = frames.globalPhase ? 0 : begin
        tracks = frames.values.map { ($0.key, LoomKeyframeTrack($0.value, in: frames, named: $0.key)) }
    }

    func sample(at time: Double) -> (pose: Pose, opacity: Double?)? {
        guard let progress = LoomKeyframeClock(frames, start: begin).progress(at: time) else { return nil }
        var pose = Pose(), opacity: Double?
        for (name, track) in tracks {
            let value = track.value(at: progress)
            switch name {
            case "opacity": opacity = value
            case "scale": (pose.scaleX, pose.scaleY) = (pose.scaleX * value, pose.scaleY * value)
            case "scaleX": pose.scaleX *= value
            case "scaleY": pose.scaleY *= value
            case "rotation": pose.degrees = value
            case "x": pose.x = value
            case "y": pose.y = value
            default: break
            }
        }
        return (pose, opacity)
    }
}

struct Motion {
    static let waiting = Double.infinity

    var slide: Slide?
    var opacity: Track?
    var scale: Track?
    var change: Change?

    var isEmpty: Bool { slide == nil && opacity == nil && scale == nil && change == nil }

    mutating func start(at time: Double) {
        if slide?.begin == Self.waiting { slide?.begin = time }
        if opacity?.begin == Self.waiting { opacity?.begin = time }
        if scale?.begin == Self.waiting { scale?.begin = time }
        if change?.begin == Self.waiting { change?.begin = time }
    }

    mutating func drop(endedBy time: Double) {
        if let slide, slide.curve.ends(from: slide.begin, by: time) { self.slide = nil }
        if opacity?.ends(by: time) == true { opacity = nil }
        if scale?.ends(by: time) == true { scale = nil }
        if let change, change.curve.ends(from: change.begin, by: time) { self.change = nil }
    }
}

extension LoomCurve {
    static let pop = LoomCurve(kind: .spring(mass: 1, stiffness: 100, damping: 14), duration: settling(mass: 1, stiffness: 100, damping: 14), delay: 0)

    static func timed(_ name: String, _ duration: Double) -> LoomCurve { LoomCurve(kind: .timing(name), duration: duration, delay: 0) }

    func ends(from begin: Double, by time: Double) -> Bool { time >= begin + delay + duration }
}

import Foundation
import LoomCore

public struct ScreenShadow: Equatable {
    public var x: Double
    public var y: Double
    public var blur: Double
    public var ink: Ink
}

public struct ScreenBlur: Equatable {
    public let radius: Double
    public let saturation: Double
    public let brightness: Double

    init?(_ value: Value) {
        var (radius, saturation, brightness) = (value.asDouble ?? 20, 1.0, 0.0)
        if case let .record(fields) = value {
            for (name, field) in fields {
                guard let number = field.asDouble else { return nil }
                switch name {
                case "blur", "value": radius = number
                case "saturation": saturation = number
                case "brightness": brightness = number
                default: return nil
                }
            }
        }
        (self.radius, self.saturation, self.brightness) = (max(0, radius), saturation, brightness)
    }
}

open class ScreenRun {
    public init() {}
}

public protocol ScreenSink: AnyObject {
    var place: Int { get }
    func makeRun() -> ScreenRun
    func holds(_ run: ScreenRun) -> Bool
    func record(_ run: ScreenRun, _ body: () -> Void)
    func reuse(_ run: ScreenRun)
    func move(_ run: ScreenRun, at place: Int, to t: Affine)
    func quad(_ rect: CGRect, _ radii: Radii, _ fill: Ink?, border: Double, _ line: Ink, shadow: ScreenShadow?)
    func gradient(_ rect: CGRect, _ radii: Radii, from: CGPoint, to: CGPoint, stops: [(at: Double, ink: Ink)], opacity: Double)
    func backdrop(_ rect: CGRect, _ radii: Radii, _ blur: ScreenBlur, tint: Ink?)
    func pushClip(_ rect: CGRect, _ radii: Radii)
    func popClip()
    func pushTransform(_ t: Affine)
    func popTransform()
    func pushOpacity(_ value: Double)
    func popOpacity()
}

public protocol ScreenContent: AnyObject {
    func ink(_ ref: ColorRef?, _ fallback: String) -> Ink
    func ink(_ ref: ColorRef?) -> Ink?
    func draw(_ e: Element, _ look: Look, in rect: CGRect, radii: Radii, canvas: Canvas, painter: Painter)
    func wallpaper(_ e: Element, in rect: CGRect, opacity: Double)
    func prepare(_ e: Element, _ look: Look)
    func prepareScroll(_ e: Element)
    func retire(_ look: Look)
    func appears(_ e: Element) -> Bool
    func refresh(_ media: Look, in run: ScreenRun) -> Bool
    func scrollOffset(_ e: Element) -> CGPoint
    func playbackOffset(_ e: Element) -> CGPoint
}

import LoomCore

public struct Ink: Hashable {
    public var r, g, b, a: Double

    public init(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    public init(rgb: UInt32, _ alpha: Double = 1) {
        self.init(Double(rgb >> 16 & 0xff) / 255, Double(rgb >> 8 & 0xff) / 255, Double(rgb & 0xff) / 255, alpha)
    }

    public init(rgba: UInt32) { self.init(rgb: rgba >> 8, Double(rgba & 0xff) / 255) }

    public static let clear = Ink(0, 0, 0, 0)

    public var packed: UInt32 {
        func byte(_ v: Double) -> UInt32 { UInt32((max(0, min(1, v)) * 255).rounded()) }
        return byte(r) << 24 | byte(g) << 16 | byte(b) << 8 | byte(a)
    }

    public func faded(_ k: Double) -> Ink { Ink(r, g, b, a * k) }
    public func opaque(_ alpha: Double) -> Ink { Ink(r, g, b, alpha) }

    public func mixed(_ o: Ink, _ t: Double) -> Ink { Ink(r + (o.r - r) * t, g + (o.g - g) * t, b + (o.b - b) * t, a + (o.a - a) * t) }

    public var hsb: (h: Double, s: Double, b: Double) {
        let c = LoomHSBColor(red: r, green: g, blue: b)
        return (c.hue, c.saturation, c.brightness)
    }

    public init(h: Double, s: Double, v: Double, a: Double) {
        let c = LoomHSBColor(hue: h, saturation: s, brightness: v).rgb
        self.init(c.red, c.green, c.blue, a)
    }

    private init(_ c: [Double]) { self.init(c[0], c[1], c[2], c[3]) }
    private var components: [Double] { [r, g, b, a] }

    public func shaded(_ k: Double) -> Ink { Ink(ColorRef.scaledBrightness(components, k)) }
    public func mixedPremultiplied(_ o: Ink, _ t: Double) -> Ink { Ink(ColorRef.mixedComponents(components, o.components, t)) }
    public func mixedHSB(_ o: Ink, _ t: Double) -> Ink { Ink(ColorRef.mixedHSBComponents(components, o.components, t)) }
}

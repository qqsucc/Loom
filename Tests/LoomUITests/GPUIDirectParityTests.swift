#if DEBUG && os(macOS)
import AppKit
import XCTest
@testable import LoomCompiler
@testable import LoomCore
@testable import LoomUI

final class GPUIDirectParityTests: XCTestCase {
    private final class Shown {
        static let size = CGSize(width: 240, height: 200)
        static let scale: CGFloat = 2
        let view: LoomView
        private let window: NSWindow
        private let mirror = GPUIMirror()
        private(set) var readUntil = 0.0

        init(_ source: String, _ state: [String: Value], theme: LoomTheme, isDirect: Bool) throws {
            let isOn = GPUIDirectScreen.isOn
            GPUIDirectScreen.isOn = isDirect
            defer { GPUIDirectScreen.isOn = isOn }
            let bounds = CGRect(origin: .zero, size: Self.size)
            view = LoomView(document: try LoomCompiler.compile(source), theme: theme, initialState: state, frame: bounds, trust: .app, rendersInitially: false)
            window = NSWindow(contentRect: bounds.offsetBy(dx: -9000, dy: -9000), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            window.orderFrontRegardless()
            update()
        }

        func update() {
            view.updateNow()
            CATransaction.flush()
        }

        var animationStart: Double {
            func starts(_ layer: CALayer) -> [Double] {
                let own = (layer.animationKeys() ?? []).compactMap { layer.animation(forKey: $0)?.beginTime }.filter { $0 > 0 }
                return own + (layer.sublayers ?? []).flatMap(starts)
            }
            return view.layer.map(starts)?.max() ?? CACurrentMediaTime()
        }

        func close() {
            window.contentView = nil
            window.close()
        }

        func picture(at time: Double) throws -> [UInt8] {
            let frame: GPUIMirrorFrame
            if let direct = view.direct {
                direct.reset()
                frame = try XCTUnwrap(direct.frame(size: Self.size, scale: Self.scale, time: time))
            } else {
                mirror.reset()
                frame = mirror.frame(root: try XCTUnwrap(view.layer), size: Self.size, scale: Self.scale, time: time)
            }
            readUntil = CACurrentMediaTime()
            let request: [Any] = ["render", Int(Self.size.width * Self.scale), Int(Self.size.height * Self.scale), Double(Self.scale), frame.data]
            return [UInt8](try XCTUnwrap(LoomGPUIRenderer.call(request) as? Data))
        }
    }

    private func share(_ a: [UInt8], _ b: [UInt8]) -> Double {
        XCTAssertEqual(a.count, b.count)
        var different = 0
        for pixel in stride(from: 0, to: min(a.count, b.count), by: 4) where (0..<4).contains(where: { abs(Int(a[pixel + $0]) - Int(b[pixel + $0])) > 24 }) { different += 1 }
        return Double(different) / Double(a.count / 4)
    }

    private func compare(_ source: String, _ state: [String: Value] = [:], then changes: [[String: Value]] = [], animation: Double = 0.3, at moments: [Double] = [0.05, 0.12, 0.17, 1.1],
                         themes: [LoomTheme] = [.light], allowed: Double = 0.004, line: UInt = #line) throws {
        guard LoomGPUIRenderer.shared != nil else { throw XCTSkip("set LOOM_GPUI_BUNDLE to the bundle built by Devkit/gpui/build.sh") }
        for theme in themes {
            var mirrored: [[UInt8]] = [], direct: [[[UInt8]]] = [], read: [[ClosedRange<Double>]] = []
            for isDirect in [false, true] {
                let shown = try Shown(source, state, theme: theme, isDirect: isDirect)
                defer { shown.close() }
                XCTAssertEqual(shown.view.direct != nil, isDirect, line: line)
                let first = try shown.picture(at: CACurrentMediaTime())
                if isDirect { direct.append([first]) } else { mirrored.append(first) }
                for (step, change) in changes.enumerated() {
                    for (name, value) in change { shown.view.runtime.set(name, value, animation: animation) }
                    shown.update()
                    let start = isDirect ? CACurrentMediaTime() : shown.animationStart
                    _ = try shown.picture(at: start)
                    if isDirect {
                        for range in read[step] {
                            direct.append(try [range.lowerBound, (range.lowerBound + range.upperBound) / 2, range.upperBound].map { try shown.picture(at: start + $0) })
                        }
                        continue
                    }
                    read.append(try moments.map { moment in
                        RunLoop.main.run(until: Date(timeIntervalSinceNow: max(0, start + moment - CACurrentMediaTime())))
                        CATransaction.flush()
                        let now = CACurrentMediaTime()
                        mirrored.append(try shown.picture(at: now))
                        return now - start...max(now, shown.readUntil) - start
                    })
                }
                XCTAssertEqual(shown.view.direct != nil, isDirect, line: line)
            }
            XCTAssertEqual(mirrored.count, direct.count, line: line)
            for (index, pair) in zip(mirrored, direct).enumerated() {
                let share = pair.1.map { share(pair.0, $0) }.min() ?? 1
                XCTAssertLessThanOrEqual(share, allowed, "\(theme.isDark ? "night" : "day"), picture \(index)", line: line)
            }
        }
    }

    private func columns(_ motions: [String]) -> String {
        let columns = motions.map { motion in
            """
            VStack(spacing: 6, alignment: .leading) {
            for i in items key i {
            ZStack { Rect().fill(i % 2 == 0 ? .accent : .green); Text("\\(i)") }.frame(width: wide ? 34 : 24, height: 26).background(.surface).cornerRadius(wide ? 13 : 2).clip()\(motion)
            }
            }.frame(width: 38)
            """
        }
        return "state items = []\nstate wide = false\nHStack(spacing: 2) {\n\(columns.joined(separator: "\n"))\n}.fillWidth().fillHeight().background(.background)"
    }

    private func items(_ ids: [Int]) -> [String: Value] { ["items": .list(ids.map { .int($0) })] }

    func testEntrancesAndExits() throws {
        let motions = ["", ".transition(.fade)", ".transition(.pop)", ".transition(\"grow@0.5|shrink@0.5\")", ".transition(\"none\")", ".transition(\"fade|none\").animation(0.2)"]
        try compare(columns(motions), items([1, 2, 3]), then: [items([1, 2, 3, 4]), items([1, 2])], allowed: 0.006)
    }

    func testMovesFollowTheirOwnCurve() throws {
        let motions = ["", ".animation(.snappy)", ".animation(.bouncy)", ".animation(0.2)", ".animation(\"easeIn\")"]
        try compare(columns(motions), items([1, 2, 3]), then: [["wide": .bool(true)], items([3, 1, 2])])
    }

    func testColorsAnimate() throws {
        let source = """
        state on = false
        HStack(spacing: 20) {
        Rect().fill(on ? .accent : .green).frame(width: 40, height: 40)
        ZStack { Text("A") }.frame(width: 40, height: 40).background(on ? .surface : .accent).border(on ? .green : .separator, width: on ? 4 : 1)
        }.fillWidth().fillHeight()
        """
        try compare(source, then: [["on": .bool(true)]], themes: [.light, .dark])
    }

    func testPosesAnimate() throws {
        let source = """
        state big = false
        ZStack { Rect().fill(.accent).frame(width: 60, height: 40).scale(big ? 1.5 : 1).rotation(big ? 40 : 0).offset(x: big ? 20 : 0, y: 0).opacity(big ? 0.5 : 1).animation(.bouncy) }.fillWidth().fillHeight()
        """
        try compare(source, then: [["big": .bool(true)], ["big": .bool(false)]], animation: 0)
    }

    func testKeyframes() throws {
        let source = """
        state count = 0
        HStack(spacing: 20) {
        Rect().fill(.accent).frame(width: 40, height: 40).keyframes(scale: [1, 1.5, 0.9, 1], rotation: [0, -14, 10, 0], duration: 0.45, restart: count)
        Text("\\(count)").frame(width: 40, height: 40).background(.green).keyframes(opacity: [1, 0.2, 1], x: [0, 20, 0], duration: 0.6, restart: count)
        }.fillWidth().fillHeight()
        """
        try compare(source, then: [["count": .int(1)]], animation: 0)
    }

    func testRepeatingKeyframesShareTheGlobalPhase() throws {
        guard LoomGPUIRenderer.shared != nil else { throw XCTSkip("set LOOM_GPUI_BUNDLE to the bundle built by Devkit/gpui/build.sh") }
        let source = """
        HStack(spacing: 6) {
        for i in range(0, 3) { Circle().fill(.accent).frame(width: 40, height: 40).keyframes(opacity: [0.3, 1, 0.3], scale: [0.8, 1.1, 0.8], duration: 0.9, repeat: true, phase: "global", offset: i * 0.15) }
        }.fillWidth().fillHeight()
        """
        let mirrored = try Shown(source, [:], theme: .light, isDirect: false), direct = try Shown(source, [:], theme: .light, isDirect: true)
        defer {
            mirrored.close()
            direct.close()
        }
        for _ in 0..<4 {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
            CATransaction.flush()
            let time = CACurrentMediaTime()
            XCTAssertLessThanOrEqual(share(try mirrored.picture(at: time), try direct.picture(at: time)), 0.004)
        }
    }

    func testBlurBehindABar() throws {
        let source = """
        ZStack(alignment: .bottom) {
        VStack(spacing: 0) { for i in range(0, 10) { Rect().fill(i % 2 == 0 ? .accent : .background).frame(height: 20).fillWidth() } }.fillWidth().fillHeight()
        HStack { Text("3 selected") }.padding(h: 18).frame(height: 48).fillWidth().backdrop(blur: 24, saturation: 1.8).cornerRadius(24).margin(12)
        }
        """
        try compare(source, themes: [.light, .dark], allowed: 0)
    }

    func testRowsAddedBelowSlideInAndRowsAddedAboveMoveNothing() throws {
        let source = """
        state items = []
        ScrollView(anchor: .bottom) {
        List(spacing: 0) { for i in items key i { HStack { Text("Row \\(i)") }.padding(h: 12).frame(height: 40).fillWidth().background(i % 2 == 0 ? .surface : .background) } }
        }.fillWidth().fillHeight()
        """
        try compare(source, items(Array(5..<30)), then: [items(Array(5..<32))])
        let shown = try Shown(source, items(Array(10..<30)), theme: .light, isDirect: true), before = try shown.picture(at: CACurrentMediaTime())
        defer { shown.close() }
        shown.view.runtime.set("items", .list((5..<30).map { .int($0) }), animation: 0.3)
        shown.update()
        let start = CACurrentMediaTime()
        for moment in [0, 0.05, 0.12, 0.17, 1.1] { XCTAssertLessThanOrEqual(share(before, try shown.picture(at: start + moment)), 0.004) }
    }

    func testAnUncoveredElementReturnsTheWindowToTheMirror() throws {
        let source = """
        state extra = false
        VStack { Text("Title"); for i in range(0, 3) { Rect().fill(.accent).frame(width: 80, height: 20) }; if extra { Divider(); Button("More") {} } }.fillWidth().fillHeight().background(.background)
        """
        let direct = try Shown(source, [:], theme: .light, isDirect: true), mirrored = try Shown(source, [:], theme: .light, isDirect: false)
        defer {
            direct.close()
            mirrored.close()
        }
        XCTAssertNotNil(direct.view.direct)
        XCTAssertEqual(direct.view.metrics.liveLayers, 0)
        for shown in [direct, mirrored] {
            shown.view.runtime.set("extra", .bool(true))
            shown.update()
        }
        XCTAssertNil(direct.view.direct)
        XCTAssertEqual(direct.view.metrics.liveLayers, mirrored.view.metrics.liveLayers)
        guard LoomGPUIRenderer.shared != nil else { return }
        let time = CACurrentMediaTime() + 5
        XCTAssertEqual(share(try direct.picture(at: time), try mirrored.picture(at: time)), 0)
    }

    func testAViewInsideAnotherOneKeepsItsLayers() throws {
        let isOn = GPUIDirectScreen.isOn
        GPUIDirectScreen.isOn = true
        defer { GPUIDirectScreen.isOn = isOn }
        let view = LoomView(document: try LoomCompiler.compile("Text(\"Hello\")"), theme: .light, frame: CGRect(x: 0, y: 0, width: 80, height: 40), rendersInitially: false)
        let window = NSWindow(contentRect: CGRect(x: -9000, y: -9000, width: 100, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(view)
        view.updateNow()
        XCTAssertNil(view.direct)
        XCTAssertGreaterThan(view.metrics.liveLayers, 0)
        window.close()
    }
}
#endif

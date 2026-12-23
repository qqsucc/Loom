#if DEBUG && os(macOS)
import AppKit
import XCTest
@testable import LoomCompiler
@testable import LoomCore
@testable @_spi(LoomBench) import LoomUI

final class GPUIDirectPlaybackTests: XCTestCase {
    private final class Player: LoomHostedLayer {
        let layer = CALayer()
        let name: String
        private let stage: Stage

        init(_ name: String, _ stage: Stage) {
            self.name = name
            self.stage = stage
        }

        var playsMedia: Bool { true }
        func update(_ element: Element, size: CGSize, scale: CGFloat, space: CGColorSpace, theme: LoomTheme) {}
        func setPlayable(_ playable: Bool) { if playable { stage.playing.insert(name) } else { stage.playing.remove(name) } }
    }

    private final class Stage {
        let view: LoomView
        var playing: Set<String> = []
        private let window: NSWindow
        private let driver: LoomBenchDriver
        private var now = 1000.0
        static let source = """
        state items = []
        VStack(spacing: 0) {
        ScrollView {
        LazyGrid(columns: 4, spacing: 8, cellHeight: 60) {
        for it in items key it {
        if it % 21 == 0 { HStack { Text("Set") }.frame(height: 30).fillWidth().background(.background).section().sticky() }
        else { ZStack { Media("sticker:\\(it)").frame(width: 40, height: 40) }.fillWidth().fillHeight() }
        }
        }
        }.grow().id("grid")
        }
        """

        init(isDirect: Bool) throws {
            let document = try LoomCompiler.compile(Self.source)
            let bounds = CGRect(x: 0, y: 0, width: 300, height: 400)
            let isOn = GPUIDirectScreen.isOn
            GPUIDirectScreen.isOn = isDirect
            defer { GPUIDirectScreen.isOn = isOn }
            view = LoomView(document: document, theme: .light, initialState: ["items": .list((0..<900).map { .int($0) })], frame: bounds, rendersInitially: false)
            window = NSWindow(contentRect: bounds.offsetBy(dx: -9000, dy: -9000), styleMask: [.borderless], backing: .buffered, defer: false)
            driver = LoomBenchDriver(view: view, framesPerSecond: 120, from: now)
            window.isReleasedWhenClosed = false
            view.hostedLayers = { [unowned self] in Player($0.style.image, self) }
            view.renderer.hostedStartClock = { [unowned self] in now }
            window.contentView = view
            window.orderFrontRegardless()
            view.setGlideReplayClock { [unowned self] in now }
            view.updateNow()
        }

        func close() {
            view.runtime.set("items", .list([]))
            view.updateNow()
            let deadline = Date().addingTimeInterval(2)
            while Date() < deadline, view.frameClock?.subscriberCount != 0 {
                now += 1.0 / 120
                driver.advance(to: now)
                view.updateNow()
                RunLoop.current.run(until: Date().addingTimeInterval(1.0 / 120))
            }
            view.setGlideReplayClock(nil)
            window.contentView = nil
            window.close()
        }

        func step(_ frame: Int) throws {
            now += 1.0 / 120
            if frame < 11 {
                let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: frame == 10 ? 0 : -60, wheel2: 0, wheel3: 0))
                event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                event.setIntegerValueField(.scrollWheelEventScrollPhase, value: frame == 0 ? 1 : frame == 10 ? 4 : 2)
                event.timestamp = CGEventTimestamp(now * 1e9)
                view.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: event)), at: CGPoint(x: 150, y: 200))
            }
            driver.advance(to: now)
            view.updateNow()
            CATransaction.flush()
            RunLoop.current.run(mode: .default, before: Date())
        }

        var shownPlaying: Set<String> {
            var shown: Set<String> = []
            func visit(_ e: Element, _ y: CGFloat) {
                let top = y + (e.kind.isTransparent ? 0 : e.frame.minY)
                if e.kind == .media, top < 400, top + e.frame.height > 0 { shown.insert(e.style.image) }
                for child in e.children { visit(child, e.kind.isScroll ? top - e.scrollOffset.y : top) }
            }
            visit(view.runtime.root, 0)
            return shown.intersection(playing)
        }

        var offset: CGFloat { view.firstScroll()?.scrollOffset.y ?? -1 }
    }

    func testTheSameStickersPlayAsOnCoreAnimationThroughAFling() throws {
        let before = (LoomFrameClock.assumeVisible, LoomGPUIHost.driven)
        LoomFrameClock.assumeVisible = true
        defer { (LoomFrameClock.assumeVisible, LoomGPUIHost.driven) = before }
        let layers = try Stage(isDirect: false), direct = try Stage(isDirect: true)
        defer {
            layers.close()
            direct.close()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertFalse(LoomFrameCommit.defers)
        }
        var rested = false
        for frame in 0..<480 {
            try layers.step(frame)
            try direct.step(frame)
            XCTAssertEqual(layers.offset, direct.offset)
            XCTAssertEqual(layers.shownPlaying, direct.shownPlaying, "frame \(frame)")
            if frame < 11 { XCTAssertEqual(layers.playing, direct.playing, "frame \(frame)") }
            rested = rested || layers.playing.isEmpty
        }
        XCTAssertTrue(rested)
        XCTAssertGreaterThan(layers.offset, 1000)
        let end = Date().addingTimeInterval(3)
        while Date() < end, layers.playing.isEmpty || direct.playing.isEmpty { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        XCTAssertFalse(layers.playing.isEmpty)
        XCTAssertEqual(layers.playing, direct.playing)
    }
}
#endif

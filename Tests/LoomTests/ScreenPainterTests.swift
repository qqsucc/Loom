import LoomScreen
import XCTest
@testable import LoomCompiler
@testable import LoomCore

final class ScreenPainterTests: XCTestCase {
    private final class Board: ScreenSink, ScreenContent {
        enum Mark: Equatable {
            case quad([Double], [Double], Ink?, Double, Ink)
            case gradient([Double], Double)
            case clip([Double])
            case transform([Double])
            case opacity(Double)
            case text(String, [Double], Double)
            case end
        }

        final class Run: ScreenRun {
            var marks: [Mark] = []
            var frame = 0
        }

        private var pieces: [(marks: [Mark], run: Run?)] = [([], nil)]
        private var recording: Run?
        private var frame = 0
        private(set) var records = 0
        private(set) var retired = 0

        var marks: [Mark] { pieces.flatMap { $0.marks + ($0.run?.marks ?? []) } }

        func begin() {
            frame += 1
            records = 0
            pieces = [([], nil)]
        }

        private func add(_ mark: Mark) {
            if let recording { recording.marks.append(mark) } else { pieces[pieces.count - 1].marks.append(mark) }
        }

        private func list(_ r: CGRect) -> [Double] { [r.minX, r.minY, r.width, r.height].map { (Double($0) * 1000).rounded() / 1000 } }
        private func list(_ t: Affine) -> [Double] { [t.a, t.b, t.c, t.d, t.tx, t.ty].map { ($0 * 1000).rounded() / 1000 } }

        var place: Int { recording?.marks.count ?? pieces[pieces.count - 1].marks.count }
        func makeRun() -> ScreenRun { Run() }
        func holds(_ run: ScreenRun) -> Bool { (run as? Run)?.frame == frame - 1 }

        func record(_ run: ScreenRun, _ body: () -> Void) {
            guard let run = run as? Run else { return }
            records += 1
            run.marks = []
            recording = run
            body()
            recording = nil
            reuse(run)
        }

        func reuse(_ run: ScreenRun) {
            guard let run = run as? Run else { return }
            run.frame = frame
            pieces[pieces.count - 1].run = run
            pieces.append(([], nil))
        }

        func move(_ run: ScreenRun, at place: Int, to t: Affine) { (run as? Run)?.marks[place] = .transform(list(t)) }
        func quad(_ rect: CGRect, _ radii: Radii, _ fill: Ink?, border: Double, _ line: Ink, shadow: ScreenShadow?) {
            add(.quad(list(rect), [radii.tl, radii.tr, radii.br, radii.bl], fill, border, line))
        }
        func gradient(_ rect: CGRect, _ radii: Radii, from: CGPoint, to: CGPoint, stops: [(at: Double, ink: Ink)], opacity: Double) { add(.gradient(list(rect), opacity)) }
        func backdrop(_ rect: CGRect, _ radii: Radii, _ blur: ScreenBlur, tint: Ink?) { add(.quad(list(rect), [radii.tl, radii.tr, radii.br, radii.bl], tint, blur.radius, .clear)) }
        func pushClip(_ rect: CGRect, _ radii: Radii) { add(.clip(list(rect))) }
        func popClip() { add(.end) }
        func pushTransform(_ t: Affine) { add(.transform(list(t))) }
        func popTransform() { add(.end) }
        func pushOpacity(_ value: Double) { add(.opacity(value)) }
        func popOpacity() { add(.end) }

        func ink(_ ref: ColorRef?, _ fallback: String) -> Ink { ink(ref) ?? Ink(rgb: UInt32(fallback.utf8.reduce(7) { $0 * 31 % 0xffffff + Int($1) })) }
        func ink(_ ref: ColorRef?) -> Ink? { ref.map { Ink(rgb: UInt32("\($0)".utf8.reduce(7) { $0 * 31 % 0xffffff + Int($1) })) } }
        func draw(_ e: Element, _ look: Look, in rect: CGRect, radii: Radii, canvas: Canvas, painter: Painter) {
            if e.kind == .media {
                painter.currentUnit?.media.append(look)
                look.content = look.content ?? NSObject()
            }
            add(.text(e.style.text + e.style.image, list(canvas.t.area(rect).rect), canvas.alpha))
        }
        func wallpaper(_ e: Element, in rect: CGRect, opacity: Double) {}
        func prepare(_ e: Element, _ look: Look) {}
        func prepareScroll(_ e: Element) {}
        func retire(_ look: Look) {
            look.content = nil
            retired += 1
        }
        func appears(_ e: Element) -> Bool { true }
        func refresh(_ media: Look, in run: ScreenRun) -> Bool { true }
        func scrollOffset(_ e: Element) -> CGPoint { e.scrollOffset }
        func playbackOffset(_ e: Element) -> CGPoint { CGPoint(x: e.scrollOffset.x, y: e.scrollOffset.y - 10) }
    }

    private final class Screen {
        let runtime: LoomRuntime
        let engine = LayoutEngine(measurer: RelayoutFuzzTests.Measurer())
        let board = Board()
        lazy var painter = Painter(sink: board, content: board)
        let size = CGSize(width: 200, height: 300)
        private var time = 0.0

        init(_ source: String) throws { runtime = LoomRuntime(document: try LoomCompiler.compile(source)) }

        func update(animation: Double = 0) {
            let removed = runtime.flush().removed
            engine.layout(runtime.root, in: size)
            painter.update(runtime.root, lists: runtime.lazyForEaches, near: CGRect(origin: .zero, size: size), removed: removed, animation: animation)
        }

        @discardableResult
        func paint(after seconds: Double = 1) -> [Board.Mark] {
            time += seconds
            board.begin()
            painter.paint(runtime.root, size: size, background: .clear, time: time)
            return board.marks
        }

        func scroll(to y: CGFloat) {
            func visit(_ e: Element) {
                if e.kind.isScroll { e.scrollOffset.y = y }
                e.children.forEach(visit)
            }
            visit(runtime.root)
        }

        func freshMarks() -> [Board.Mark] {
            var kept: [(Element, AnyObject?)] = []
            func visit(_ e: Element) {
                kept.append((e, e.renderObject))
                e.renderObject = nil
                e.children.forEach(visit)
            }
            visit(runtime.root)
            let fresh = Board()
            fresh.begin()
            Painter(sink: fresh, content: fresh).paint(runtime.root, size: size, background: .clear, time: time, atRest: true)
            for (e, object) in kept { e.renderObject = object }
            return fresh.marks
        }
    }

    private static let list = """
    state items = []
    state on = false
    Scroll {
    VStack(spacing: 0) {
    for r in items key r.id {
    ZStack {
    Rect().fill(on ? .accent : .surface)
    VStack {
    Text(r.label)
    if r.pad > 0 { Media("sticker:1").frame(width: 20, height: 20) }
    }.padding(r.pad).opacity(on ? 0.5 : 1)
    }.cornerRadius(r.pad)
    }
    }
    }
    """

    private func screen() throws -> Screen { try Screen(Self.list) }

    func testARetainedPictureEqualsAFullRepaintAfterRandomEdits() throws {
        for seed in UInt64(1)...12 {
            var generator = ListDiffFuzzTests.Generator(state: seed &* 0x9e37_79b9_7f4a_7c15 &+ 1)
            let screen = try screen()
            var items: [Value] = []
            for step in 0..<40 {
                items = ListDiffFuzzTests.edit(items, &generator)
                screen.runtime.set("items", .list(items))
                if generator.next(4) == 0 { screen.runtime.set("on", .bool(generator.next(2) == 0)) }
                screen.scroll(to: CGFloat(generator.next(200)))
                screen.update(animation: generator.next(3) == 0 ? 0.2 : 0)
                screen.paint(after: 0)
                XCTAssertEqual(screen.paint(), screen.freshMarks(), "seed \(seed), step \(step)")
            }
        }
    }

    func testScrollingRecordsNothingAgain() throws {
        let screen = try screen()
        screen.runtime.set("items", .list((0..<4).map { .record(["id": .int($0), "label": .string("row \($0)"), "pad": .int(8)]) }))
        screen.update()
        screen.paint()
        XCTAssertGreaterThan(screen.board.records, 0)
        for y in 1...10 {
            screen.scroll(to: CGFloat(y))
            XCTAssertEqual(screen.paint(), screen.freshMarks())
            XCTAssertEqual(screen.board.records, 0)
        }
    }

    func testAChangedRowIsTheOnlyOneRecorded() throws {
        let screen = try screen()
        func items(_ label: String) -> Value { .list((0..<4).map { .record(["id": .int($0), "label": .string($0 == 2 ? label : "row"), "pad": .int(0)]) }) }
        screen.runtime.set("items", items("row"))
        screen.update()
        screen.paint()
        screen.runtime.set("items", items("new"))
        screen.update()
        XCTAssertEqual(screen.paint(), screen.freshMarks())
        XCTAssertEqual(screen.board.records, 1)
    }

    func testAnAnimatedMoveStartsAtTheOldPlaceAndEndsAtTheNewOne() throws {
        let screen = try screen()
        func items(_ order: [Int]) -> Value { .list(order.map { .record(["id": .int($0), "label": .string("row \($0)"), "pad": .int(0)]) }) }
        screen.runtime.set("items", items([0, 1, 2]))
        screen.update()
        let before = screen.paint()
        screen.runtime.set("items", items([2, 1, 0]))
        screen.update(animation: 0.2)
        let start = screen.paint(after: 0)
        func height(_ label: String, _ marks: [Board.Mark]) -> Double? {
            var shifts: [Double] = []
            for mark in marks {
                switch mark {
                case let .transform(t): shifts.append(t[5])
                case .clip, .opacity: shifts.append(0)
                case .end: shifts.removeLast()
                case let .text(text, rect, _) where text == label: return shifts.reduce(rect[1], +)
                default: continue
                }
            }
            return nil
        }
        for row in ["row 0", "row 1", "row 2"] { XCTAssertEqual(height(row, start), height(row, before), row) }
        XCTAssertTrue(screen.painter.animates)
        let middle = screen.paint(after: 0.1)
        XCTAssertGreaterThan(try XCTUnwrap(height("row 0", middle)), try XCTUnwrap(height("row 0", before)))
        XCTAssertLessThan(try XCTUnwrap(height("row 0", middle)), try XCTUnwrap(height("row 2", before)))
        XCTAssertEqual(screen.paint(after: 0.2), screen.freshMarks())
        XCTAssertFalse(screen.painter.animates)
    }

    func testPlayersFollowTheScrollAndTheDocument() throws {
        let screen = try screen()
        func items(_ count: Int) -> Value { .list((0..<count).map { .record(["id": .int($0), "label": .string("row"), "pad": .int($0 % 2 * 8)]) }) }
        func players() -> [CGRect] {
            var found: [CGRect] = []
            screen.painter.forEachPlayer(in: screen.runtime.root) { _, area, shown in
                XCTAssertEqual(area, shown.offsetBy(dx: 0, dy: 10))
                found.append(shown)
            }
            return found
        }
        func expected(_ e: Element) -> [CGRect] {
            (e.kind == .media ? [screen.painter.rectOnScreen(e)] : []) + e.children.flatMap(expected)
        }
        for count in [4, 7, 1, 6] {
            screen.runtime.set("items", items(count))
            screen.update()
            for y in [0, 35, 80] {
                screen.scroll(to: CGFloat(y))
                screen.paint()
                let shown = players()
                XCTAssertEqual(shown.count, count / 2)
                XCTAssertEqual(shown, expected(screen.runtime.root))
            }
        }
    }
}

#if (DEBUG || LOOM_BENCH) && os(macOS)
import LoomScreen

final class GPUIRun: ScreenRun {
    private(set) var items = ContiguousArray<GPUIItem>()
    private var edits: [Int] = []
    private var head = 0
    private var tail = 0
    private var lastCount = 0
    fileprivate var frame: UInt64 = 0
    fileprivate var start = 0
    fileprivate var piece = 0

    func replace(with next: inout ContiguousArray<GPUIItem>, comparing: Bool) {
        lastCount = items.count
        (head, tail) = (0, 0)
        edits.removeAll(keepingCapacity: true)
        if comparing {
            if next.count == items.count {
                head = next.count
                for index in next.indices where next[index] != items[index] { edits.append(index) }
            } else {
                let shared = min(next.count, items.count)
                while head < shared, next[head] == items[head] { head += 1 }
                while tail < shared - head, next[next.count - 1 - tail] == items[items.count - 1 - tail] { tail += 1 }
            }
        }
        swap(&items, &next)
    }

    func set(_ item: GPUIItem, at place: Int) {
        guard items[place] != item else { return }
        items[place] = item
        edits.append(place)
    }

    fileprivate func encode(into encoder: GPUIDisplayEncoder, over last: Int?) {
        if let last {
            if edits.count > 1 { edits.sort() }
            var next = 0
            for edit in edits {
                encoder.keep(last + next ..< last + edit)
                encoder.draw(items[edit])
                next = edit + 1
            }
            encoder.keep(last + next ..< last + head)
            for index in head ..< items.count - tail { encoder.draw(items[index]) }
            encoder.keep(last + lastCount - tail ..< last + lastCount)
            settle()
        } else {
            draw(into: encoder)
        }
    }

    fileprivate func draw(into sink: GPUIDisplaySink) {
        for item in items { sink.draw(item) }
        settle()
    }

    private func settle() {
        edits.removeAll(keepingCapacity: true)
        (head, tail, lastCount) = (items.count, 0, items.count)
    }
}

struct GPUIRunList {
    private struct Piece {
        var loose: Range<Int>
        var start: Int
        var run: GPUIRun?
        var last: (start: Int, piece: Int)?
    }

    private var loose = ContiguousArray<GPUIItem>()
    private var lastLoose = ContiguousArray<GPUIItem>()
    private var spare = ContiguousArray<GPUIItem>()
    private var pieces: [Piece] = []
    private var lastPieces: [Piece] = []
    private var frame: UInt64 = 1
    private var held = 0
    private var looseStart = 0
    private var isRecording = false

    var count: Int { held + loose.count }
    var place: Int { isRecording ? spare.count : loose.count }

    mutating func begin(forgetting: Bool) {
        frame += forgetting ? 2 : 1
        swap(&loose, &lastLoose)
        swap(&pieces, &lastPieces)
        loose.removeAll(keepingCapacity: true)
        pieces.removeAll(keepingCapacity: true)
        (held, looseStart) = (0, 0)
    }

    mutating func append(_ item: GPUIItem) {
        if isRecording { spare.append(item) } else { loose.append(item) }
    }

    mutating func closeOpacity() {
        if isRecording { Self.closeOpacity(&spare, from: 0) } else { Self.closeOpacity(&loose, from: looseStart) }
    }

    private static func closeOpacity(_ items: inout ContiguousArray<GPUIItem>, from start: Int) {
        let last = items.count - 1
        if last >= start, case .pushOpacity = items[last] {
            items.removeLast()
        } else if last > start, case let .pushOpacity(opacity) = items[last - 1], let faded = GPUIMirror.faded(items[last], opacity) {
            items.removeLast()
            items[last - 1] = faded
        } else {
            items.append(.popOpacity)
        }
    }

    func holds(_ run: GPUIRun) -> Bool { run.frame == frame - 1 }

    mutating func startRecording() {
        spare.removeAll(keepingCapacity: true)
        isRecording = true
    }

    mutating func finishRecording(_ run: GPUIRun) {
        isRecording = false
        run.replace(with: &spare, comparing: holds(run))
        add(run)
    }

    mutating func add(_ run: GPUIRun) {
        let last = holds(run) ? (run.start, run.piece) : nil
        pieces.append(Piece(loose: looseStart ..< loose.count, start: held + looseStart, run: run, last: last))
        (run.frame, run.start, run.piece) = (frame, held + loose.count, pieces.count - 1)
        held += run.items.count
        looseStart = loose.count
    }

    mutating func end() {
        let last = lastPieces.last.map { (start: 0, piece: $0.run == nil ? lastPieces.count - 1 : lastPieces.count) }
        pieces.append(Piece(loose: looseStart ..< loose.count, start: held + looseStart, run: nil, last: last))
    }

    func draw(into sink: GPUIDisplaySink) {
        for piece in pieces {
            for index in piece.loose { sink.draw(loose[index]) }
            piece.run?.draw(into: sink)
        }
    }

    func encode(into encoder: GPUIDisplayEncoder) {
        for piece in pieces {
            encode(piece.loose, over: piece.last.flatMap { $0.piece < lastPieces.count ? lastPieces[$0.piece] : nil }, into: encoder)
            piece.run?.encode(into: encoder, over: piece.last?.start)
        }
    }

    private func encode(_ range: Range<Int>, over last: Piece?, into encoder: GPUIDisplayEncoder) {
        guard let last else {
            for index in range { encoder.draw(loose[index]) }
            return
        }
        let shared = min(range.count, last.loose.count)
        var head = 0, tail = 0
        while head < shared, loose[range.lowerBound + head] == lastLoose[last.loose.lowerBound + head] { head += 1 }
        while tail < shared - head, loose[range.upperBound - 1 - tail] == lastLoose[last.loose.upperBound - 1 - tail] { tail += 1 }
        encoder.keep(last.start ..< last.start + head)
        for index in range.lowerBound + head ..< range.upperBound - tail { encoder.draw(loose[index]) }
        encoder.keep(last.start + last.loose.count - tail ..< last.start + last.loose.count)
    }
}
#endif

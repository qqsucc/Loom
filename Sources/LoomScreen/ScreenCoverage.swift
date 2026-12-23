import LoomCore

struct ScreenCoverage {
    private static let kinds: Set<NodeKind> = [
        .bind, .circle, .conditional, .forEach, .group, .hscroll, .hstack, .image, .list, .media, .radialProgress, .rect, .scroll, .spacer, .text, .vstack, .waveform, .wrap, .zstack,
    ]
    private static let props: Set<PropKey> = [
        .align, .alignSelf, .anchor, .animation, .aspect, .backdrop, .background, .bars, .borderColor, .borderSides, .borderWidth, .cellHeight, .clip, .columns, .condition, .contentMode,
        .contentTransition, .cornerRadius, .corners, .fontSize, .fontWeight, .foreground, .gradient, .grow, .height, .hidden, .id, .image, .items, .justify, .key, .keyframes, .lineHeight, .lineLimit,
        .margin, .marginBottom, .marginH, .marginLeading, .marginTop, .marginTrailing, .marginV, .markdown, .maxHeight, .maxValue, .maxWidth, .minHeight, .minWidth, .monospaced, .offsetX, .offsetY,
        .onTap, .opacity, .padding, .paddingBottom, .paddingH, .paddingLeading, .paddingTop, .paddingTrailing, .paddingV, .peaks, .progress, .rotation, .rowSpacing, .scale, .scaleX, .scaleY, .section,
        .shadowStyle, .spacing, .spans, .sticky, .text, .textAlign, .tint, .transition, .truncation, .value, .width,
    ]
    private static let entrances: Set<Substring> = ["", "none", "fade", "opacity", "grow", "pop", "scale"]
    private static let exits: Set<Substring> = ["", "none", "fade", "opacity", "shrink"]
    private static let gradients: Set<String> = ["type", "colors", "angle", "phase"]
    private static let shadows: Set<String> = ["color", "opacity", "radius", "x", "y"]

    private let nodes: [Bool]

    init(_ nodes: [Node]) {
        self.nodes = nodes.map { node in Self.kinds.contains(node.kind) && node.props.allSatisfy { Self.props.contains($0.key) } }
    }

    func covers(_ e: Element) -> Bool {
        let node = Int(e.node), s = e.style
        guard Self.kinds.contains(e.kind), !nodes.indices.contains(node) || nodes[node], !e.rightToLeft else { return false }
        return (s.backdrop == .null || ScreenBlur(s.backdrop) != nil)
            && Self.record(s.gradient, holdsOnly: Self.gradients) && Self.record(s.shadowStyle, holdsOnly: Self.shadows)
            && (s.transition.isEmpty || Self.covers(LoomTransition(s.transition)))
            && (s.contentTransition.isEmpty || e.kind == .text && s.contentTransition != "stream")
            && s.keyframes.map(Self.covers) ?? true
    }

    private static func record(_ value: Value, holdsOnly names: Set<String>) -> Bool {
        guard case let .record(fields) = value else { return value == .null }
        return fields.allSatisfy { names.contains($0.0) }
    }

    private static func covers(_ transition: LoomTransition) -> Bool {
        func plain(_ side: LoomTransition.Side) -> Bool {
            side.duration == nil && side.curve == nil && side.offset == nil && side.blurRadius == nil && !side.sinksBelowSiblings && !side.lifts
        }
        guard entrances.contains(transition.enter.name), plain(transition.enter) else { return false }
        return transition.exit.map { exits.contains($0.name) && plain($0) } ?? true
    }

    private static func covers(_ k: LoomKeyframes) -> Bool {
        k.values.keys.allSatisfy(Playback.names.contains) && k.colors.isEmpty && k.lists.isEmpty && k.params.isEmpty && k.events.isEmpty
            && k.since == nil && k.timeline == nil && k.copies == nil && k.delay == 0 && k.settle == 0 && !k.sampled && (!k.globalPhase || k.repeatCount == .infinity)
    }
}

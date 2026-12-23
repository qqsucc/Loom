#if (DEBUG || LOOM_BENCH) && os(macOS)
import Foundation
import LoomCore
import LoomScreen

final class GPUIDirectMedia {
    let name: String
    let host: LoomHostedLayer
    var shown: CGImage?
    var resource: GPUIResource?
    var pixels = CGSize.zero
    var place: Int?
    var visibleSince = 0.0
    var pass = 0
    private(set) var isPlaying = false

    init(_ name: String, _ host: LoomHostedLayer) {
        self.name = name
        self.host = host
    }

    var current: CGImage? {
        guard let contents = host.layer.contents as AnyObject? else { return nil }
        if contents === shown { return shown }
        return CFGetTypeID(contents) == CGImage.typeID ? (contents as! CGImage) : nil
    }

    func play(_ plays: Bool) {
        guard isPlaying != plays else { return }
        isPlaying = plays
        host.setPlayable(plays)
    }

    deinit { if isPlaying { host.setPlayable(false) } }
}

final class GPUIDirectText {
    let color: CGColor
    let stamp: UInt32
    let generation: Int
    var box: TextBox
    var swap: LoomContentSwap<(box: TextBox, color: CGColor)>?
    private var flat: (box: TextBox, size: CGSize, scale: CGFloat, image: CGImage)?
    private var under: (box: TextBox, plates: [Plate]?)?

    struct Plate {
        let rect: CGRect
        let radius: CGFloat
        let color: UInt32
    }

    func plates(of box: TextBox) -> [Plate]? {
        if box.backgrounds.isEmpty { return [] }
        if let under, under.box === box { return under.plates }
        var plates: [Plate]? = []
        for (figure, color) in box.backgroundFigures() {
            guard case let .rounded(rect, radius) = figure else {
                plates = nil
                break
            }
            plates?.append(Plate(rect: rect, radius: radius, color: GPUIColor.packed(color)))
        }
        under = (box, plates)
        return plates
    }

    func bitmap(of box: TextBox, align: Align, size: CGSize, scale: CGFloat) -> CGImage? {
        if let flat, flat.box === box, flat.size == size, flat.scale == scale { return flat.image }
        guard let image = Flattener.draw([.text(CGRect(origin: .zero, size: size), box, color, Insets(), align)], size: size, scale: scale, space: LoomRasterSpace.sRGB) else { return nil }
        flat = (box, size, scale, image)
        return image
    }

    init(color: CGColor, stamp: UInt32, generation: Int, box: TextBox) {
        self.color = color
        self.stamp = stamp
        self.generation = generation
        self.box = box
    }
}

final class GPUIDirectScreen: ScreenSink, ScreenContent {
    static var isOn = LoomGPUIHost.enabled && ProcessInfo.processInfo.environment["LOOM_GPUI_DIRECT"] != "0"

    private unowned let view: LoomView
    let resources = GPUIMirrorResources()
    private let encoder = GPUIDisplayEncoder()
    private lazy var painter = Painter(sink: self, content: self, nodes: view.runtime.document.nodes)
    private var list = GPUIRunList()
    private var sequence: UInt64 = 0
    private var encodesInPlace = false
    private var isDirty = true
    private var scale: CGFloat = 2
    private var size = CGSize.zero
    private var symbols: [SymbolKey: CGImage] = [:]
    private var inks: [ColorRef: Ink] = [:]
    private var playing: [GPUIDirectMedia] = []
    private var pass = 0
    private(set) var hasMedia = false
    private var hasIdleMedia = false
    private var arcs: [Arc: CGPath] = [:]
    private lazy var photos = GPUIDirectPhotos(view.renderer, resources, painter) { [weak self] in self?.isDirty = true }
    private(set) var statistics = GPUIMirror.Statistics()

    private struct Arc: Hashable {
        let center: CGPoint
        let side: CGFloat
        let step: Int

        func hash(into hasher: inout Hasher) {
            hasher.combine(side)
            hasher.combine(step)
        }
    }

    private struct SymbolKey: Hashable {
        let name: String
        let size: CGSize
        let color: UInt32
    }

    init(_ view: LoomView) {
        self.view = view
        resources.sweepFrames = 8
    }

    private var theme: LoomTheme { view.renderer.theme }

    func update(removed: [Element], animation: Double, curve: LoomCurve?, isExplicit: Bool) -> Bool {
        isDirty = true
        let renderer = view.renderer, screen = CGRect(origin: .zero, size: view.runtime.root.frame.size), margin = renderer.createMargin
        painter.update(view.runtime.root, lists: view.runtime.lazyForEaches, near: screen.insetBy(dx: -margin, dy: -margin), removed: removed, animation: animation, curve: curve,
                       animatesEverything: isExplicit, isStill: renderer.tracking || renderer.suppressesLayoutAnimations)
        if !renderer.rowShifts.isEmpty {
            for list in view.runtime.lazyForEaches {
                if let distance = renderer.rowShift(around: list) { painter.shiftRows(of: list, by: distance) }
            }
            for (scroll, distance) in renderer.rowShifts { painter.shiftExits(in: scroll, by: distance) }
        }
        if animation > 0 {
            for (scroll, distance) in renderer.contentResiduals { painter.drift(scroll, by: distance) }
        }
        photos.load(around: screen)
        return painter.isCovered
    }

    func leave() {
        for player in playing { player.play(false) }
        func forget(_ e: Element) {
            if !(e.renderObject is ScrollLayer) { e.renderObject = nil }
            e.touched = true
            e.rendered = false
            e.children.forEach(forget)
        }
        forget(view.runtime.root)
    }

    func prepareScroll(_ e: Element) {
        let layer = e.renderObject as? ScrollLayer ?? {
            let made = ScrollLayer()
            made.owner = e
            e.renderObject = made
            view.renderer.setScroll(ObjectIdentifier(e), e)
            return made
        }()
        if layer.contentsScale != view.renderer.scale { layer.contentsScale = view.renderer.scale }
        if layer.bounds.size != e.frame.size { layer.bounds = CGRect(origin: .zero, size: e.frame.size) }
        layer.apply(offset: e.scrollOffset, contentSize: e.contentSize)
        if layer.glideTrack != nil { view.layerScroll?.rebaseGlide(e, layer) }
    }

    private var showsNewMedia: Bool { playing.contains { $0.current !== $0.shown } }

    func updatePlayback(visible: CGRect?) {
        let before = playing
        playing.removeAll(keepingCapacity: true)
        pass += 1
        defer { for player in before where player.pass != pass { player.play(false) } }
        let renderer = view.renderer, dwell = visible == nil ? 0 : renderer.hostedStartDwell, now = dwell > 0 ? renderer.hostedStartClock() : 0
        let scansIdle = visible != nil && renderer.scansIdleHosts(dwell: dwell, waiting: hasIdleMedia)
        if scansIdle { hasIdleMedia = false }
        let near = visible?.insetBy(dx: -renderer.keepMargin, dy: -renderer.keepMargin)
        painter.forEachPlayer(in: view.runtime.root) { look, rect, shown in
            guard let player = look.content as? GPUIDirectMedia, scansIdle || player.isPlaying else { return }
            player.pass = pass
            defer { if !player.isPlaying { hasIdleMedia = true } }
            guard let visible, near?.intersects(shown) == true, rect.intersects(renderer.hostedPlaybackArea(visible, playing: player.isPlaying && dwell == 0)) else {
                player.visibleSince = 0
                return player.play(false)
            }
            if !player.isPlaying, dwell > 0 {
                let leaves = renderer.leavesBeforeFirstFrame(rect, visible: visible)
                guard renderer.startsHosted(after: &player.visibleSince, now: now, dwell: dwell, leaves: leaves, budget: &renderer.hostedStartBudget) else { return }
            }
            player.play(true)
            playing.append(player)
        }
    }

    func encodeAgain() { encodesInPlace = false; isDirty = true }

    func reset() {
        resources.reset()
        encodeAgain()
    }

    func frame(size: CGSize, scale: CGFloat, time: Double) -> GPUIMirrorFrame? {
        if size != self.size || scale != self.scale { isDirty = true }
        guard isDirty || painter.animates || resources.hasPendingWork || showsNewMedia else {
            statistics = GPUIMirror.Statistics()
            return GPUIMirrorFrame(parts: [], natives: [], animates: false, isUnchanged: true)
        }
        let started = LoomHostClock.now
        isDirty = false
        self.size = size
        self.scale = scale
        painter.scale = Double(scale)
        if painter.generation != view.renderer.themeGeneration {
            painter.generation = view.renderer.themeGeneration
            inks.removeAll(keepingCapacity: true)
            symbols.removeAll()
        }
        sequence += 1
        list.begin(forgetting: !encodesInPlace)
        resources.beginFrame()
        photos.load(around: CGRect(origin: .zero, size: view.runtime.root.frame.size))
        painter.paint(view.runtime.root, size: size, background: ink(.token("background"), "background"), time: time)
        list.end()
        guard painter.isCovered else { return nil }
        let walked = LoomHostClock.now
        encoder.begin(sequence: sequence, time: time)
        resources.register(in: encoder)
        if encodesInPlace { list.encode(into: encoder) } else { list.draw(into: encoder) }
        encodesInPlace = true
        resources.release(in: encoder)
        encoder.end()
        let parts = encoder.take()
        statistics = GPUIMirror.Statistics()
        statistics.walkSeconds = walked - started
        statistics.uploadSeconds = LoomHostClock.now - walked
        statistics.visited = painter.walked
        statistics.drawn = list.count
        return GPUIMirrorFrame(parts: parts, natives: [], animates: painter.animates || resources.hasPendingWork, isUnchanged: !encoder.changes)
    }

    func picture(scale: CGFloat) -> CGImage? {
        let size = view.runtime.root.frame.size, width = Int((size.width * scale).rounded(.down)), height = Int((size.height * scale).rounded(.down))
        guard width > 0, height > 0 else { return nil }
        let shown = self.scale, encoder = GPUIDisplayEncoder()
        func rescale(_ scale: CGFloat) {
            if scale != self.scale { symbols.removeAll() }
            self.scale = scale
            painter.scale = Double(scale)
            resources.reset()
        }
        rescale(scale)
        paint(into: encoder, size: size, time: painter.time + 60)
        rescale(shown)
        encodeAgain()
        guard let pixels = LoomGPUIRenderer.call(["render", width, height, Double(scale), GPUIMirrorFrame(parts: encoder.take(), natives: [], animates: false).data]) as? Data,
              pixels.count == width * height * 4, let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: LoomRasterSpace.sRGB,
                       bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    private func paint(into sink: GPUIDisplaySink, size: CGSize, time: Double) {
        sequence += 1
        list.begin(forgetting: true)
        resources.beginFrame()
        painter.paint(view.runtime.root, size: size, background: ink(.token("background"), "background"), time: time, atRest: true)
        list.end()
        sink.begin(sequence: sequence, time: time)
        resources.register(in: sink)
        list.draw(into: sink)
        sink.end()
    }

    var place: Int { list.place }

    func makeRun() -> ScreenRun { GPUIRun() }

    func holds(_ run: ScreenRun) -> Bool { (run as? GPUIRun).map(list.holds) ?? false }

    func record(_ run: ScreenRun, _ body: () -> Void) {
        guard let run = run as? GPUIRun else { return }
        list.startRecording()
        body()
        list.finishRecording(run)
    }

    func reuse(_ run: ScreenRun) {
        guard let run = run as? GPUIRun else { return }
        for item in run.items { resources.keep(item) }
        list.add(run)
    }

    func move(_ run: ScreenRun, at place: Int, to t: Affine) { (run as? GPUIRun)?.set(.pushTransform(matrix(t)), at: place) }

    private func matrix(_ t: Affine) -> CGAffineTransform { CGAffineTransform(a: t.a, b: t.b, c: t.c, d: t.d, tx: t.tx, ty: t.ty) }

    private func radii(_ r: Radii) -> GPUIRadii {
        r.isZero ? .zero : GPUIRadii(topLeft: Float(r.tl), topRight: Float(r.tr), bottomRight: Float(r.br), bottomLeft: Float(r.bl))
    }

    func quad(_ rect: CGRect, _ radii: Radii, _ fill: Ink?, border: Double, _ line: Ink, shadow: ScreenShadow?) {
        var quad = GPUIQuad(rect: rect, radii: self.radii(radii), fill: fill?.packed ?? 0, borderWidth: Float(border), border: border > 0 ? line.packed : 0)
        if let shadow { quad.shadow = GPUIShadow(x: Float(shadow.x), y: Float(shadow.y), blur: Float(shadow.blur), color: shadow.ink.packed) }
        list.append(.quad(quad))
    }

    func gradient(_ rect: CGRect, _ radii: Radii, from: CGPoint, to: CGPoint, stops: [(at: Double, ink: Ink)], opacity: Double) {
        list.append(.gradient(GPUIGradient(rect: rect, radii: self.radii(radii), start: unit(from, in: rect), end: unit(to, in: rect), stops: stops.map { GPUIStop(location: Float($0.at), color: $0.ink.faded(opacity).packed) })))
    }

    private func unit(_ p: CGPoint, in rect: CGRect) -> CGPoint { CGPoint(x: (p.x - rect.minX) / rect.width, y: (p.y - rect.minY) / rect.height) }

    func backdrop(_ rect: CGRect, _ radii: Radii, _ blur: ScreenBlur, tint: Ink?) {
        let tint = tint ?? .clear, look = GPUIGlassLook(blur: Float(min(blur.radius, Double(view.renderer.limits.blur))), chroma: Float(blur.saturation), level: Float(blur.brightness))
        let fallback = ink(.token("background"), "background").mixed(tint, tint.a).opaque(1)
        list.append(.backdrop(GPUIBackdrop(rect: rect, radii: self.radii(radii), look: look, tint: tint.packed, fallback: fallback.packed, isLinear: true)))
    }

    func pushClip(_ rect: CGRect, _ radii: Radii) { list.append(.pushClip(rect, self.radii(radii))) }
    func popClip() { list.append(.popClip) }
    func pushTransform(_ t: Affine) { list.append(.pushTransform(matrix(t))) }
    func popTransform() { list.append(.popTransform) }
    func pushOpacity(_ value: Double) { list.append(.pushOpacity(Float(value))) }
    func popOpacity() { list.closeOpacity() }

    func ink(_ ref: ColorRef?, _ fallback: String) -> Ink { ink(ref) ?? ink(.token(fallback)) ?? Ink(0, 0, 0) }

    func ink(_ ref: ColorRef?) -> Ink? {
        guard let ref else { return nil }
        if let known = inks[ref] { return known }
        guard let color = theme.colorOrNil(ref) else { return nil }
        let made = Ink(rgba: GPUIColor.packed(color))
        inks[ref] = made
        return made
    }

    func appears(_ e: Element) -> Bool { !Renderer.realizedRow(e) && (view.renderer.isSourceImage(e) || !Flattener.isInsideDrawing(e)) }
    func scrollOffset(_ e: Element) -> CGPoint { CGPoint(x: e.scrollOffset.x, y: e.scrollOffset.y + e.overscrollY) }

    func playbackOffset(_ e: Element) -> CGPoint {
        guard let content = (e.renderObject as? ScrollLayer)?.content else { return scrollOffset(e) }
        return CGPoint(x: -content.position.x, y: -content.position.y)
    }

    func refresh(_ media: Look, in run: ScreenRun) -> Bool {
        guard let kept = media.content as? GPUIDirectMedia, let run = run as? GPUIRun else { return false }
        guard let image = kept.current, image !== kept.shown else { return kept.shown != nil }
        guard let place = kept.place, case var .image(item) = run.items[place],
              let shown = resources.playing(image, after: kept.resource, in: view.content), shown.size == kept.pixels else { return false }
        item.resource = shown.resource
        (kept.shown, kept.resource) = (image, shown.resource)
        run.set(.image(item), at: place)
        return true
    }

    func wallpaper(_ e: Element, in rect: CGRect, opacity: Double) {
        guard case let .record(g) = e.style.gradient else { return }
        let colors = (g["colors"]?.asList ?? []).map { LoomWallpaperGradient.rgb(theme.color(ColorRef($0), default: "clear")) }
        guard let image = LoomWallpaperGradient.still(size: LoomWallpaperGradient.imageSize(rect.size), colors: colors, phase: g["phase"]?.asInt ?? 0) else { return }
        picture(image, in: rect, mode: "stretch", radii: Radii(), opacity: opacity)
    }

    private func picture(_ image: CGImage, in rect: CGRect, mode: String, radii: Radii, opacity: Double) {
        guard let shown = resources.picture(image, in: view.content) else { return }
        place(shown, in: rect, mode: mode, radii: radii, opacity: opacity)
    }

    private func place(_ shown: GPUIMirrorResources.Shown, in rect: CGRect, mode: String, radii: Radii, opacity: Double) {
        let full = LoomImageTransform.drawRect(shown.size, in: rect, mode: mode.isEmpty ? "fit" : mode), part = full.intersection(rect)
        guard full.width > 0, full.height > 0, !part.isNull else { return }
        let source = CGRect(x: (part.minX - full.minX) / full.width, y: (part.minY - full.minY) / full.height, width: part.width / full.width, height: part.height / full.height)
        list.append(.image(GPUIImage(resource: shown.resource, rect: part, radii: self.radii(radii), source: source, opacity: Float(opacity))))
    }

    func draw(_ e: Element, _ look: Look, in rect: CGRect, radii: Radii, canvas: Canvas, painter: Painter) {
        let area = canvas.t.area(rect).rect
        switch e.kind {
        case .text: text(e, look, area, canvas.alpha, painter)
        case .image: image(e, look, area, canvas, painter)
        case .media: media(e, look, area, canvas, painter)
        case .waveform: waveform(e, rect, canvas)
        case .radialProgress: ring(e, area, canvas)
        default: break
        }
    }

    private func text(_ e: Element, _ look: Look, _ rect: CGRect, _ opacity: Double, _ painter: Painter) {
        if e.textStamp != e.styleStamp { view.textSystem.refreshPaintOnly(e) }
        guard let box = e.textLayout as? TextBox else { return }
        let note: GPUIDirectText
        if let known = look.content as? GPUIDirectText, known.stamp == e.styleStamp, known.generation == painter.generation {
            note = known
        } else {
            let old = look.content as? GPUIDirectText
            note = GPUIDirectText(color: theme.color(e.effectiveForeground, default: "text"), stamp: e.styleStamp, generation: painter.generation, box: box)
            note.swap = old?.swap
            if let old, old.box !== box, !painter.isAtRest,
               let transition = LoomContentTransition.text(e.style.contentTransition, from: old.box.string as String, to: box.string as String, reducesMotion: TextLayer.reducesMotion()) {
                var swap = old.swap ?? LoomContentSwap()
                swap.replace((old.box, old.color), with: transition, at: painter.time)
                note.swap = swap
            }
            look.content = note
        }
        note.box = box
        let align = e.style.textAlign
        guard let swap = note.swap, !painter.isAtRest, swap.isRunning(at: painter.time) else {
            note.swap = nil
            return run(box, note.color, rect, align, opacity, note)
        }
        painter.keepsMoving()
        func show(_ box: TextBox, _ color: CGColor, _ pose: LoomContentPose) {
            pushTransform(.translation(0, Double(rect.height) * pose.offset))
            run(box, color, rect, align, opacity * pose.opacity, note)
            popTransform()
        }
        for (old, pose) in swap.leaving(at: painter.time) { show(old.box, old.color, pose) }
        show(box, note.color, swap.entering(at: painter.time))
    }

    private func run(_ box: TextBox, _ color: CGColor, _ rect: CGRect, _ align: Align, _ opacity: Double, _ note: GPUIDirectText) {
        let plates = note.plates(of: box)
        if let plates, let made = GPUIText.make(box, color: color, in: rect, inset: Insets(), align: align, scale: scale, overBackgrounds: true) {
            let at = TextLayer.origin(box, bounds: rect, inset: Insets(), align: align)
            for plate in plates {
                let radius = Float(plate.radius)
                list.append(.quad(GPUIQuad(rect: plate.rect.offsetBy(dx: rect.minX + at.x, dy: rect.minY + at.y), radii: GPUIRadii(topLeft: radius, topRight: radius, bottomRight: radius, bottomLeft: radius),
                                           fill: Ink(rgba: plate.color).faded(opacity).packed, borderWidth: 0, border: 0)))
            }
            guard made.text.width > 0 else { return }
            list.append(.text(GPUITextRun(resource: resources.text(made.text), rect: made.rect, size: CGSize(width: made.text.width, height: made.text.height), layered: made.text.layered, opacity: Float(opacity))))
            return
        }
        guard let image = note.bitmap(of: box, align: align, size: rect.size, scale: scale) else { return }
        picture(image, in: rect, mode: "stretch", radii: Radii(), opacity: opacity)
    }

    private func image(_ e: Element, _ look: Look, _ rect: CGRect, _ canvas: Canvas, _ painter: Painter) {
        let name = e.style.image
        guard !name.isEmpty, rect.width > 0, rect.height > 0 else { return }
        guard photos.handles(name) else {
            let color = theme.color(e.effectiveForeground, default: "accent"), key = SymbolKey(name: name, size: rect.size, color: GPUIColor.packed(color))
            guard let image = symbols[key] ?? ImageLayer.render(name, size: rect.size, color: color, scale: scale, weight: nil) else { return }
            symbols[key] = image
            return picture(image, in: rect, mode: "stretch", radii: Radii(), opacity: canvas.alpha)
        }
        guard let image = photos.shown(e, look, in: painter.currentUnit) else { return }
        let (part, corners) = canvas.rounded(rect, Radii())
        guard part.width > 0 else { return }
        guard let shown = resources.picture(image, in: view.content) else { return }
        place(shown, in: rect, mode: e.style.contentMode, radii: corners, opacity: canvas.alpha)
    }

    func prepare(_ e: Element, _ look: Look) {
        if e.kind == .media {
            guard let player = player(e, look) else { return }
            let size = CGSize(width: e.frame.width - look.padding.horizontal, height: e.frame.height - look.padding.vertical)
            player.host.layer.bounds = CGRect(origin: .zero, size: size)
            player.host.update(e, size: size, scale: view.renderer.scale, space: LoomRasterSpace.sRGB, theme: theme)
        } else if e.kind == .image, photos.handles(e.style.image) {
            photos.prepare(e, look)
        }
    }

    func retire(_ look: Look) {
        if let player = look.content as? GPUIDirectMedia { return player.play(false) }
        photos.retire(look)
    }

    private func player(_ e: Element, _ look: Look) -> GPUIDirectMedia? {
        if let known = look.content as? GPUIDirectMedia, known.name == e.style.image { return known }
        guard let host = view.renderer.hostedLayers?(e) else { return nil }
        let made = GPUIDirectMedia(e.style.image, host)
        look.content = made
        (hasMedia, hasIdleMedia) = (true, true)
        view.renderer.inlineMediaAdded()
        return made
    }

    private func media(_ e: Element, _ look: Look, _ rect: CGRect, _ canvas: Canvas, _ painter: Painter) {
        guard let kept = player(e, look) else { return }
        painter.currentUnit?.media.append(look)
        guard let image = kept.current, let shown = resources.playing(image, after: kept.resource, in: view.content) else { return }
        (kept.shown, kept.resource, kept.pixels, kept.place) = (image, shown.resource, shown.size, list.place)
        place(shown, in: rect, mode: "fit", radii: Radii(), opacity: canvas.alpha)
    }

    private func waveform(_ e: Element, _ rect: CGRect, _ canvas: Canvas) {
        let peaks = (e.style.peaks.asList ?? []).map { max(0, min(1, $0.asDouble ?? 0)) }
        guard !peaks.isEmpty else { return }
        let bars = max(1, Int((rect.width + 1) / 3)), played = Double(e.style.value) / Double(max(1, rect.width))
        let on = ink(e.style.tint, "accent"), off = ink(e.style.offTint, "track")
        for bar in 0..<bars {
            let height = max(2, min(18, CGFloat(peaks[bar * peaks.count / bars]) * 18))
            canvas.fill(CGRect(x: rect.minX + CGFloat(bar) * 3, y: rect.maxY - height, width: 2, height: height), Radii(1), Double(bar) / Double(bars) < played ? on : off, into: self)
        }
    }

    private func ring(_ e: Element, _ rect: CGRect, _ canvas: Canvas) {
        let side = min(rect.width, rect.height), done = max(0.02, min(1, e.style.value))
        let arc = Arc(center: CGPoint(x: rect.midX, y: rect.midY), side: side, step: Int((Double(done) * 200).rounded()))
        let path = arcs[arc] ?? {
            let made = CGMutablePath()
            made.addArc(center: arc.center, radius: side / 2 - 2, startAngle: -.pi / 2, endAngle: -.pi / 2 + 2 * .pi * CGFloat(done), clockwise: false)
            return made
        }()
        arcs[arc] = path
        let color = ink(e.effectiveForeground, "accent").faded(canvas.alpha).packed
        list.append(.path(GPUIPath(resource: resources.path(path), paint: .stroke, color: color, width: 2, cap: .round, join: .round)))
    }
}
#endif

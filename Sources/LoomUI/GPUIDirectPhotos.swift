#if (DEBUG || LOOM_BENCH) && os(macOS)
import Foundation
import LoomCore
import LoomScreen

final class GPUIDirectPhoto {
    fileprivate(set) var name = ""
    fileprivate(set) var size = CGSize.zero
    fileprivate(set) var image: CGImage?
    fileprivate var request: LoomImageRequest?
    fileprivate var waitsSince: Double?
    fileprivate var prepared: GPUIResource?
    weak var unit: Look?

    fileprivate func fits(_ name: String, _ size: CGSize) -> Bool {
        self.name == name && abs(self.size.width - size.width) <= 0.01 && abs(self.size.height - size.height) <= 0.01
    }

    fileprivate func take(over old: GPUIDirectPhoto) {
        (name, size, image, prepared) = (old.name, old.size, old.image, old.prepared)
        old.prepared = nil
    }

    deinit { request?.cancel() }
}

final class GPUIDirectPhotos {
    private unowned let renderer: Renderer
    private let resources: GPUIMirrorResources
    private unowned let painter: Painter
    private let onLoad: () -> Void
    private var waiting: [(element: Element, look: Look)] = []
    private var retired: [String: GPUIDirectPhoto] = [:]

    init(_ renderer: Renderer, _ resources: GPUIMirrorResources, _ painter: Painter, onLoad: @escaping () -> Void) {
        self.renderer = renderer
        self.resources = resources
        self.painter = painter
        self.onLoad = onLoad
    }

    func handles(_ name: String) -> Bool { renderer.images?.handles(name) == true }

    func retire(_ look: Look) {
        guard let photo = look.content as? GPUIDirectPhoto, photo.image != nil else { return }
        if let old = retired.updateValue(photo, forKey: photo.name) { resources.discard(old.prepared) }
    }

    func prepare(_ e: Element, _ look: Look) {
        let photo = photo(of: look)
        guard !photo.fits(e.style.image, Self.size(e, look)) else { return }
        if photo.waitsSince == nil { waiting.append((e, look)) }
        photo.waitsSince = renderer.imageResizeClock()
    }

    func load(around screen: CGRect) {
        defer { forgetRetired() }
        guard !waiting.isEmpty else { return }
        let now = renderer.imageResizeClock()
        waiting.removeAll { e, look in
            guard e.renderObject === look, let photo = look.content as? GPUIDirectPhoto, let since = photo.waitsSince else { return true }
            if photo.image == nil, let old = retired[e.style.image] { photo.take(over: old) }
            let resizes = photo.image != nil && photo.name == e.style.image
            let margin = resizes && now - since < Renderer.imageResizePause ? 0 : renderer.createMargin
            guard photo.fits(e.style.image, Self.size(e, look)) || painter.rectOnScreen(e).intersects(screen.insetBy(dx: -margin, dy: -margin)) else { return false }
            photo.waitsSince = nil
            request(photo, e, look)
            return true
        }
    }

    private func forgetRetired() {
        guard !retired.isEmpty else { return }
        for photo in retired.values { resources.discard(photo.prepared) }
        retired.removeAll(keepingCapacity: true)
    }

    func shown(_ e: Element, _ look: Look, in unit: Look?) -> CGImage? {
        let photo = photo(of: look)
        photo.unit = unit
        if photo.waitsSince == nil || photo.image == nil { request(photo, e, look) }
        return photo.image
    }

    private func photo(of look: Look) -> GPUIDirectPhoto {
        if let known = look.content as? GPUIDirectPhoto { return known }
        let made = GPUIDirectPhoto()
        look.content = made
        return made
    }

    private static func size(_ e: Element, _ look: Look) -> CGSize {
        CGSize(width: e.frame.width - look.padding.horizontal, height: e.frame.height - look.padding.vertical)
    }

    private func request(_ photo: GPUIDirectPhoto, _ e: Element, _ look: Look) {
        let name = e.style.image, size = Self.size(e, look)
        guard size.width > 0, size.height > 0, !photo.fits(name, size) else { return }
        photo.request?.cancel()
        if photo.name != name { photo.image = nil }
        (photo.name, photo.size) = (name, size)
        photo.request = renderer.images?.loadImage(name, size: size, scale: renderer.scale) { [weak self, weak photo] image, _ in
            guard let self, let photo, photo.name == name, photo.size == size else { return }
            photo.image = image
            photo.unit?.expire()
            if let image { photo.prepared = resources.prepare(image, replacing: photo.prepared) }
            onLoad()
        }
    }
}
#endif

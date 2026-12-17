import SwiftUI

/// Document coordinates are in points, with an unflipped origin like EditorSurface.
/// A zoom of 1 maps one source pixel to one pixel on the current display.
struct EditorZoomLayout: Equatable {
    let image: CGRect
    let page: CGSize
    let viewport: CGSize
    let level: CGFloat

    init(pixels: CGSize, viewport: CGSize, density: CGFloat, level: CGFloat) {
        let ratio = level / max(density, 1)
        let size = CGSize(width: max(1, pixels.width * ratio), height: max(1, pixels.height * ratio))
        self.viewport = viewport
        self.level = level
        page = CGSize(width: max(viewport.width, size.width + 44), height: max(viewport.height, size.height + 44))
        // An odd-sized image centered in an even-sized viewport lands on
        // a half pixel. Align the origin at 100% without changing its size.
        func centered(_ gap: CGFloat) -> CGFloat {
            let scale = max(1, density)
            return level == 1 ? (gap * scale / 2).rounded() / scale : gap / 2
        }
        image = CGRect(x: centered(page.width - size.width), y: centered(page.height - size.height),
                       width: size.width, height: size.height)
    }

    func imageAnchor(at point: CGPoint) -> CGPoint {
        CGPoint(x: min(1, max(0, (point.x - image.minX) / image.width)),
                y: min(1, max(0, (point.y - image.minY) / image.height)))
    }

    func offset(keeping anchor: CGPoint, at location: CGPoint) -> CGPoint {
        let x = image.minX + image.width * anchor.x - location.x
        let y = image.minY + image.height * anchor.y - location.y
        return CGPoint(x: min(max(0, x), page.width - viewport.width),
                       y: min(max(0, y), page.height - viewport.height))
    }

    static func pinched(from start: CGFloat, by delta: CGFloat, fit: CGFloat) -> CGFloat {
        guard delta.isFinite else { return start }
        // A very tall scrolling screenshot may initially fit at less than 10%.
        return min(8, max(min(0.1, fit), start * (1 + delta)))
    }
}

private final class EditorPage: NSView {
    override func mouseDown(with event: NSEvent) {
        (subviews.first as? EditorSurface)?.finishInlineText(true)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let frame = subviews.first?.frame, !frame.contains(dirtyRect) else { return }
        let patch = frame.intersection(dirtyRect.insetBy(dx: -20, dy: -20))
        guard !patch.isEmpty else { return }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        // Keep the shadow outside transparent screenshots and limit the
        // temporary drawing area even for a 30,000-pixel scrolling capture.
        let outside = NSBezierPath(rect: dirtyRect)
        outside.append(NSBezierPath(rect: frame))
        outside.windingRule = .evenOdd
        outside.addClip()
        let shadow = NSShadow()
        shadow.shadowOffset = CGSize(width: 0, height: -2)
        shadow.shadowBlurRadius = 5
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.16)
        shadow.set()
        NSColor.white.setFill()
        patch.fill()
    }
}

/// Resize the actual drawing area instead of stretching a rasterized layer.
/// The existing mark and crop logic thus sees the correct bounds at every zoom.
final class EditorViewport: NSScrollView {
    let surface = EditorSurface()
    private let page = EditorPage()
    private var geometry: EditorZoomLayout?
    private var pinch: (level: CGFloat, anchor: CGPoint)?
    private var crop: CGRect = .zero

    override init(frame: NSRect) {
        super.init(frame: frame)
        drawsBackground = false
        scrollerStyle = .overlay
        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true
        usesPredominantAxisScrolling = false
        page.addSubview(surface)
        documentView = page
        addGestureRecognizer(NSMagnificationGestureRecognizer(target: self, action: #selector(magnified(_:))))
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(_ stage: EditorCanvas) {
        let previous = surface.stage?.brush
        surface.stage = stage
        if previous?.tool != stage.brush.tool || (stage.brush.tool == .mask && previous?.maskMode != stage.brush.maskMode) {
            surface.resetDrag()
        }
        let output = CGRect(origin: stage.document.state.crop.origin, size: stage.document.layout.size)
        if crop != output {
            crop = output
            geometry = nil
            pinch = nil
        }
        if pinch == nil { position(level: stage.zoom.wrappedValue ?? stage.fit) }
        surface.syncInlineText()
        surface.syncColorPicking()
        surface.refreshCursor()
        surface.needsDisplay = true
    }

    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        surface.refreshColorPreview()
        surface.refreshCursor()
    }

    override func layout() {
        super.layout()
        guard let stage = surface.stage, geometry?.viewport != contentView.bounds.size else { return }
        position(level: geometry?.level ?? stage.zoom.wrappedValue ?? stage.fit)
    }

    private func position(level: CGFloat, anchor: CGPoint? = nil, location: CGPoint? = nil) {
        let visible = contentView.bounds
        guard let stage = surface.stage, !visible.isEmpty, !crop.isEmpty else { return }
        let next = EditorZoomLayout(pixels: crop.size, viewport: visible.size, density: stage.displayScale, level: level)
        guard geometry != next else { return }
        let focus = anchor ?? geometry?.imageAnchor(at: CGPoint(x: visible.midX, y: visible.midY))
            ?? CGPoint(x: 0.5, y: 0.5)
        let target = location ?? CGPoint(x: visible.width / 2, y: visible.height / 2)
        geometry = next
        page.setFrameSize(next.page)
        surface.frame = next.image
        surface.syncInlineText()
        page.needsDisplay = true
        surface.needsDisplay = true
        contentView.scroll(to: next.offset(keeping: focus, at: target))
        reflectScrolledClipView(contentView)
    }

    @objc private func magnified(_ gesture: NSMagnificationGestureRecognizer) {
        let point = gesture.location(in: contentView)
        let visible = contentView.bounds
        magnify(phase: gesture.state, delta: gesture.magnification,
                location: CGPoint(x: point.x - visible.minX, y: point.y - visible.minY))
    }

    func magnify(phase: NSGestureRecognizer.State, delta: CGFloat, location: CGPoint) {
        // Only live updates carry a useful cumulative magnification. A
        // terminal event may have already reset its value to zero.
        guard phase == .began || phase == .changed, let stage = surface.stage,
              let geometry, !surface.isDraggingMark, window?.attachedSheet == nil
        else { pinch = nil; return }
        if phase == .began {
            let origin = contentView.bounds.origin
            let point = CGPoint(x: origin.x + location.x, y: origin.y + location.y)
            pinch = (geometry.level, geometry.imageAnchor(at: point))
        }
        guard let pinch else { return }
        let next = EditorZoomLayout.pinched(from: pinch.level, by: delta, fit: stage.fit)
        guard next != geometry.level else { return }
        position(level: next, anchor: pinch.anchor, location: location)
        stage.zoom.wrappedValue = next
    }
}

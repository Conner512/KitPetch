import SwiftUI

/// Document coordinates are in points, with an unflipped origin like EditorSurface.
/// A zoom of 1 maps one source pixel to one pixel on the current display.
struct EditorZoomLayout: Equatable {
    let image: CGRect
    let page: CGSize
    let viewport: CGSize
    let level: CGFloat

    init(pixels: CGSize, viewport: CGSize, density: CGFloat, level: CGFloat, gutter: CGFloat = 44) {
        let ratio = level / max(density, 1)
        let size = CGSize(width: max(1, pixels.width * ratio), height: max(1, pixels.height * ratio))
        self.viewport = viewport
        self.level = level
        page = CGSize(width: max(viewport.width, size.width + gutter), height: max(viewport.height, size.height + gutter))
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
    private var keyMonitor: Any?
    private(set) var spaceHeld = false
    private var pan: (button: Int, point: CGPoint)?
    var isPanning: Bool { pan != nil }
    var canPan: Bool {
        page.bounds.width > contentView.bounds.width || page.bounds.height > contentView.bounds.height
    }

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

    // The zoom menu or a toolbar button may still have focus when Space
    // goes down. Keep this shortcut local to the active screenshot editor.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor); self.keyMonitor = nil }
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
        cancelPan()
        super.viewWillMove(toWindow: newWindow)
        guard let newWindow else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(windowResignedKey(_:)),
                                               name: NSWindow.didResignKeyNotification, object: newWindow)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self, let window, window.isKeyWindow, !isHiddenOrHasHiddenAncestor else { return event }
            if handleCloseKey(event, target: event.window ?? NSApp.keyWindow) { return nil }
            guard event.window === window else { return event }
            return handlePanKey(event) ? nil : event
        }
    }

    deinit { if let keyMonitor { NSEvent.removeMonitor(keyMonitor) } }

    @objc private func windowResignedKey(_ notification: Notification) { cancelPan() }

    private func cancelPan() {
        pan = nil
        spaceHeld = false
        surface.refreshCursor()
    }

    private var acceptsPan: Bool {
        guard let stage = surface.stage, !surface.isDraggingMark, pinch == nil,
              window?.attachedSheet == nil, stage.textDraft.wrappedValue == nil,
              !stage.colorPicking.wrappedValue else { return false }
        return canPan
    }

    // A full-screen Space transition can leave the app's Close menu item
    // disabled even after this window receives keys. Use the native close
    // action so the delegate can still protect unsaved work.
    func handleCloseKey(_ event: NSEvent, target: NSWindow?) -> Bool {
        guard event.type == .keyDown,
              event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
              event.charactersIgnoringModifiers?.lowercased() == "w",
              let window, window.isKeyWindow, window.styleMask.contains(.closable),
              target === window,
              window.attachedSheet == nil, NSApp.modalWindow == nil,
              !(window.firstResponder is NSText),
              (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return false }
        if !event.isARepeat { window.performClose(nil) }
        return true
    }

    func handlePanKey(_ event: NSEvent) -> Bool {
        if event.type == .keyDown, event.keyCode == 53, isPanning || spaceHeld {
            cancelPan()
            return true
        }
        guard event.keyCode == 49 else { return false }
        if event.type == .keyUp {
            guard spaceHeld else { return false }
            spaceHeld = false
        } else {
            if spaceHeld { return true }
            guard !event.isARepeat, event.modifierFlags.isDisjoint(with: [.command, .control, .option]),
                  !(window?.firstResponder is NSText), acceptsPan else { return false }
            spaceHeld = true
        }
        surface.refreshCursor()
        return true
    }

    @discardableResult
    func beginPan(_ event: NSEvent) -> Bool {
        guard acceptsPan, !isPanning else { return false }
        pan = (event.buttonNumber, event.locationInWindow)
        surface.refreshCursor(at: event.locationInWindow)
        return true
    }

    func dragPan(_ event: NSEvent) {
        guard let pan, event.buttonNumber == pan.button else { return }
        // Track deltas in window points. The document moves under the mouse,
        // and reversing at an edge should move immediately, even at 800%.
        let point = event.locationInWindow
        let proposed = contentView.bounds.offsetBy(dx: pan.point.x - point.x, dy: pan.point.y - point.y)
        self.pan = (pan.button, point)
        contentView.scroll(to: contentView.constrainBoundsRect(proposed).origin)
        reflectScrolledClipView(contentView)
    }

    func endPan(_ event: NSEvent) {
        guard pan?.button == event.buttonNumber else { return }
        dragPan(event)
        pan = nil
        if window?.isKeyWindow == true, !surface.visibleRect.contains(surface.convert(event.locationInWindow, from: nil)) {
            NSCursor.arrow.set()
        } else {
            surface.refreshCursor(at: event.locationInWindow)
        }
    }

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
        if (spaceHeld || isPanning) && !acceptsPan { cancelPan() }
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
        // Compact film mode uses a smaller fit inset. Do not introduce a
        // scroll range (or clip a portrait image) at Fit to Window.
        let filmFit = stage.backgroundPanelOpen && stage.zoom.wrappedValue == nil && level == stage.fit
        let next = EditorZoomLayout(pixels: crop.size, viewport: visible.size, density: stage.displayScale,
                                    level: level, gutter: filmFit ? 16 : 44)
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
              let geometry, !surface.isDraggingMark, !isPanning, window?.attachedSheet == nil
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

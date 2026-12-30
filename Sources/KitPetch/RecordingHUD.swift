import AppKit
import QuartzCore

/// Separate, tightly sized windows let clicks in the gaps reach the underlying app.
/// Bringing up the tools must never activate KitPetch or move keyboard focus.
@MainActor
private final class RecordingControlPanel: CaptureOverlayPanel {
    private(set) var presented = false
    private var generation = 0
    private var dragOrigin: (point: CGPoint, frame: CGRect)?
    var drag: ((CGRect) -> Void)?
    var tracking: ((Bool) -> Void)?
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(_ view: NSView) {
        super.init(contentRect: view.bounds, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        isMovable = false
        isRestorable = false
        isExcludedFromWindowsMenu = true
        hidesOnDeactivate = false
        worksWhenModal = true
        level = .init(rawValue: NSWindow.Level.statusBar.rawValue + 3)
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        animationBehavior = .none
        hasShadow = true
        contentView = view
        view.wantsLayer = true
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            tracking?(true)
            if drag != nil, let hit = contentView?.hitTest(event.locationInWindow) {
                var target: NSView? = hit
                while let item = target, !(item is NSButton) { target = item.superview }
                if target == nil {
                    dragOrigin = (NSEvent.mouseLocation, frame)
                    return
                }
            }
            super.sendEvent(event)
            // NSButton may consume its own mouse-up in a nested tracking loop.
            if NSEvent.pressedMouseButtons & 1 == 0 { tracking?(false) }
            return
        }
        if event.type == .leftMouseDragged, let origin = dragOrigin {
            let point = NSEvent.mouseLocation
            drag?(origin.frame.offsetBy(dx: point.x - origin.point.x, dy: point.y - origin.point.y))
            return
        }
        if event.type == .leftMouseUp {
            tracking?(false)
            if dragOrigin != nil { dragOrigin = nil; return }
        }
        super.sendEvent(event)
    }

    func display(_ rect: CGRect?, above: Bool = false, animated: Bool = true) {
        let show = rect != nil
        if let rect, frame != rect { setFrame(rect, display: true) }
        if show == presented && (show ? isVisible : (animated || !isVisible)) { return }
        presented = show
        generation += 1
        let token = generation
        ignoresMouseEvents = !show
        if show {
            orderFrontRegardless()
            if let rect, frame != rect { setFrame(rect, display: true) }
        } else {
            dragOrigin = nil
        }
        guard animated, let layer = contentView?.layer else {
            contentView?.layer?.removeAnimation(forKey: "recording.fold")
            if !show { orderOut(nil) }
            return
        }
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let motion = CAAnimationGroup()
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = show ? 0 : 1
        fade.toValue = show ? 1 : 0
        motion.animations = [fade]
        if !reduced {
            let move = CAKeyframeAnimation(keyPath: "transform.translation.y")
            let offset: CGFloat = above ? -12 : 12
            move.values = show ? [offset, -offset * 0.08, 0] : [0, offset]
            let scale = CAKeyframeAnimation(keyPath: "transform.scale")
            scale.values = show ? [0.91, 1.0, 1.0] : [1.0, 0.93]
            motion.animations?.append(contentsOf: [move, scale])
        }
        motion.duration = reduced ? 0.1 : show ? 0.26 : 0.17
        motion.timingFunction = CAMediaTimingFunction(name: show ? .easeOut : .easeIn)
        motion.fillMode = .forwards
        motion.isRemovedOnCompletion = show
        CATransaction.begin()
        if !show {
            CATransaction.setCompletionBlock { [weak self] in
                Task { @MainActor in
                    guard let self, self.generation == token else { return }
                    self.orderOut(nil)
                    self.contentView?.layer?.removeAnimation(forKey: "recording.fold")
                }
            }
        }
        layer.add(motion, forKey: "recording.fold")
        CATransaction.commit()
    }
}

@MainActor
final class RecordingHUD {
    let output: RecordingInkOutput?
    let ink: RecordingInkController
    let controls: RecordingControls
    private let main, tools, detail, style, capsule: RecordingControlPanel
    var historyLevel: NSWindow.Level { .init(rawValue: main.level.rawValue + 1) }
    private var panels: [RecordingControlPanel] { [main, tools, detail, style, capsule] }
    private let layout: RecordingLayout
    private let anchor: RecordingLayout.Anchor
    private let capsuleFrame: CGRect
    private let pillAnimator = ShelfAnimator()
    private var pillPose: ShelfPose?
    private var pillHovered = false
    private var menu: Bool { anchor.host == .menu }
    private var manualFrame: CGRect?
    private var above: Bool?
    private var toolsOpen = false
    private var expanded: Bool
    private var hidden = false
    private var closed = false
    private var phase: CapturePhase
    private var fold = RecordingFoldDeadline()
    private var timer: Timer?
    private var trackingMenu = false
    private var pressing = false

    init(screen: NSScreen, selection: CGRect, strip: CaptureStrip?, placement: RecordingPlacement,
         pixels: PresentationPixels? = nil) {
        let geometry = RecordingLayout(display: ShelfGeometry(screen), visible: screen.visibleFrame,
                                       selection: selection)
        layout = geometry
        phase = strip?.state.phase ?? .running
        output = strip == nil ? nil : RecordingInkOutput()
        ink = RecordingInkController(frame: selection, output: output, pixels: pixels)
        let bars = RecordingControls(strip: strip, ink: ink)
        controls = bars
        let host = geometry.anchor(mode: placement, fixed: RecordingControls.mainSize(menu: false),
                                   menu: RecordingControls.mainSize(menu: strip != nil), tools: bars.tools.frame.size,
                                   reserve: bars.details.frame.size)
        anchor = host
        expanded = host.host != .menu || strip == nil
        toolsOpen = strip == nil
        let shelfVisible = NSApp.windows.contains { $0 is ShelfPanel && $0.isVisible && $0.screen == screen }
        // Keep the same centre even when switching between pointer and pen.
        let reserveSize = strip == nil
            ? geometry.presentationPose(contentWidth: bars.presentationWidth(pencil: true), hovering: false).size
            : bars.capsule.frame.size
        capsuleFrame = geometry.capsule(size: reserveSize, shelfVisible: shelfVisible)
        main = RecordingControlPanel(bars.main)
        tools = RecordingControlPanel(bars.tools)
        detail = RecordingControlPanel(bars.details)
        style = RecordingControlPanel(bars.style)
        capsule = RecordingControlPanel(bars.capsule)
        capsule.hasShadow = false
        if host.draggable {
            main.drag = { [weak self] frame in
                self?.manualFrame = frame
                self?.redraw()
            }
        }
        for panel in panels {
            if strip == nil { panel.collectionBehavior.insert(.auxiliary) }
            panel.tracking = { [weak self] down in
                self?.pressing = down
                self?.fold = RecordingFoldDeadline()
            }
        }
        bars.onTracking = { [weak self] active in
            self?.trackingMenu = active
            self?.fold = RecordingFoldDeadline()
        }
        bars.onPresentationHover = { [weak self] inside in
            guard let self, !self.hidden, !self.closed, self.pillHovered != inside else { return }
            self.pillHovered = inside
            self.updatePresentationPill()
        }
        bars.onToggleMenu = { [weak self] in self?.toggleMenu() }
        bars.onFold = { [weak self] in self?.collapse() }
        bars.onToggleInk = { [weak self] in self?.toggleTools() }
        bars.onChange = { [weak self] in self?.redraw() }
        ink.onChange = { [weak self] in self?.refreshTools() }
        ink.onExit = { [weak self] in
            guard let self else { return }
            if self.controls.detail != nil {
                self.controls.dismissDetail()
                self.redraw()
            } else if self.toolsOpen { self.toggleTools() }
        }
        if strip == nil {
            ink.onExit = { [weak self] in self?.controls.onEndPresentation?() }
        }
        if phase == .running { ink.show() }
        redraw()
    }

    func changePhase(_ value: CapturePhase) {
        guard !closed, value != phase else { return }
        let starting = phase == .starting
        phase = value
        if value == .running && starting { ink.show() }
        if value == .paused || value == .saving {
            controls.cancelTracking()
            controls.dismissDetail()
        }
        if value == .paused || value == .running { ink.setPaused(value == .paused) }
        if value == .saving { ink.setHidden(true) }
        redraw()
    }

    func setHidden(_ value: Bool) {
        guard !closed, hidden != value else { return }
        hidden = value
        if value { controls.cancelTracking() }
        ink.setHidden(value || phase == .saving)
        redraw(animated: false)
    }

    func usePointer() {
        guard !closed else { return }
        ink.enabled = false
        controls.dismissDetail()
        redraw()
    }

    func reveal() {
        guard !closed else { return }
        fold = RecordingFoldDeadline()
        if !expanded { toggleMenu() }
        else { redraw(animated: false) }
        // Reassert z-order on an explicit reveal, even if the controls were
        // already expanded. These nonactivating panels never take keyboard focus.
        if ink.isPresentation && !hidden {
            for panel in panels where panel.presented { panel.orderFrontRegardless() }
        }
    }

    private func toggleMenu() {
        guard menu, !closed else { return }
        if expanded { collapse(); return }
        manualFrame = nil
        expanded = true
        redraw()
    }

    private func collapse() {
        guard menu, expanded else { return }
        expanded = false
        controls.dismissDetail()
        // The pen stays usable while the user draws away from the controls.
        redraw()
    }

    private func toggleTools() {
        guard !closed, phase == .running else { return }
        toolsOpen.toggle()
        controls.dismissDetail()
        ink.enabled = toolsOpen
        redraw()
    }

    private func refreshTools() {
        guard !closed else { return }
        controls.refresh(menu: menu, expanded: expanded, above: above ?? false, toolsOpen: toolsOpen,
                         draggable: anchor.draggable)
    }

    private func updatePresentationPill() {
        let width = controls.presentationWidth(pencil: ink.enabled)
        let target = layout.presentationPose(contentWidth: width, hovering: pillHovered)
        pillAnimator.move(capsule, from: pillPose ?? target, to: target, geometry: layout.display) { [weak self] pose in
            guard let self, !hidden, !closed else { return }
            pillPose = pose
            let frame = layout.presentationFrame(size: pillAnimator.windowSize(pose), centerX: capsuleFrame.midX)
            capsule.display(frame, animated: false)
            let shadow = pose.elevation > 0.12
            if capsule.hasShadow != shadow { capsule.hasShadow = shadow }
            if shadow { capsule.invalidateShadow() }
        }
    }

    private func resetPresentationPill() {
        pillAnimator.stop()
        pillHovered = false
        pillPose = nil
        capsule.hasShadow = false
    }

    private func redraw(animated: Bool = true) {
        guard !closed else { return }
        let show = !hidden && expanded
        let pens = show && toolsOpen && phase == .running
        let brush = controls.detail == .style
        let size = brush ? controls.style.frame.size : controls.details.frame.size
        let reserve = CGSize(width: max(controls.style.frame.width, controls.details.frame.width),
                             height: max(controls.style.frame.height, controls.details.frame.height))
        let frames = layout.stack(at: manualFrame ?? anchor.frame, tools: controls.tools.frame.size,
                                  detail: size, reserve: reserve, annotating: pens, previous: above)
        above = frames.above
        refreshTools()
        if menu && !hidden && ink.isPresentation {
            updatePresentationPill()
        } else {
            if ink.isPresentation { resetPresentationPill() }
            capsule.display(menu && !hidden ? capsuleFrame : nil, animated: animated)
        }
        main.display(show ? frames.main : nil, animated: animated)
        tools.display(pens ? frames.tools : nil, above: frames.above, animated: animated)
        // Switching palettes replaces one panel immediately instead of briefly stacking both.
        let more = pens && controls.detail == .more
        let color = pens && brush
        detail.display(more ? frames.detail : nil, above: frames.above, animated: animated && !color)
        style.display(color ? frames.detail : nil, above: frames.above, animated: animated && !more)
        if ink.isPresentation {
            let occupied = [main, tools, detail, style].filter(\.presented).reduce(CGRect.null) { $0.union($1.frame) }
            ink.avoidPresentationControls(occupied)
        }
        if menu && show {
            if timer == nil {
                fold = RecordingFoldDeadline()
                let watch = Timer(timeInterval: 0.08, repeats: true) { [weak self] watch in
                    MainActor.assumeIsolated {
                        guard let self else { watch.invalidate(); return }
                        self.checkMouse()
                    }
                }
                RunLoop.main.add(watch, forMode: .common)
                timer = watch
                checkMouse()
            }
        } else {
            timer?.invalidate()
            timer = nil
        }
    }

    func checkMouse(at time: TimeInterval = ProcessInfo.processInfo.systemUptime,
                    mouse: CGPoint = NSEvent.mouseLocation) {
        guard !closed, !hidden, menu, expanded else { return }
        if pressing && NSEvent.pressedMouseButtons & 1 == 0 { pressing = false }
        let inside = panels.contains { $0.presented && $0.frame.contains(mouse) }
        if fold.shouldFold(at: time, occupied: inside || pressing || trackingMenu) {
            collapse()
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        resetPresentationPill()
        controls.cancelTracking()
        timer?.invalidate()
        timer = nil
        ink.close()
        for panel in panels {
            panel.display(nil, animated: false)
            panel.close()
        }
    }
}

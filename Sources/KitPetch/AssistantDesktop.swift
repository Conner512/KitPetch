import AppKit
import Combine

@MainActor private final class FanPanel: NSPanel {
    override var canBecomeKey: Bool { contentView is FanStage }
    override var canBecomeMain: Bool { false }

    init(side: CGFloat, systemShadow: Bool) {
        super.init(contentRect: CGRect(x: 0, y: 0, width: side, height: side), styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        isFloatingPanel = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isRestorable = false
        isExcludedFromWindowsMenu = true
        hasShadow = systemShadow
        acceptsMouseMovedEvents = true
        animationBehavior = .none
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    }

    // The transparent half of a docked panel may extend past the menu bar
    // or onto the adjoining display. Its visible half stays inside the frame.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    func place(_ p: CGPoint) {
        setFrameOrigin(CGPoint(x: (p.x - frame.width / 2).rounded(), y: (p.y - frame.height / 2).rounded()))
    }
}

/// The soft shadow extends outside the selectable sectors. Its own window
/// ignores clicks so even that fringe remains usable by the app underneath.
@MainActor final class FanShadow: NSView {
    weak var fan: FanView?
    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.current?.cgContext.clear(bounds)
        guard let fan else { return }
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        FanArt.drawElevation(fan.frameState, at: bounds.center, dark: dark)
    }
}

@MainActor private final class FanLauncher: NSView {
    weak var desktop: AssistantDesktop?
    weak var surface: NativeLiquid?
    private var start: CGPoint? { didSet { updateGlass() } }
    private var origin = CGPoint.zero
    private var dragging = false
    private var hover = false { didSet { updateGlass() } }
    private func updateGlass() {
        var frame = FanFrame()
        frame.hubHover = hover ? 1 : 0
        frame.pressed = start == nil ? nil : FanFrame.center
        surface?.update(frame)
        needsDisplay = true
    }

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 52, height: 52))
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("展开扇形菜单")
        toolTip = "单击展开 · 拖动自由放置 · 靠边展开半圆 · 右键打开助手设置"
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self))
    }
    required init?(coder: NSCoder) { nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func accessibilityPerformPress() -> Bool { desktop?.open(); return true }
    override func mouseEntered(with event: NSEvent) { hover = true }
    override func mouseExited(with event: NSEvent) { hover = false }
    override func rightMouseDown(with event: NSEvent) { desktop?.settings() }

    override func mouseDown(with event: NSEvent) {
        guard let panel = window as? FanPanel, desktop?.canDrag == true else { return }
        start = NSEvent.mouseLocation
        origin = panel.frame.center
        dragging = false
        needsDisplay = true
    }
    override func mouseDragged(with event: NSEvent) {
        guard let start, desktop?.canDrag == true else { return }
        let p = NSEvent.mouseLocation
        if p.distance(start) > 4 { dragging = true }
        if dragging { (window as? FanPanel)?.place(origin + (p - start)) }
    }
    override func mouseUp(with event: NSEvent) {
        guard let start else { return }
        self.start = nil
        needsDisplay = true
        if dragging { desktop?.drop(origin + (NSEvent.mouseLocation - start), pointer: NSEvent.mouseLocation) }
        else if bounds.contains(convert(event.locationInWindow, from: nil)) { desktop?.open() }
    }
    func reset() {
        dragging = false
        start = nil
        hover = false
    }
    override func draw(_ dirtyRect: NSRect) {
        FanArt.launcher(at: bounds.center, radius: 21, hover: hover ? 1 : 0, pressed: start != nil,
                        dark: effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
    }
}

/// Persist a display-relative drop point, not a global window origin. A snapped
/// point is stored on the edge so a resolution change cannot unstick it.
struct AssistantPosition: Codable {
    static let key = "assistant.position"
    var display: String
    var fraction: CGPoint

    init(display: String, placement: FanPlacement, frame: CGRect) {
        self.display = display
        var point = placement.center
        if let edge = placement.dockedEdge { point = point - edge.normal * FanPlacement.inset }
        fraction = CGPoint(x: (point.x - frame.minX) / frame.width, y: (point.y - frame.minY) / frame.height)
    }

    static func resolve(_ position: Self?, displays: [(id: String, frame: CGRect)]) -> (String, CGRect, FanPlacement)? {
        guard let screen = displays.first(where: { $0.id == position?.display }) ?? displays.first,
              !screen.frame.isEmpty else { return nil }
        let f = screen.frame
        let p = position?.fraction ?? CGPoint(x: 1, y: 0.28)
        let drop = CGPoint(x: f.minX + p.x * f.width, y: f.minY + p.y * f.height)
        return (screen.id, f, FanPlacement(drop: drop, in: f))
    }

    static func tray(size: CGSize, beside menu: CGRect, in screen: CGRect) -> CGRect {
        let frame = screen.insetBy(dx: 6, dy: 6)
        let size = CGSize(width: min(size.width, frame.width), height: min(size.height, frame.height))
        let x = min(max(frame.minX, menu.midX - size.width / 2), frame.maxX - size.width)
        let y = min(max(frame.minY, menu.midY - size.height / 2), frame.maxY - size.height)
        let origins = [CGPoint(x: x, y: menu.minY - size.height - 12),
                       CGPoint(x: x, y: menu.maxY + 12),
                       CGPoint(x: menu.minX - size.width - 12, y: y),
                       CGPoint(x: menu.maxX + 12, y: y)]
        let choices = origins.map { CGRect(origin: $0, size: size) }
        if let fit = choices.first(where: { frame.contains($0) }) { return fit }
        // Small displays may only have enough space for a narrower scrolling strip.
        let left = menu.minX - frame.minX
        let right = frame.maxX - menu.maxX
        let width = min(size.width, max(0, max(left, right) - 12))
        return CGRect(x: left > right ? frame.minX : frame.maxX - width, y: y, width: width, height: size.height)
    }
}

/// One shared launcher, with nonactivating windows so the target of a paste
/// or window capture is still the user's application after the menu closes.
@MainActor final class AssistantDesktop {
    private let dot = FanPanel(side: 52, systemShadow: true)
    private let menu = FanPanel(side: 424, systemShadow: false)
    private let shadow = FanPanel(side: 424, systemShadow: false)
    private let tray = FanPanel(side: 1, systemShadow: true)
    private let launcher = FanLauncher()
    private let defaults: UserDefaults
    private let panels: ImagePanels
    private var placement: FanPlacement?
    private var visibleFrame = CGRect.zero
    private var slide: Timer?
    private var monitors = [AnyCancellable]()
    var fan: FanView? { (menu.contentView as? FanStage)?.fan }
    private var preferences = AssistantPreferences()
    private var suppressed = false
    private static let lastLevelKey = "assistant.lastLevel"
    var onShortcut: ((ShortcutAction) -> Void)?
    var onSettings: (() -> Void)?
    fileprivate var canDrag: Bool { slide == nil && dot.isVisible && fan == nil }
    var shouldShow: Bool { preferences.enabled && !suppressed }
    var openingLevel: Int { preferences.openingLevel(last: defaults.integer(forKey: Self.lastLevelKey)) }
    var anchor: CGPoint? { dot.isVisible ? dot.frame.center : menu.isVisible ? menu.frame.center : nil }
    var windowIDs: Set<CGWindowID> { CaptureWindowID.collect([dot, menu, shadow, tray]) { _ in true } }

    init(defaults: UserDefaults, panels: ImagePanels) {
        self.defaults = defaults
        self.panels = panels
        launcher.wantsLayer = true
        launcher.desktop = self
        let container = NSView(frame: launcher.bounds)
        let surface = NativeLiquid(frame: container.bounds)
        launcher.surface = surface
        container.addSubview(surface)
        container.addSubview(launcher)
        dot.contentView = container
        dot.title = "KitPetch 助手圆点"
        menu.title = "KitPetch 助手菜单"
        shadow.ignoresMouseEvents = true
        shadow.title = "KitPetch 助手阴影"
        shadow.contentView = FanShadow(frame: CGRect(origin: .zero, size: shadow.frame.size))
        tray.title = "已收起的贴图"
        panels.assistantAnchor = { [weak self] in self?.anchor }
        panels.onCollapsedPinsChanged = { [weak self] in self?.refreshTray() }
    }

    func configure(_ prefs: AssistantPreferences, capturing: Bool) {
        let changed = preferences != prefs
        if changed || capturing { hide() }
        preferences = prefs
        suppressed = capturing
        if !prefs.pages.indices.contains(defaults.integer(forKey: Self.lastLevelKey)) {
            defaults.removeObject(forKey: Self.lastLevelKey)
        }
        if shouldShow && anchor == nil { reposition() }
    }

    private func id(_ screen: NSScreen) -> String {
        RecentCaptureRegion.Display.current(screen)?.uuid ?? screen.localizedName
    }

    func reposition() {
        reposition(on: NSScreen.screens.map { (id($0), $0.visibleFrame) })
    }

    func reposition(on displays: [(id: String, frame: CGRect)]) {
        hide()
        guard shouldShow else { return }
        let last = defaults.data(forKey: AssistantPosition.key).flatMap { try? JSONDecoder().decode(AssistantPosition.self, from: $0) }
        guard let (display, frame, resolved) = AssistantPosition.resolve(last, displays: displays) else { return }
        visibleFrame = frame
        placement = resolved
        if let last, display != last.display { savePosition(display, resolved) }
        dot.place(resolved.center)
        dot.orderFrontRegardless()
    }

    private func savePosition(_ display: String, _ placement: FanPlacement) {
        let value = AssistantPosition(display: display, placement: placement, frame: visibleFrame)
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: AssistantPosition.key) }
    }

    func hide() {
        unwatch()
        slide?.invalidate()
        slide = nil
        if let fan {
            defaults.set(fan.level, forKey: Self.lastLevelKey)
            fan.onClose = nil
            fan.onVisibility = nil
        }
        tray.orderOut(nil)
        tray.contentView = nil
        menu.orderOut(nil)
        shadow.orderOut(nil)
        menu.contentView = nil
        dot.orderOut(nil)
        launcher.reset()
    }

    fileprivate func drop(_ p: CGPoint, pointer: CGPoint) {
        // At a shared edge, prefer the display under the pointer.
        guard canDrag, let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) })
            ?? NSScreen.screens.first(where: { $0.frame.contains(p) }) ?? dot.screen ?? NSScreen.screens.first else { return }
        visibleFrame = screen.visibleFrame
        let resolved = FanPlacement(drop: p, in: visibleFrame)
        placement = resolved
        savePosition(id(screen), resolved)
        settle(at: resolved.center)
    }

    private func settle(at end: CGPoint) {
        slide?.invalidate()
        slide = nil
        let start = dot.frame.center
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, start.distance(end) > 1 else {
            dot.place(end)
            return
        }
        let begin = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 1.0 / 90, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.slide === timer else { timer.invalidate(); return }
                let t = (ProcessInfo.processInfo.systemUptime - begin) / 0.09
                self.dot.place(start.mix(end, Motion.ease(t)))
                if t >= 1 { timer.invalidate(); self.slide = nil }
            }
        }
        slide = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func open() {
        guard canDrag, let placement else { return }
        let view = FanView(frame: CGRect(origin: .zero, size: menu.frame.size))
        view.pages = preferences.pages
        view.fanLayout = placement.layout
        view.onClose = { [weak self] action in self?.finish(action) }
        view.onContext = { [weak self] _, _ in self?.settings() }
        view.onVisibility = { [weak self] opacity in self?.tray.alphaValue = opacity }
        watch()
        menu.contentView = FanStage(view)
        menu.place(dot.frame.center)
        if let elevation = shadow.contentView as? FanShadow {
            elevation.fan = view
            view.elevation = elevation
            shadow.place(dot.frame.center)
            shadow.orderFrontRegardless()
        }
        menu.orderFrontRegardless()
        menu.makeKey()
        menu.makeFirstResponder(view)
        tray.alphaValue = 0
        refreshTray()
        view.present(level: openingLevel)
        dot.orderOut(nil)
    }

    private func refreshTray() {
        tray.orderOut(nil)
        tray.contentView = nil
        guard menu.isVisible, panels.hasCollapsedPins, let placement else { return }
        let strip = panels.pinStrip { [weak self] in self?.fan?.dismiss() }
        let bounds = placement.layout.bounds.offsetBy(dx: menu.frame.midX, dy: menu.frame.midY)
        let frame = AssistantPosition.tray(size: strip.frame.size, beside: bounds, in: visibleFrame)
        guard frame.width > 0 else { return }
        tray.setFrame(frame, display: false)
        tray.contentView = strip
        tray.orderFrontRegardless()
    }

    private func finish(_ action: AssistantAction?) {
        guard fan != nil else { return }
        hide()
        // The callback synchronously enters the normal shortcut route, which
        // can suppress the launcher before its next frame is drawn.
        if let shortcut = action?.shortcut { onShortcut?(shortcut) }
        if shouldShow && anchor == nil { dot.orderFrontRegardless() }
    }

    fileprivate func settings() {
        if fan != nil { finish(nil) }
        onSettings?()
    }

    private func watch() {
        unwatch()
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let m = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: { [weak self] _ in
            self?.fan?.dismiss()
        }) { monitors.append(AnyCancellable { NSEvent.removeMonitor(m) }) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: clicks.union(.keyDown), handler: { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 { self.fan?.dismiss(); return nil }
            } else if event.window !== self.menu && event.window !== self.tray && event.window !== self.dot {
                self.fan?.dismiss()
            }
            return event
        }) { monitors.append(AnyCancellable { NSEvent.removeMonitor(m) }) }
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.publisher(for: NSWorkspace.activeSpaceDidChangeNotification)
            .merge(with: workspace.publisher(for: NSWorkspace.screensDidSleepNotification))
            .sink { [weak self] _ in self?.finish(nil) }.store(in: &monitors)
    }

    private func unwatch() { monitors.removeAll() }
}

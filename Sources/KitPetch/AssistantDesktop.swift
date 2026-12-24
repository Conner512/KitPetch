import AppKit
import Combine

@MainActor private final class FanPanel: NSPanel {
    override var canBecomeKey: Bool { contentView is FanStage }
    override var canBecomeMain: Bool { false }

    private let baseSide: CGFloat

    init(side: CGFloat, systemShadow: Bool) {
        baseSide = side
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

    func place(_ p: CGPoint, scale: CGFloat? = nil) {
        // Even panel dimensions keep the dot and both menu windows concentric.
        let side = scale.map { ceil(baseSide * $0 / 2) * 2 } ?? frame.width
        let center = CGPoint(x: p.x.rounded(), y: p.y.rounded())
        setFrame(center.box(side), display: false)
    }
}

/// The soft shadow extends outside the selectable sectors. Its own window
/// ignores clicks so even that fringe remains usable by the app underneath.
@MainActor final class FanShadow: NSView {
    weak var fan: FanView?
    override func draw(_ dirtyRect: NSRect) {
        guard let fan else { return }
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        FanArt.draw(in: bounds, scale: fan.scale) {
            FanArt.drawElevation(fan.frameState, at: .zero, dark: dark)
        }
    }
}

@MainActor private final class FanLauncher: NSView {
    weak var desktop: AssistantDesktop?
    weak var surface: NativeLiquid?
    var scale: CGFloat = 1 { didSet { updateGlass() } }
    private var start: CGPoint? { didSet { updateGlass() } }
    private var origin = CGPoint.zero
    private var dragging = false
    private var hover = false { didSet { updateGlass() } }
    private func updateGlass() {
        var frame = FanFrame()
        frame.hubHover = hover ? 1 : 0
        frame.pressed = start == nil ? nil : FanFrame.center
        surface?.alphaValue = hover || start != nil || FanArt.requiresSolid ? 1 : 0.72
        surface?.update(frame, scale: scale)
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
        FanArt.draw(in: bounds, scale: scale) {
            FanArt.launcher(at: .zero, radius: FanLogic.resting, hover: hover ? 1 : 0, pressed: start != nil,
                            dark: effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
        }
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
        if let edge = placement.dockedEdge { point = point - edge.normal * (FanPlacement.inset * placement.scale) }
        fraction = CGPoint(x: (point.x - frame.minX) / frame.width, y: (point.y - frame.minY) / frame.height)
    }

    static func resolve(_ position: Self?, displays: [(id: String, frame: CGRect)],
                        scale: CGFloat = 1) -> (String, CGRect, FanPlacement)? {
        let usable = displays.filter { !$0.frame.isEmpty }
        guard let screen = usable.first(where: { $0.id == position?.display }) ?? usable.first else { return nil }
        let f = screen.frame
        let p = position?.fraction ?? CGPoint(x: 1, y: 0.28)
        let drop = CGPoint(x: f.minX + p.x * f.width, y: f.minY + p.y * f.height)
        return (screen.id, f, FanPlacement(drop: drop, in: f, scale: scale))
    }

    static func tray(size: CGSize, beside menu: CGRect, in screen: CGRect, scale: CGFloat = 1) -> CGRect {
        let frame = screen.insetBy(dx: 6 * scale, dy: 6 * scale)
        let gap = 12 * scale
        // Prefer below, then above the menu. On a small screen choose the
        // side with the most room and shrink the entire strip to fit.
        let spaces = [
            CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: menu.minY - gap - frame.minY),
            CGRect(x: frame.minX, y: menu.maxY + gap, width: frame.width, height: frame.maxY - menu.maxY - gap),
            CGRect(x: frame.minX, y: frame.minY, width: menu.minX - gap - frame.minX, height: frame.height),
            CGRect(x: menu.maxX + gap, y: frame.minY, width: frame.maxX - menu.maxX - gap, height: frame.height)
        ]
        guard size.width > 0, size.height > 0 else { return .zero }
        var result = CGRect.zero
        for space in spaces where space.size.width > 0 && space.size.height > 0 {
            let ratio = min(1, space.width / size.width, space.height / size.height)
            let w = size.width * ratio, h = size.height * ratio
            guard w > result.width else { continue }
            result = CGRect(x: min(max(space.minX, menu.midX - w / 2), space.maxX - w),
                            y: min(max(space.minY, menu.midY - h / 2), space.maxY - h),
                            width: w, height: h)
            if ratio == 1 { break }
        }
        return result
    }
}

/// One shared launcher, with nonactivating windows so the target of a paste
/// or window capture is still the user's application after the menu closes.
@MainActor final class AssistantDesktop {
    private let dot = FanPanel(side: 52, systemShadow: false)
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
    private var themeObserver: AnyCancellable?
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

    init(defaults: UserDefaults, panels: ImagePanels,
         themeNotifications: NotificationCenter = DistributedNotificationCenter.default()) {
        self.defaults = defaults
        self.panels = panels
        launcher.wantsLayer = true
        launcher.desktop = self
        let container = NSView(frame: launcher.bounds)
        let surface = NativeLiquid(frame: container.bounds)
        launcher.autoresizingMask = [.width, .height]
        surface.autoresizingMask = [.width, .height]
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
        themeObserver = themeNotifications
            .publisher(for: .init("AppleInterfaceThemeChangedNotification"))
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshDotAppearance() }
    }

    private func refreshDotAppearance() {
        // A nil NSWindow appearance inherits KitPetch's own override, which
        // may differ from macOS. Only the collapsed panel follows this choice.
        let mode = preferences.dotAppearance
        let system: Appearance = defaults.string(forKey: "AppleInterfaceStyle") == "Dark" ? .dark : .light
        let appearance = (mode == .system ? system : mode).value
        guard dot.appearance?.name != appearance?.name else { return }
        dot.appearance = appearance
        launcher.needsDisplay = true
    }

    func configure(_ prefs: AssistantPreferences, capturing: Bool) {
        let resizing = preferences.scale != prefs.scale
        let menuChanged = resizing || preferences.pages != prefs.pages || preferences.remember != prefs.remember
        if capturing || !prefs.enabled || (menuChanged && !canDrag) { hide() }
        preferences = prefs
        refreshDotAppearance()
        suppressed = capturing
        if !prefs.pages.indices.contains(defaults.integer(forKey: Self.lastLevelKey)) {
            defaults.removeObject(forKey: Self.lastLevelKey)
        }
        if shouldShow && (resizing || anchor == nil) { reposition() }
    }

    private func id(_ screen: NSScreen) -> String {
        RecentCaptureRegion.Display.current(screen)?.uuid ?? screen.localizedName
    }

    func reposition() {
        reposition(on: NSScreen.screens.map { (id($0), $0.visibleFrame) })
    }

    func reposition(on displays: [(id: String, frame: CGRect)]) {
        guard shouldShow else { hide(); return }
        // Keep the visible launcher on screen while the settings slider moves.
        if !canDrag { hide() }
        let last = defaults.data(forKey: AssistantPosition.key).flatMap { try? JSONDecoder().decode(AssistantPosition.self, from: $0) }
        guard let (_, frame, resolved) = AssistantPosition.resolve(
            last, displays: displays, scale: preferences.scale
        ) else { hide(); return }
        visibleFrame = frame
        placement = resolved
        // A display can disappear briefly during a mode switch. Only a drag
        // should replace the saved display and drop point, never a fallback.
        dot.place(resolved.center, scale: resolved.scale)
        launcher.scale = resolved.scale
        if !dot.isVisible { dot.orderFrontRegardless() }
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
        let resolved = FanPlacement(drop: p, in: visibleFrame, scale: preferences.scale)
        placement = resolved
        savePosition(id(screen), resolved)
        if launcher.scale != resolved.scale {
            dot.place(dot.frame.center, scale: resolved.scale)
            launcher.scale = resolved.scale
        }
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
        menu.place(dot.frame.center, scale: placement.scale)
        shadow.place(dot.frame.center, scale: placement.scale)
        let view = FanView(frame: CGRect(origin: .zero, size: menu.frame.size))
        view.scale = placement.scale
        view.pages = preferences.pages
        view.fanLayout = placement.layout
        view.onClose = { [weak self] action in self?.finish(action) }
        view.onContext = { [weak self] _, _ in self?.settings() }
        view.onVisibility = { [weak self] opacity in self?.tray.alphaValue = opacity }
        watch()
        menu.contentView = FanStage(view)
        if let elevation = shadow.contentView as? FanShadow {
            elevation.fan = view
            view.elevation = elevation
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
        guard menu.isVisible, panels.hasPins, let placement else { return }
        func makeStrip(_ scale: CGFloat) -> NSView {
            panels.pinStrip(scale: scale, onCommand: { [weak self] action in
                self?.fan?.selectPinCommand(action)
            }, onRestore: { [weak self] in self?.fan?.dismiss() })
        }
        let scale = placement.scale
        var strip = makeStrip(scale)
        let frame = AssistantPosition.tray(size: strip.frame.size, beside: placement.menuBounds,
                                           in: visibleFrame, scale: scale)
        guard frame.width > 0 else { return }
        if frame.width < strip.frame.width {
            strip = makeStrip(scale * frame.width / strip.frame.width)
        }
        tray.setFrame(frame, display: false)
        tray.contentView = strip
        tray.orderFrontRegardless()
    }

    private func finish(_ action: AssistantAction?) {
        guard fan != nil else { return }
        hide()
        // Both directions sample their anchor synchronously while the menu is closing.
        if shouldShow && (action == .collapsePins || action == .restorePins) { dot.orderFrontRegardless() }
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

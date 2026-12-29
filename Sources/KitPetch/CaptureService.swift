import AppKit
import ScreenCaptureKit
import CoreVideo

/// Some AppKit windows have a positive windowNumber outside the 32-bit
/// WindowServer ID space. A narrowing cast would trap (e.g. 0x1_0000_0000).
/// Never truncate to a different window's ID.
enum CaptureWindowID {
    static func checked(_ number: Int) -> CGWindowID? {
        guard number > 0 else { return nil }
        return CGWindowID(exactly: number)
    }

    static func fromInfo(_ row: [String: Any]) -> CGWindowID? {
        guard let number = row[kCGWindowNumber as String] as? NSNumber,
              let value = Int(exactly: number) else { return nil }
        return checked(value)
    }

    @MainActor static func collect(_ windows: [NSWindow], matching predicate: (NSWindow) -> Bool) -> Set<CGWindowID> {
        Set(windows.compactMap { window in
            guard predicate(window) else { return nil }
            return checked(window.windowNumber)
        })
    }
}

enum CaptureMode {
    case area, window, screen, screenText
    var usesArea: Bool { self == .area || self == .screenText }
}

enum CaptureGeometry {
    // AppKit mouse positions include the top edge of a nonflipped view.
    // CGRect.contains instead assigns that row to the display above it.
    static func containsMouse(_ point: CGPoint, in frame: CGRect) -> Bool {
        NSMouseInRect(point, frame, false)
    }

    // AppKit uses a bottom-left origin, ScreenCaptureKit a top-left origin.
    // Keep everything in points until converting the final output dimensions.
    static func flipped(_ rect: CGRect, height: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height)
    }

    static func selection(from start: CGPoint, to end: CGPoint, bounds: CGRect, scale: CGFloat) -> CGRect {
        let x1 = (start.x * scale).rounded() / scale, x2 = (end.x * scale).rounded() / scale
        let y1 = (start.y * scale).rounded() / scale, y2 = (end.y * scale).rounded() / scale
        return CGRect(x: min(x1, x2), y: min(y1, y2), width: abs(x2 - x1), height: abs(y2 - y1))
            .intersection(bounds)
    }

    static func pixels(_ size: CGSize, scale: CGFloat) -> CGSize {
        CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
    }
}

/// Only ownership and geometry from the existing shareable-content snapshot
/// are needed. A window's bounds don't prove it is opaque, so don't subtract
/// the bounds of front windows from potentially sensitive windows behind them.
struct CaptureWindowSource {
    let bundleID: String?
    let frame: CGRect
    var layer: Int = 0
    var onScreen = true

    static func owners(mode: CaptureMode, selected: String?, display: CGRect, screenSize: CGSize,
                       area: CGRect?, protecting excluded: Set<String> = [], windows: @autoclosure () -> [Self]) -> Set<String> {
        if mode == .window {
            guard let selected, !selected.isEmpty else { return [] }
            return [selected]
        }
        guard mode == .area || mode == .screen else { return [] }
        var region = display
        if mode == .area, let area, screenSize.width > 0, screenSize.height > 0 {
            // The selection is display-local, bottom-left based. SCDisplay
            // and SCWindow share global top-left coordinates. Scale only by
            // the bounds ratio, never by the Retina pixel density.
            let local = CaptureGeometry.flipped(area, height: screenSize.height)
            let x = display.width / screenSize.width, y = display.height / screenSize.height
            region = display.intersection(CGRect(x: display.minX + local.minX * x,
                                                 y: display.minY + local.minY * y,
                                                 width: local.width * x, height: local.height * y))
        }
        guard !region.isEmpty else { return [] }
        let protected = Set(excluded.map { $0.lowercased() })
        return Set(windows().compactMap { window in
            // An excluded app can have only a floating palette or popover
            // onscreen. Include it in the check even without a document window.
            guard window.onScreen, window.layer >= 0,
                  !window.frame.intersection(region).isEmpty,
                  let id = window.bundleID, !id.isEmpty,
                  window.layer == 0 || protected.contains(id.lowercased()) else { return nil }
            return id
        })
    }
}

@MainActor
final class CaptureService {
    private let defaults: UserDefaults
    private var captureTask: Task<Void, Never>?
    private var activePicker: CapturePicker?
    private var countdown: AreaCountdown?
    private(set) var privacy = CapturePrivacy()

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var canCancelSelectionForShortcut: Bool {
        guard let captureTask, !captureTask.isCancelled else { return false }
        if let countdown { return countdown.phase == .counting }
        // A nil picker means preparation. Keep the picker after confirmation
        // so a shortcut cannot interrupt a requested screenshot or composition.
        return activePicker?.isSelecting ?? true
    }

    @discardableResult
    func cancelSelectionForShortcut() -> Bool {
        guard canCancelSelectionForShortcut else { return false }
        if let countdown { countdown.cancel() }
        else if let activePicker { activePicker.cancel() }
        else { captureTask?.cancel() }
        return true
    }

    // The editor receives the unflattened window and its initial style only
    // during completion. Clipboard and saved files get the composed pixels.
    private(set) var windowComposition: WindowComposition?

    func capture(_ mode: CaptureMode, visibility: CaptureVisibility, windowStyle: WindowCaptureStyle = .transparent,
                 excluding excluded: Set<String> = [], delayKeys: HotKeys? = nil,
                 completion: @escaping (NSImage?, NSScreen?, String?) -> Void) {
        guard captureTask == nil else {
            completion(nil, nil, "正在截图，请先完成或取消当前选区。")
            return
        }
        privacy = CapturePrivacy()
        captureTask = Task { @MainActor in
            defer {
                windowComposition = nil
                privacy = CapturePrivacy()
                activePicker = nil
                captureTask = nil
            }
            do {
                // Let the menu and any previous preview finish dismissing.
                try await Task.sleep(for: .milliseconds(100))
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                try Task.checkCancellation()
                let screens = NSScreen.screens.compactMap { screen -> CaptureDisplay? in
                    let id = screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber
                    guard let display = content.displays.first(where: { $0.displayID == id?.uint32Value }) else { return nil }
                    return CaptureDisplay(screen: screen, display: display)
                }
                guard !screens.isEmpty else {
                    completion(nil, nil, "找不到可截取的显示器。请检查屏幕录制权限。")
                    return
                }
                let hidden = try visibility.panels.hiddenPreviews().union(visibility.controlWindows)
                let candidates = mode == .window ? windowsFrontToBack(content.windows.filter { !hidden.contains($0.windowID) }) : []
                guard mode != .window || !candidates.isEmpty else {
                    completion(nil, nil, "当前桌面没有可截取的窗口。")
                    return
                }
                let picker = CapturePicker()
                activePicker = picker
                guard let choice = await picker.choose(mode, screens: screens, windows: candidates,
                                                       recent: mode == .area ? RecentCaptureRegion.load(from: defaults) : nil,
                                                       includesBackground: windowStyle.mode != .transparent) else {
                    completion(nil, nil, nil)
                    return
                }
                if mode == .area, let rect = choice.area {
                    if choice.delay != .immediate {
                        let image = try await delayedScreenshot(choice, area: rect, visibility: visibility,
                                                                excluding: excluded, keys: delayKeys)
                        RecentCaptureRegion.remember(rect, on: choice.target.screen, defaults: defaults)
                        completion(image, choice.target.screen, nil)
                        return
                    }
                    RecentCaptureRegion.remember(rect, on: choice.target.screen, defaults: defaults)
                }
                // The selection panels must be gone before requesting a display frame.
                try await Task.sleep(for: .milliseconds(75))
                let screen = choice.target.screen
                let check: OcclusionCheck?
                let mask: CaptureVisibility.Mask?
                switch mode {
                case .window:
                    // A desktop-independent filter captures only the selected
                    // window. The app with keyboard focus can be unrelated.
                    guard let window = choice.window else { throw CaptureVisibility.Failure.previews }
                    try visibility.checkWindow(window.windowID)
                    mask = nil
                    privacy = CapturePrivacy(windowOwner: choice.window.flatMap(windowOwner))
                    check = nil
                case .area, .screen, .screenText:
                    (mask, check) = try await prepareDisplayCapture(choice, initial: content,
                                                                   excluding: excluded, visibility: visibility)
                }
                let image = try await screenshot(choice, mask: mask, check: check)
                if let check { privacy.record(check.result, for: check.candidates) }
                guard var background = windowStyle.background(for: mode, modifiers: choice.modifiers,
                                                              desktop: { .wallpaper },
                                                              load: { ShotBackground.cachedImage($0) }) else {
                    completion(image, screen, nil)
                    return
                }
                if background.style == .wallpaper {
                    guard let source = await DesktopWallpaper.current(on: screen) else {
                        completion(image, screen, "未能读取当前桌面壁纸，已保留原始窗口截图。")
                        return
                    }
                    background.useSource(from: source)
                }
                guard let result = background.applying(to: image) else {
                    completion(image, screen, "无法添加背景，已保留原始窗口截图。")
                    return
                }
                windowComposition = WindowComposition(original: image, background: background)
                completion(result, screen, nil)
            } catch let failure as AreaCountdown.Failure {
                completion(nil, nil, failure.localizedDescription)
            } catch let failure as CaptureVisibility.Failure {
                completion(nil, nil, Task.isCancelled ? nil : failure.localizedDescription)
            } catch {
                completion(nil, nil, Task.isCancelled ? nil : "截图失败，请确认窗口仍可见，并检查屏幕录制权限。")
            }
        }
    }

    private func windowOwner(_ window: SCWindow) -> String? {
        if let owner = window.owningApplication {
            if !owner.bundleIdentifier.isEmpty { return owner.bundleIdentifier }
            if let id = NSRunningApplication(processIdentifier: owner.processID)?.bundleIdentifier { return id }
        }
        guard let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, window.windowID) as? [[String: Any]],
              let row = rows.first(where: { CaptureWindowID.fromInfo($0) == window.windowID }),
              let value = row[kCGWindowOwnerPID as String] as? NSNumber,
              let pid = pid_t(exactly: value), pid > 0 else { return nil }
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
    }

    private func windowsFrontToBack(_ windows: [SCWindow]) -> [SCWindow] {
        let normal = windows.filter {
            $0.isOnScreen && $0.windowLayer == 0 && $0.frame.width > 1 && $0.frame.height > 1
        }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return normal }
        let lookup = Dictionary(normal.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
        return list.compactMap { row in
            guard let id = CaptureWindowID.fromInfo(row),
                  (row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue != 0 else { return nil }
            return lookup[id]
        }
    }

    private func delayedScreenshot(_ choice: CaptureChoice, area: CGRect, visibility: CaptureVisibility,
                                   excluding excluded: Set<String>, keys: HotKeys?) async throws -> NSImage {
        let screen = choice.target.screen
        guard let mode = RecentCaptureRegion.Display.current(screen) else { throw AreaCountdown.Failure.changed }
        let target = DelayedSelection(id: choice.target.display.displayID, frame: screen.frame,
                                      region: RecentCaptureRegion(display: mode, rect: area))
        try target.validate()
        let timer = AreaCountdown()
        countdown = timer
        defer { timer.finish(); countdown = nil }
        do {
            let global = area.offsetBy(dx: target.frame.minX, dy: target.frame.minY)
            try await timer.present(choice.delay, around: global, visible: screen.visibleFrame, keys: keys,
                                    abort: { [weak self] in self?.captureTask?.cancel() })
            try target.validate()
            guard CGPreflightScreenCaptureAccess() else { throw CocoaError(.fileReadNoPermission) }
            // Discard the picker's metadata. New windows, popovers, protected
            // apps and Finder surfaces may all have appeared during the delay.
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            try Task.checkCancellation()
            guard let display = content.displays.first(where: { $0.displayID == target.id }),
                  display.frame == choice.target.display.frame else { throw AreaCountdown.Failure.changed }
            try target.validate()
            let visibility = visibility.forDelayedAcquisition()
            let rules = excluded.union(visibility.currentExclusions())
            let (mask, check) = try displayFilter(choice, display: display, content: content,
                                                  excluding: rules, visibility: visibility, excludeControls: true)
            try timer.beginCapture()
            let image = try await screenshot(choice, mask: mask, check: check)
            try Task.checkCancellation()
            try target.validate()
            if let check { privacy.record(check.result, for: check.candidates) }
            return image
        } catch {
            if timer.invalidated { throw AreaCountdown.Failure.changed }
            throw error
        }
    }

    private func prepareDisplayCapture(_ choice: CaptureChoice, initial: SCShareableContent,
                                       excluding excluded: Set<String>, visibility: CaptureVisibility)
        async throws -> (CaptureVisibility.Mask, OcclusionCheck?) {
        let display = choice.target.display
        let rules = Set(excluded.map { $0.lowercased() })
        // The user can move a protected window while the picker is open.
        // Refresh after selection if the desktop or protected windows matter.
        let running = NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)
        let known = initial.applications.map(\.bundleIdentifier) + initial.windows.compactMap { $0.owningApplication?.bundleIdentifier }
        let possible = Set((running + known).filter {
            rules.contains($0.lowercased())
        })
        let content: SCShareableContent
        if possible.isEmpty && visibility.showDesktopIcons {
            content = initial
        } else {
            guard let current = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                  current.displays.contains(where: { $0.displayID == display.displayID && $0.frame == display.frame }) else {
                guard visibility.showDesktopIcons else { throw CaptureVisibility.Failure.desktop }
                privacy = CapturePrivacy(owners: possible)
                return (try visibility.mask(display: display, content: initial, excludeControls: false), nil)
            }
            content = current
        }
        return try displayFilter(choice, display: display, content: content,
                                 excluding: excluded, visibility: visibility, excludeControls: false)
    }

    private func displayFilter(_ choice: CaptureChoice, display: SCDisplay, content: SCShareableContent,
                               excluding excluded: Set<String>, visibility: CaptureVisibility, excludeControls: Bool)
        throws -> (CaptureVisibility.Mask, OcclusionCheck?) {
        let mask = try visibility.mask(display: display, content: content, excludeControls: excludeControls)
        let owners = CaptureWindowSource.owners(
            mode: choice.area == nil ? .screen : .area, selected: nil, display: display.frame,
            screenSize: choice.target.screen.frame.size, area: choice.area, protecting: excluded,
            windows: content.windows.map {
                CaptureWindowSource(bundleID: $0.owningApplication?.bundleIdentifier, frame: $0.frame,
                                    layer: $0.windowLayer, onScreen: $0.isOnScreen)
            })
        privacy = CapturePrivacy(owners: owners)
        return (mask, OcclusionCheck(candidates: privacy.candidates(in: excluded), display: display, content: content, mask: mask))
    }

    private func screenshot(_ choice: CaptureChoice, mask: CaptureVisibility.Mask?, check: OcclusionCheck?) async throws -> NSImage {
        let filter: SCContentFilter
        let config = SCStreamConfiguration()
        let screen = choice.target.screen
        let size: CGSize
        let area: CGRect?
        let scale: CGFloat
        if let window = choice.window {
            filter = SCContentFilter(desktopIndependentWindow: window)
            config.ignoreShadowsSingleWindow = true
            config.shouldBeOpaque = false
            config.backgroundColor = CGColor.clear
            if #available(macOS 14.2, *) { config.includeChildWindows = false }
            // Use the current window bounds and its own backing density. A
            // window may span a 1× and 2× screen while being picked.
            size = filter.contentRect.isEmpty ? window.frame.size : filter.contentRect.size
            let native = CGFloat(filter.pointPixelScale)
            scale = native.isFinite && native >= 1 ? native : screen.backingScaleFactor
            area = nil
        } else {
            guard let mask else { throw CaptureVisibility.Failure.previews }
            filter = mask.filter
            area = choice.area.map { CaptureGeometry.flipped($0, height: screen.frame.height) }
            size = area?.size ?? screen.frame.size
            scale = CaptureRaster.scale(filter: CGFloat(filter.pointPixelScale), backing: screen.backingScaleFactor)
        }
        let grid = StillCaptureGrid(size: size, area: area, scale: scale)
        grid.configure(config, wideGamut: screen.canRepresent(.p3))
        let captured = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        try mask?.desktop?.validate()
        guard let result = grid.extract(captured) else { throw CocoaError(.fileReadCorruptFile) }
        await check?.inspect(result, grid: grid, wideGamut: screen.canRepresent(.p3))
        return StillFormat.image(result, logicalSize: size)
    }
}

private struct CaptureDisplay {
    let screen: NSScreen
    let display: SCDisplay
}

private struct CaptureChoice {
    let target: CaptureDisplay
    let window: SCWindow?
    let area: CGRect?
    let modifiers: NSEvent.ModifierFlags
    var delay: AreaDelay = .immediate
}

// Nonactivating panels accept Esc while leaving the original application active.
// No event tap or global keyboard monitor is installed.
@MainActor
private final class CapturePicker: NSObject {
    private var panels: [PickerPanel] = []
    private var pending: CheckedContinuation<CaptureChoice?, Never>?

    var isSelecting: Bool { pending != nil }
    func cancel() { finish(nil) }

    func choose(_ mode: CaptureMode, screens: [CaptureDisplay], windows: [SCWindow],
                recent: RecentCaptureRegion?, includesBackground: Bool) async -> CaptureChoice? {
        await withCheckedContinuation { continuation in
            pending = continuation
            NotificationCenter.default.addObserver(self, selector: #selector(screenChanged),
                name: NSApplication.didChangeScreenParametersNotification, object: nil)
            for event in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.willSleepNotification] {
                NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(screenChanged),
                                                                  name: event, object: nil)
            }
            var recent = recent
            for output in screens {
                let screen = output.screen
                if mode == .area {
                    let panel = RegionPanel(displayFrame: screen.frame, screen: screen)
                    let state = CaptureProgress(tool: .area, video: .mp4)
                    let overlay = RegionSelectionView(screen: screen, state: state, recent: recent)
                    if overlay.hasSelection { recent = nil }
                    overlay.onStart = { [weak self, weak panel] in
                        for other in self?.panels ?? [] where other !== panel {
                            (other.contentView as? RegionSelectionView)?.clear()
                        }
                    }
                    overlay.onCancel = { [weak self] in self?.finish(nil) }
                    overlay.onConfirm = { [weak self, weak overlay] rect, _ in
                        guard let overlay else { return }
                        self?.finish(CaptureChoice(target: output, window: nil, area: rect, modifiers: [],
                                                   delay: overlay.captureDelay))
                    }
                    panels.append(panel)
                    panel.present(overlay)
                    continue
                }
                let panel = PickerPanel(displayFrame: screen.frame, screen: screen)
                let overlay = SelectionSurface(mode: mode, displayFrame: screen.frame, scale: screen.backingScaleFactor,
                                               displayName: screen.localizedName, windows: windows,
                                               includesBackground: includesBackground)
                overlay.onCancel = { [weak self] in self?.finish(nil) }
                overlay.onConfirm = { [weak self] window, area, modifiers in
                    self?.finish(CaptureChoice(target: output, window: window, area: area, modifiers: modifiers))
                }
                panels.append(panel)
                panel.present(overlay)
            }
            RegionPanel.focus(panels)
        }
    }

    @objc private func screenChanged() { finish(nil) }

    private func finish(_ choice: CaptureChoice?) {
        guard let pending else { return }
        self.pending = nil
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        for panel in panels {
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
        }
        panels.removeAll()
        pending.resume(returning: choice)
    }
}

/// Both pickers must receive the initial press over the menu bar or Dock.
/// Reserve the visible frame for the controls, never for the input surface.
class PickerPanel: CaptureOverlayPanel {
    convenience init(displayFrame: CGRect, screen: NSScreen?) {
        self.init(contentRect: CGRect(origin: .zero, size: displayFrame.size),
                  styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false, screen: screen)
        level = .screenSaver
        worksWhenModal = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        isMovable = false
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none
        isReleasedWhenClosed = false
        isRestorable = false
        isExcludedFromWindowsMenu = true
        setFrame(displayFrame, display: false)
    }

    func present(_ surface: NSView) {
        let displayFrame = frame
        contentView = surface
        orderFrontRegardless()
        // AppKit may adjust the frame during the initial Space/display handoff.
        if frame != displayFrame { setFrame(displayFrame, display: true) }
        makeFirstResponder(surface)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { contentView?.cancelOperation(sender) }
}

/// Immediate click and OCR tools only. Region screenshots use the adjustable
/// RegionSelectionView and never submit on mouse-up.
final class SelectionSurface: NSView {
    var onCancel: (() -> Void)?
    var onConfirm: ((SCWindow?, CGRect?, NSEvent.ModifierFlags) -> Void)?
    private let mode: CaptureMode
    private let displayFrame: CGRect
    private let displayName: String
    private let scale: CGFloat
    private let windows: [SCWindow]
    private let includesBackground: Bool
    private var start: CGPoint?
    private var selected: SCWindow?
    private var area: CGRect?
    private var inside = false
    private var tracking: NSTrackingArea?

    init(mode: CaptureMode, displayFrame: CGRect, scale: CGFloat, displayName: String,
         windows: [SCWindow], includesBackground: Bool) {
        self.mode = mode
        self.displayFrame = displayFrame
        self.displayName = displayName
        self.scale = scale
        self.windows = windows
        self.includesBackground = includesBackground
        super.init(frame: CGRect(origin: .zero, size: displayFrame.size))
        update(NSEvent.mouseLocation)
    }

    required init?(coder: NSCoder) { fatalError() }
    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 || (event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers == ".") {
            onCancel?()
        }
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: mode.usesArea ? .crosshair : .pointingHand) }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let region = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .inVisibleRect, .activeAlways],
                                    owner: self, userInfo: nil)
        tracking = region
        addTrackingArea(region)
    }

    private func update(_ position: CGPoint) {
        let frame = displayFrame
        inside = CaptureGeometry.containsMouse(position, in: frame)
        if mode == .window {
            let top = NSScreen.screens.first?.frame.maxY ?? frame.maxY
            let quartzPoint = CGPoint(x: position.x, y: top - position.y)
            selected = inside ? windows.first { $0.frame.contains(quartzPoint) } : nil
            area = selected.map {
                CaptureGeometry.flipped($0.frame, height: top)
                    .offsetBy(dx: -frame.minX, dy: -frame.minY).intersection(bounds)
            }
        } else if mode == .screen {
            area = inside ? bounds : nil
        }
        needsDisplay = true
    }

    override func mouseEntered(with event: NSEvent) { update(NSEvent.mouseLocation) }
    override func mouseExited(with event: NSEvent) { update(NSEvent.mouseLocation) }
    override func mouseMoved(with event: NSEvent) { if !mode.usesArea { update(NSEvent.mouseLocation) } }
    override func rightMouseDown(with event: NSEvent) { onCancel?() }
    override func mouseDown(with event: NSEvent) {
        start = convert(event.locationInWindow, from: nil)
        update(NSEvent.mouseLocation)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start, mode.usesArea else { return }
        area = CaptureGeometry.selection(from: start, to: convert(event.locationInWindow, from: nil),
                                         bounds: bounds, scale: scale)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard start != nil else { return }
        defer { start = nil }
        guard mode != .area else { return }
        if mode == .screenText {
            mouseDragged(with: event)
            guard let area, area.width >= 2, area.height >= 2 else {
                self.area = nil
                needsDisplay = true
                return
            }
            onConfirm?(nil, area, event.modifierFlags)
        } else {
            update(NSEvent.mouseLocation)
            guard inside, mode != .window || selected != nil else { return }
            onConfirm?(selected, nil, event.modifierFlags)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let highlight = area.flatMap { $0.isEmpty ? nil : $0 }
        ScrollOutline.drawSelection(highlight, in: bounds, dirty: dirtyRect, scale: scale)

        let labels = CaptureLabels()
        let title: String
        switch mode {
        case .area, .screenText:
            if let highlight {
                let pixels = CaptureGeometry.pixels(highlight.size, scale: scale)
                title = "\(Int(pixels.width)) × \(Int(pixels.height)) px"
            } else {
                title = labels(mode == .screenText ? "pickText" : "pickArea") + "  ·  Esc " + labels("cancel")
            }
        case .window:
            let instruction = selected == nil ? labels("pickWindow") :
                labels("clickToCapture") + "  " + (selected?.owningApplication?.applicationName ?? labels("window"))
            title = instruction + (includesBackground ? "  ·  ⇧ " + labels("transparent") : "") + "  ·  Esc " + labels("cancel")
        case .screen:
            title = labels("clickToCapture") + "  " + displayName + "  ·  Esc " + labels("cancel")
        }
        let font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        let style: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
        let label = title as NSString
        let size = label.size(withAttributes: style)
        let box: CGRect
        if mode.usesArea {
            let width = min(ceil(size.width) + 28, bounds.width - 8)
            let center = highlight?.midX ?? bounds.midX
            let x = max(4, min(center - width / 2, bounds.maxX - width - 4))
            let above = highlight.map { $0.maxY + 10 } ?? 56
            box = CGRect(x: x.rounded(), y: min(above, bounds.maxY - 50).rounded(), width: width, height: 34)
        } else {
            // Keep the prompt on the selected display even with a vertical
            // Dock or a very long display/application name.
            let visible = window?.screen.map {
                $0.visibleFrame.offsetBy(dx: -displayFrame.minX, dy: -displayFrame.minY).intersection(bounds)
            } ?? bounds
            let safe = visible.isEmpty ? bounds : visible
            let extent = CGSize(width: min(ceil(size.width) + 28, safe.width - 16), height: 34)
            box = CaptureBarPlacement.frame(size: extent, around: mode == .screen ? nil : highlight,
                                            visible: safe, gap: 12)
        }
        NSColor(white: 0.10, alpha: 0.89).setFill()
        NSBezierPath(roundedRect: box, xRadius: 17, yRadius: 17).fill()
        let text = CGRect(x: box.minX + 14, y: box.midY - size.height / 2, width: box.width - 28, height: ceil(size.height))
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingMiddle
        label.draw(in: text, withAttributes: style.merging([.paragraphStyle: paragraph]) { _, new in new })
    }
}

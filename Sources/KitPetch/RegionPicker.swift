import AppKit
import ScreenCaptureKit

enum RegionAction: Equatable {
    case manualScroll, automaticScroll, startRecording
}

/// The rectangle is in local AppKit points (origin at the display's bottom left).
/// The filter follows our process so controls opened *after* selection stay out.
struct CaptureRegion {
    let screen: NSScreen
    let display: SCDisplay
    let rect: CGRect
    let filter: SCContentFilter
    let action: RegionAction
    let recordingToolbar: RecordingToolbar?
    let capturedBundleIDs: Set<String>

    var screenRect: CGRect { rect.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY) }
}

struct RegionGeometry {
    let bounds: CGRect
    let scale: CGFloat
    static let minimum: CGFloat = 32
    var minimumSide: CGFloat = RegionGeometry.minimum

    enum Handle: CaseIterable {
        case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left

        var movesLeft: Bool { self == .left || self == .topLeft || self == .bottomLeft }
        var movesRight: Bool { self == .right || self == .topRight || self == .bottomRight }
        var movesTop: Bool { self == .top || self == .topLeft || self == .topRight }
        var movesBottom: Bool { self == .bottom || self == .bottomLeft || self == .bottomRight }

        func point(in rect: CGRect) -> CGPoint {
            CGPoint(x: movesLeft ? rect.minX : movesRight ? rect.maxX : rect.midX,
                    y: movesTop ? rect.maxY : movesBottom ? rect.minY : rect.midY)
        }
    }

    enum Drag: Equatable { case select, move, resize(Handle) }

    func action(at p: CGPoint, in rect: CGRect?) -> Drag {
        guard let rect else { return .select }
        for edge in Handle.allCases {
            let center = edge.point(in: rect)
            if abs(p.x - center.x) <= 7, abs(p.y - center.y) <= 7 { return .resize(edge) }
        }
        if rect.insetBy(dx: -4, dy: -4).contains(p) {
            if abs(p.x - rect.minX) <= 4 { return .resize(.left) }
            if abs(p.x - rect.maxX) <= 4 { return .resize(.right) }
            if abs(p.y - rect.minY) <= 4 { return .resize(.bottom) }
            if abs(p.y - rect.maxY) <= 4 { return .resize(.top) }
        }
        return rect.contains(p) ? .move : .select
    }

    private func aligned(_ x: CGFloat) -> CGFloat { (x * scale).rounded() / scale }

    func drag(_ action: Drag, from start: CGPoint, to end: CGPoint, original: CGRect) -> CGRect {
        let dx = aligned(end.x - start.x), dy = aligned(end.y - start.y)
        switch action {
        case .select:
            let point = CGPoint(x: min(bounds.maxX, max(bounds.minX, end.x)),
                                y: min(bounds.maxY, max(bounds.minY, end.y)))
            return CGRect(x: aligned(start.x), y: aligned(start.y),
                          width: aligned(point.x) - aligned(start.x),
                          height: aligned(point.y) - aligned(start.y)).standardized
        case .move:
            return CGRect(x: min(bounds.maxX - original.width, max(bounds.minX, original.minX + dx)),
                          y: min(bounds.maxY - original.height, max(bounds.minY, original.minY + dy)),
                          width: original.width, height: original.height)
        case .resize(let edge):
            let l = original.minX, r = original.maxX, b = original.minY, t = original.maxY
            let x1 = edge.movesLeft ? max(bounds.minX, min(l + dx, r - minimumSide)) : l
            let x2 = edge.movesRight ? min(bounds.maxX, max(r + dx, l + minimumSide)) : r
            let y1 = edge.movesBottom ? max(bounds.minY, min(b + dy, t - minimumSide)) : b
            let y2 = edge.movesTop ? min(bounds.maxY, max(t + dy, b + minimumSide)) : t
            return CGRect(x: x1, y: y1, width: x2 - x1, height: y2 - y1)
        }
    }

    func valid(_ rect: CGRect) -> Bool {
        bounds.contains(rect) && rect.width >= minimumSide && rect.height >= minimumSide
    }

    // Preserve the top left when possible. Slide inward rather than truncating
    // a requested size at the right/bottom of a display.
    func sized(_ original: CGRect, width: String, height: String) -> CGRect? {
        guard let w = Int(width), let h = Int(height), w > 0, h > 0 else { return nil }
        let size = CGSize(width: CGFloat(w) / scale, height: CGFloat(h) / scale)
        let rect = CGRect(x: min(original.minX, bounds.maxX - size.width),
                          y: max(bounds.minY, original.maxY - size.height),
                          width: size.width, height: size.height)
        return valid(rect) ? rect : nil
    }
}

@MainActor
final class RegionPicker: NSObject {
    private enum Failure: LocalizedError {
        case unavailable, busy, noFilter
        var errorDescription: String? {
            switch self {
            case .unavailable: "找不到可用的显示器。"
            case .busy: "请先完成当前选区。"
            case .noFilter: "未能排除 KitPetch 控件，请重新选择区域。"
            }
        }
    }

    private var panels: [RegionPanel] = []
    private var pending: CheckedContinuation<CaptureRegion?, Error>?
    private var request: Task<Void, Never>?
    private var session: UUID?

    func choose(state: CaptureProgress, hud: CaptureHUD) async throws -> CaptureRegion? {
        guard pending == nil else { throw Failure.busy }
        guard !NSScreen.screens.isEmpty else { throw Failure.unavailable }
        if Task.isCancelled { return nil }
        let token = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                session = token
                show(state: state, hud: hud)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if self?.session == token { self?.cancel() }
            }
        }
    }

    private func show(state: CaptureProgress, hud: CaptureHUD) {
        NotificationCenter.default.addObserver(self, selector: #selector(screenChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        for event in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.willSleepNotification,
                      NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(screenChanged(_:)),
                                                              name: event, object: nil)
        }
        for screen in NSScreen.screens {
            let frame = screen.frame
            let panel = RegionPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                    backing: .buffered, defer: false, screen: screen)
            panel.level = .screenSaver
            panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.isRestorable = false
            panel.isExcludedFromWindowsMenu = true
            panel.acceptsMouseMovedEvents = true
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.animationBehavior = .none
            panel.hasShadow = false
            panel.setFrame(frame, display: false)
            let localVisible = screen.visibleFrame.offsetBy(dx: -frame.minX, dy: -frame.minY)
            let surface = RegionSelectionView(size: frame.size, visible: localVisible,
                                              scale: screen.backingScaleFactor, state: state)
            surface.onCancel = { [weak self] in self?.cancel() }
            surface.onStart = { [weak self, weak panel] in
                for other in self?.panels ?? [] where other !== panel {
                    (other.contentView as? RegionSelectionView)?.clear()
                }
            }
            surface.onConfirm = { [weak self, weak surface] rect, action in
                self?.capture(rect: rect, screen: screen, action: action, toolbar: surface?.recordingToolbar, hud: hud)
            }
            panel.contentView = surface
            panels.append(panel)
            panel.orderFrontRegardless()
            panel.makeFirstResponder(surface)
        }
        let focused = panels.first { $0.frame.contains(NSEvent.mouseLocation) } ?? panels.first
        focused?.makeKey()
    }

    private func capture(rect: CGRect, screen: NSScreen, action: RegionAction, toolbar: RecordingToolbar?, hud: CaptureHUD) {
        guard request == nil, let token = session else { return }
        for panel in panels { panel.resolving = true }
        // Query while the picker is visible. Menu-bar apps may have no other
        // windows registered with ScreenCaptureKit before the picker opens.
        request = Task { @MainActor [weak self] in
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard let self, self.session == token, !Task.isCancelled else { return }
                let id = screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber
                guard let display = content.displays.first(where: { $0.displayID == id?.uint32Value }) else {
                    throw Failure.unavailable
                }
                let pid = ProcessInfo.processInfo.processIdentifier
                guard let app = content.applications.first(where: { $0.processID == pid }) ??
                    content.windows.compactMap(\.owningApplication).first(where: { $0.processID == pid })
                else { throw Failure.noFilter }
                // Keep windows already visible to the user, e.g. the editor or
                // a pinned image. Excluding them would reveal whatever is behind.
                // Newly created control/notification panels remain filtered out.
                let visible = CaptureWindowID.collect(NSApp.windows) {
                    $0.isVisible && !($0 is RegionPanel)
                }
                let kept = content.windows.filter { $0.owningApplication?.processID == pid && visible.contains($0.windowID) }
                let filter = SCContentFilter(display: display, excludingApplications: [app], exceptingWindows: kept)
                if action == .startRecording {
                    guard let toolbar else { throw Failure.unavailable }
                    let scale = CaptureRaster.scale(filter: CGFloat(filter.pointPixelScale), backing: screen.backingScaleFactor)
                    toolbar.transfer(to: screen.frame.origin, pixels: CaptureGeometry.pixels(rect.size, scale: scale))
                }
                let owners = action == .startRecording ? Set<String>() : CaptureWindowSource.owners(
                    mode: .area, selected: nil, display: display.frame, screenSize: screen.frame.size, area: rect,
                    windows: content.windows.map {
                        CaptureWindowSource(bundleID: $0.owningApplication?.bundleIdentifier, frame: $0.frame,
                                            layer: $0.windowLayer, onScreen: $0.isOnScreen)
                    })
                let region = CaptureRegion(screen: screen, display: display, rect: rect, filter: filter,
                                           action: action, recordingToolbar: toolbar, capturedBundleIDs: owners)
                // Only after building the exclusion filter. Keep the handoff
                // synchronous so no unmasked frame appears as the picker closes.
                hud.takeOverSelection(region)
                self.finish(.success(region))
            } catch {
                if self?.session == token { self?.finish(.failure(error)) }
            }
        }
    }

    @objc private func screenChanged(_ notification: Notification) { cancel() }
    func cancel() { finish(.success(nil)) }

    private func finish(_ result: Result<CaptureRegion?, Error>) {
        guard let continuation = pending else { return }
        session = nil
        pending = nil
        request?.cancel()
        request = nil
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        for panel in panels {
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
        }
        panels.removeAll()
        continuation.resume(with: result)
    }
}

private final class RegionPanel: NSPanel {
    var resolving = false
    override var canBecomeMain: Bool { false }
    override var canBecomeKey: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        // Intercept even when a width/height field editor is first responder.
        if event.type == .keyDown, let surface = contentView as? RegionSelectionView {
            if event.keyCode == 53 || (event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers == ".") {
                surface.onCancel?()
                return
            }
            if event.keyCode == 36 || event.keyCode == 76 {
                if !event.isARepeat && !resolving { surface.pressReturn() }
                return
            }
        }
        // Keep clicks on the visible overlay instead of passing them through to
        // the app below while ScreenCaptureKit is resolving the display.
        if resolving, [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .keyDown].contains(event.type) { return }
        super.sendEvent(event)
    }
    override func cancelOperation(_ sender: Any?) { (contentView as? RegionSelectionView)?.onCancel?() }
}

/// Pure display-local selection UI. No screen content is read by this view.
final class RegionSelectionView: NSView, NSTextFieldDelegate {
    var onStart: (() -> Void)?
    var onConfirm: ((CGRect, RegionAction) -> Void)?
    var onCancel: (() -> Void)?

    private let geometry: RegionGeometry
    private let visible: CGRect
    let bar: NSView
    var recordingToolbar: RecordingToolbar? { bar as? RecordingToolbar }
    private let stack = NSStackView()
    private let widthField = NSTextField()
    private let heightField = NSTextField()
    private let dimensions = NSStackView()
    private let hint = NSTextField(labelWithString: "拖动框选区域")
    private let primary = NSButton()
    private let automatic = NSButton()
    private let isScroll: Bool
    private var rect: CGRect?
    private var gesture: (action: RegionGeometry.Drag, start: CGPoint, original: CGRect)?
    private var initialEditRect: CGRect?

    init(size: CGSize, visible: CGRect, scale: CGFloat, state: CaptureProgress) {
        isScroll = state.tool == .scroll
        bar = isScroll ? NSView() : RecordingToolbar(state: state, availableWidth: visible.width)
        geometry = RegionGeometry(bounds: CGRect(origin: .zero, size: size), scale: scale)
        self.visible = visible
        super.init(frame: geometry.bounds)
        buildBar(title: state.tool.title)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }
    override var acceptsFirstResponder: Bool { true }
    override var needsPanelToBecomeKey: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
    override func rightMouseDown(with event: NSEvent) { onCancel?() }

    private func buildBar(title: String) {
        CaptureBarStyle.configure(bar, compact: visible.width < (isScroll ? 546 : 642), recording: !isScroll)
        addSubview(bar)
        let compact = visible.width < 620
        hint.textColor = .secondaryLabelColor
        hint.font = .systemFont(ofSize: 13)

        dimensions.orientation = .horizontal
        dimensions.spacing = 5
        dimensions.alignment = .centerY
        for (field, name) in [(widthField, "宽度"), (heightField, "高度")] {
            field.delegate = self
            field.isBezeled = true
            field.bezelStyle = .roundedBezel
            field.alignment = .center
            field.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
            field.textColor = .labelColor
            field.placeholderString = name
            field.setAccessibilityLabel("选区" + name + "（像素）")
            field.toolTip = "输入选区" + name + "（像素）"
            field.widthAnchor.constraint(equalToConstant: compact ? 54 : 64).isActive = true
        }
        widthField.nextKeyView = heightField
        heightField.nextKeyView = widthField
        dimensions.addArrangedSubview(widthField)
        dimensions.addArrangedSubview(NSTextField(labelWithString: "×"))
        dimensions.addArrangedSubview(heightField)
        dimensions.addArrangedSubview(NSTextField(labelWithString: "px"))

        let full = NSButton(image: NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right",
                                           accessibilityDescription: "全屏")!, target: self, action: #selector(selectScreen))
        full.toolTip = "选择这个显示器的全部区域"
        full.setAccessibilityLabel("全屏")
        if !compact { full.title = " 全屏"; full.imagePosition = .imageLeading }
        let close = NSButton(title: "取消", target: self, action: #selector(cancelPicker))
        close.toolTip = "取消（Esc）"
        primary.target = self
        primary.action = #selector(confirmSelection)
        if let recordingToolbar {
            recordingToolbar.configure(hint: hint, fields: dimensions, full: full, cancel: close, start: primary)
            return
        }
        let narrow = visible.width - 16 < 530
        let controls = NSStackView()
        for row in [stack, controls] {
            row.orientation = .horizontal
            row.alignment = .centerY
            row.translatesAutoresizingMaskIntoConstraints = false
            row.spacing = 8
            bar.addSubview(row)
        }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 17),
            stack.centerYAnchor.constraint(equalTo: bar.centerYAnchor, constant: narrow ? -20 : 0),
            controls.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -17),
            controls.centerYAnchor.constraint(equalTo: bar.centerYAnchor, constant: narrow ? 20 : 0)
        ])
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "arrow.up.and.down.text.horizontal", accessibilityDescription: title)
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 16, weight: .medium)
        stack.addArrangedSubview(icon)
        stack.addArrangedSubview(hint)
        stack.addArrangedSubview(dimensions)
        full.bezelStyle = .rounded
        full.controlSize = .large
        stack.addArrangedSubview(full)
        primary.title = "手动滚动"
        primary.toolTip = "开始后，在选区内缓慢向下滚动（↩）"
        automatic.title = "自动滚动"
        automatic.target = self
        automatic.action = #selector(confirmAutomatic)
        automatic.toolTip = "自动向下滚动选区中心的窗口"
        let buttonWidth: CGFloat = narrow ? 76 : 84
        primary.bezelStyle = .rounded
        primary.controlSize = .large
        primary.widthAnchor.constraint(equalToConstant: buttonWidth).isActive = true
        primary.heightAnchor.constraint(equalToConstant: 34).isActive = true
        CaptureBarStyle.capsule(automatic, width: buttonWidth, fill: .systemBlue, text: .white)
        controls.addArrangedSubview(primary)
        controls.addArrangedSubview(automatic)
        close.isBordered = false
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "取消")
        close.imagePosition = .imageOnly
        close.widthAnchor.constraint(equalToConstant: 28).isActive = true
        close.heightAnchor.constraint(equalToConstant: 32).isActive = true
        controls.setCustomSpacing(14, after: automatic)
        controls.addArrangedSubview(close)
    }

    private func activate() {
        window?.makeKey()
        window?.makeFirstResponder(self)
        onStart?()
    }

    @objc private func selectScreen() {
        activate()
        setSelection(bounds)
    }
    @objc private func cancelPicker() { onCancel?() }
    func pressReturn() {
        // A size field's Return commits its value. Only an explicit click
        // on the start button starts a video or GIF.
        if isScroll { confirmSelection() }
        else { window?.makeFirstResponder(self) }
    }
    @objc func confirmSelection() {
        submit(isScroll ? .manualScroll : .startRecording)
    }
    @objc private func confirmAutomatic() {
        guard isScroll else { return }
        submit(.automaticScroll)
    }

    private func submit(_ action: RegionAction) {
        guard gesture == nil, let rect else { return }
        guard let final = geometry.sized(rect, width: widthField.stringValue, height: heightField.stringValue)
        else { NSSound.beep(); return }
        onConfirm?(final, action)
    }

    func clear() {
        guard rect != nil else { return }
        rect = nil
        initialEditRect = nil
        gesture = nil
        refresh()
    }

    func setSelection(_ value: CGRect) {
        guard geometry.valid(value) else { return }
        rect = value
        initialEditRect = nil
        refresh()
    }

    func controlTextDidBeginEditing(_ obj: Notification) { initialEditRect = rect }
    func controlTextDidChange(_ obj: Notification) {
        guard let anchor = initialEditRect ?? rect else { return }
        let valid = geometry.sized(anchor, width: widthField.stringValue, height: heightField.stringValue)
        if let valid {
            rect = valid
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
        }
        for field in [widthField, heightField] {
            field.textColor = valid == nil ? .systemRed : .labelColor
        }
        primary.isEnabled = valid != nil
        automatic.isEnabled = valid != nil
        // Do not move the fields away from the mouse while the user is typing.
    }

    private func refresh() {
        needsDisplay = true
        bar.isHidden = gesture != nil
        guard gesture == nil else { return }
        window?.invalidateCursorRects(for: self)
        hint.isHidden = rect != nil
        dimensions.isHidden = rect == nil
        primary.isHidden = false
        primary.isEnabled = rect != nil
        automatic.isEnabled = rect != nil
        if let rect {
            widthField.stringValue = String(Int((rect.width * geometry.scale).rounded()))
            heightField.stringValue = String(Int((rect.height * geometry.scale).rounded()))
            widthField.textColor = .labelColor
            heightField.textColor = .labelColor
        }

        if isScroll, let rect {
            bar.frame = CaptureHUD.frame(around: rect, visible: visible)
            return
        }
        let width = recordingToolbar?.frame.width ?? min(CaptureHUD.size.width, visible.width - 16)
        let height = recordingToolbar?.frame.height ?? CaptureHUD.height(for: width)
        let middle = rect?.midX ?? visible.midX
        let x = min(visible.maxX - width - 8, max(visible.minX + 8, middle - width / 2))
        var y = visible.minY + 24
        if let rect {
            if rect.minY - height - 16 >= visible.minY + 8 { y = rect.minY - height - 16 }
            else if rect.maxY + height + 16 <= visible.maxY - 8 { y = rect.maxY + 16 }
        }
        bar.frame = CGRect(x: x.rounded(), y: y.rounded(), width: width, height: height)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        activate()
        let action = geometry.action(at: point, in: rect)
        gesture = (action, point, rect ?? .zero)
        if action == .select { rect = nil }
        refresh()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let gesture else { return }
        let point = convert(event.locationInWindow, from: nil)
        rect = geometry.drag(gesture.action, from: gesture.start, to: point, original: gesture.original)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let start = gesture else { return }
        mouseDragged(with: event)
        gesture = nil
        initialEditRect = nil
        if let value = rect, !geometry.valid(value) {
            rect = geometry.valid(start.original) ? start.original : nil
        }
        refresh()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
        if let rect {
            addCursorRect(rect, cursor: .openHand)
            for edge in RegionGeometry.Handle.allCases {
                let point = edge.point(in: rect)
                let cursor: NSCursor
                switch edge {
                case .top, .bottom: cursor = .resizeUpDown
                case .left, .right: cursor = .resizeLeftRight
                default: cursor = .crosshair
                }
                addCursorRect(CGRect(x: point.x - 7, y: point.y - 7, width: 14, height: 14), cursor: cursor)
            }
        }
        if !bar.isHidden { addCursorRect(bar.frame, cursor: .arrow) }
    }

    override func draw(_ dirtyRect: NSRect) {
        ScrollOutline.drawSelection(rect, in: bounds, dirty: dirtyRect, scale: geometry.scale)
        guard let rect, !rect.isEmpty else { return }
        if gesture == nil {
            for handle in RegionGeometry.Handle.allCases {
                let center = handle.point(in: rect)
                let dot = NSBezierPath(ovalIn: CGRect(x: center.x - 4, y: center.y - 4, width: 8, height: 8))
                NSColor.white.setFill()
                dot.fill()
                NSColor.black.withAlphaComponent(0.56).setStroke()
                dot.lineWidth = 1
                dot.stroke()
            }
        } else {
            let w = Int((rect.width * geometry.scale).rounded())
            let h = Int((rect.height * geometry.scale).rounded())
            let minimum = Int(RegionGeometry.minimum * geometry.scale)
            let prompt = geometry.valid(rect) ? "" : "  ·  最小 \(minimum) × \(minimum)"
            let text = NSAttributedString(string: "\(w) × \(h) px" + prompt, attributes: [
                .foregroundColor: NSColor.white, .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
            ])
            let size = text.size()
            let x = max(visible.minX + 5, min(visible.maxX - size.width - 25, rect.midX - size.width / 2 - 10))
            let y = min(visible.maxY - size.height - 21, max(visible.minY + 6, rect.maxY + 13))
            let badge = CGRect(x: x, y: y, width: size.width + 20, height: size.height + 12)
            NSColor.black.withAlphaComponent(0.8).setFill()
            NSBezierPath(roundedRect: badge, xRadius: 10, yRadius: 10).fill()
            text.draw(at: CGPoint(x: x + 10, y: y + 6))
        }
    }
}

import AppKit
import ScreenCaptureKit

enum RegionAction: Equatable {
    case captureStill, manualScroll, automaticScroll, startRecording
}

/// Menu presets change only the starting selection. All three use the same
/// fixed recording rectangle and require an explicit click on Start.
enum MenuRecordingTarget {
    case region, window, screen
}

/// The rectangle is in local AppKit points (origin at the display's bottom left).
/// The filter follows our process so controls opened *after* selection stay out.
struct CaptureRegion {
    let screen: NSScreen
    let display: SCDisplay
    let rect: CGRect
    let filter: SCContentFilter
    let desktopMask: DesktopIconMask?
    let action: RegionAction
    let recordingToolbar: RecordingToolbar?
    let capturedBundleIDs: Set<String>
    let occlusionCheck: OcclusionCheck?

    var screenRect: CGRect { rect.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY) }

    @MainActor func rememberSelection() {
        guard action == .startRecording else { return }
        RecentCaptureRegion.remember(rect, on: screen)
    }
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
        rect.size.width >= minimumSide && rect.size.height >= minimumSide && bounds.contains(rect)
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

extension RegionGeometry {
    // Snap the recording rectangle, keeping the same display filter as a hand-drawn
    // selection. Only the visible part on the clicked display will be recorded.
    func windowSelection(at point: CGPoint, on display: CGRect, primaryTop: CGFloat,
                         windows: [[String: Any]]) -> CGRect? {
        for row in windows {
            guard (row[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  (row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue != 0,
                  let raw = row[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: raw as CFDictionary),
                  !frame.isEmpty, frame.minX.isFinite, frame.minY.isFinite, frame.width.isFinite, frame.height.isFinite else { continue }
            let local = CaptureGeometry.flipped(frame, height: primaryTop)
                .offsetBy(dx: -display.minX, dy: -display.minY).intersection(bounds)
            if local.contains(point) { return valid(local) ? local : nil }
        }
        return nil
    }

    init(size: CGSize, scale: CGFloat, tool: CaptureTool) {
        self.init(bounds: CGRect(origin: .zero, size: size), scale: scale,
                  minimumSide: tool == .area ? 2 : Self.minimum)
    }
}

@MainActor
final class RegionPicker: NSObject {
    private enum Failure: LocalizedError {
        case unavailable, busy
        var errorDescription: String? {
            switch self {
            case .unavailable: "找不到可用的显示器。"
            case .busy: "请先完成当前选区。"
            }
        }
    }

    private var panels: [RegionPanel] = []
    private var pending: CheckedContinuation<CaptureRegion?, Error>?
    private var request: Task<Void, Never>?
    private var session: UUID?
    private var exclusions = Set<String>()
    private(set) var selectionConfirmed = false

    func choose(state: CaptureProgress, hud: CaptureHUD, exclusions: Set<String>,
                visibility: CaptureVisibility, selection: MenuRecordingTarget = .region) async throws -> CaptureRegion? {
        guard pending == nil else { throw Failure.busy }
        selectionConfirmed = false
        guard !NSScreen.screens.isEmpty else { throw Failure.unavailable }
        if Task.isCancelled { return nil }
        self.exclusions = exclusions
        let token = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                session = token
                show(state: state, hud: hud, visibility: visibility, selection: selection)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if self?.session == token { self?.cancel() }
            }
        }
    }

    private func show(state: CaptureProgress, hud: CaptureHUD, visibility: CaptureVisibility,
                      selection: MenuRecordingTarget) {
        NotificationCenter.default.addObserver(self, selector: #selector(screenChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        for event in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.willSleepNotification,
                      NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(screenChanged(_:)),
                                                              name: event, object: nil)
        }
        var recent = state.tool == .video && selection == .region ? RecentCaptureRegion.load() : nil
        let current = NSScreen.screens.first { CaptureGeometry.containsMouse(NSEvent.mouseLocation, in: $0.frame) }
            ?? NSScreen.main ?? NSScreen.screens.first
        for screen in NSScreen.screens {
            let panel = RegionPanel(displayFrame: screen.frame, screen: screen)
            let surface = RegionSelectionView(screen: screen, state: state, recent: recent)
            surface.prepareRecording(selection, currentDisplay: screen === current)
            if surface.hasSelection { recent = nil }
            surface.onCancel = { [weak self] in self?.cancel() }
            surface.onStart = { [weak self, weak panel] in
                for other in self?.panels ?? [] where other !== panel {
                    (other.contentView as? RegionSelectionView)?.clear()
                }
            }
            surface.onConfirm = { [weak self, weak surface] rect, action in
                self?.capture(rect: rect, screen: screen, action: action, toolbar: surface?.recordingToolbar,
                              hud: hud, visibility: visibility)
            }
            panels.append(panel)
            panel.present(surface)
        }
        RegionPanel.focus(panels)
    }

    private func capture(rect: CGRect, screen: NSScreen, action: RegionAction, toolbar: RecordingToolbar?,
                         hud: CaptureHUD, visibility: CaptureVisibility) {
        guard request == nil, let token = session else { return }
        // Keep this set through the asynchronous display lookup and handoff
        // to AdvancedCapture, which can still be showing a permission panel.
        selectionConfirmed = true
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
                let mask = try visibility.mask(display: display, content: content, excludeControls: true)
                if action == .startRecording {
                    guard let toolbar else { throw Failure.unavailable }
                    let scale = CaptureRaster.scale(filter: CGFloat(mask.filter.pointPixelScale), backing: screen.backingScaleFactor)
                    toolbar.transfer(to: screen.frame.origin, pixels: CaptureGeometry.pixels(rect.size, scale: scale))
                }
                let owners = action == .startRecording ? Set<String>() : CaptureWindowSource.owners(
                    mode: .area, selected: nil, display: display.frame, screenSize: screen.frame.size, area: rect,
                    protecting: self.exclusions, windows: content.windows.map {
                        CaptureWindowSource(bundleID: $0.owningApplication?.bundleIdentifier, frame: $0.frame,
                                            layer: $0.windowLayer, onScreen: $0.isOnScreen)
                    })
                let protected = CapturePrivacy(owners: owners).candidates(in: self.exclusions)
                let check = OcclusionCheck(candidates: protected, display: display, content: content, mask: mask)
                let region = CaptureRegion(screen: screen, display: display, rect: rect, filter: mask.filter, desktopMask: mask.desktop,
                                           action: action, recordingToolbar: toolbar, capturedBundleIDs: owners,
                                           occlusionCheck: check)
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

final class RegionPanel: PickerPanel {
    var resolving = false

    static func focus(_ panels: [PickerPanel]) {
        let selected = panels.first { ($0.contentView as? RegionSelectionView)?.hasSelection == true }
        let focused = selected ?? panels.first { CaptureGeometry.containsMouse(NSEvent.mouseLocation, in: $0.frame) }
        (focused ?? panels.first)?.makeKey()
    }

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
    private let labels: CaptureLabels
    private let hint = NSTextField(labelWithString: "")
    private let primary = NSButton()
    private let alternate = NSButton()
    private var reselectButton: NSButton?
    private lazy var delayButton = AreaDelayButton()
    var captureDelay: AreaDelay { isStill ? delayButton.delay : .immediate }
    private lazy var full = NSButton(image: NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right",
                                                   accessibilityDescription: labels("screen"))!, target: self, action: #selector(selectScreen))
    private let isScroll: Bool
    private let isStill: Bool
    private var twoRows: Bool { visible.width - 16 < (isStill ? 518 : 530) }
    private var rect: CGRect?
    var hasSelection: Bool { rect != nil }
    private var gesture: (action: RegionGeometry.Drag, start: CGPoint, original: CGRect)?
    private var initialEditRect: CGRect?

    convenience init(screen: NSScreen, state: CaptureProgress, recent: RecentCaptureRegion?) {
        let frame = screen.frame
        let visible = screen.visibleFrame.offsetBy(dx: -frame.minX, dy: -frame.minY)
        self.init(size: frame.size, visible: visible, scale: screen.backingScaleFactor, state: state)
        if let recent, let display = RecentCaptureRegion.Display.current(screen),
           let saved = recent.selection(on: display, for: state.tool) {
            setSelection(saved)
        }
    }

    init(size: CGSize, visible: CGRect, scale: CGFloat, state: CaptureProgress, labels: CaptureLabels = .init()) {
        self.labels = labels
        isScroll = state.tool == .scroll
        isStill = state.tool == .area
        bar = state.tool == .video ? RecordingToolbar(state: state, availableWidth: visible.width, labels: labels) : NSView()
        geometry = RegionGeometry(size: size, scale: scale, tool: state.tool)
        self.visible = visible
        super.init(frame: geometry.bounds)
        buildBar(tool: state.tool)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }
    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override var needsPanelToBecomeKey: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
    override func rightMouseDown(with event: NSEvent) { onCancel?() }

    private func buildBar(tool: CaptureTool) {
        CaptureBarStyle.configure(bar, compact: tool == .video ? visible.width < 642 : twoRows, recording: false)
        addSubview(bar)
        let compact = visible.width < 620
        hint.stringValue = labels("selectArea")
        hint.textColor = .secondaryLabelColor
        hint.font = .systemFont(ofSize: 13)

        dimensions.orientation = .horizontal
        dimensions.spacing = tool == .video ? 3 : 5
        dimensions.alignment = .centerY
        let fieldWidth: CGFloat = tool == .video
            ? (visible.width < 354 ? 45 : compact ? 54 : 60)
            : (compact ? 54 : 64)
        for (field, name) in [(widthField, "width"), (heightField, "height")] {
            field.delegate = self
            field.isBezeled = true
            field.bezelStyle = .roundedBezel
            field.alignment = .center
            field.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
            field.textColor = .labelColor
            field.placeholderString = labels(name)
            field.setAccessibilityLabel(labels(name + "Hint"))
            field.toolTip = labels(name + "Hint")
            field.widthAnchor.constraint(equalToConstant: fieldWidth).isActive = true
        }
        widthField.nextKeyView = heightField
        heightField.nextKeyView = widthField
        dimensions.addArrangedSubview(widthField)
        dimensions.addArrangedSubview(NSTextField(labelWithString: "×"))
        dimensions.addArrangedSubview(heightField)
        dimensions.addArrangedSubview(NSTextField(labelWithString: "px"))

        full.toolTip = labels("fullHint")
        full.setAccessibilityLabel(labels("screen"))
        if isStill || !compact { full.title = " " + labels("screen"); full.imagePosition = .imageLeading }
        let close = NSButton(title: labels("cancel"), target: self, action: #selector(cancelPicker))
        close.toolTip = labels("cancel") + " (Esc)"
        primary.target = self
        primary.action = #selector(confirmSelection)
        if let recordingToolbar {
            hint.stringValue = labels("selectVideo")
            hint.toolTip = labels("selectVideoHint")
            recordingToolbar.configure(hint: hint, fields: dimensions, full: full, cancel: close, start: primary)
            return
        }
        let narrow = twoRows
        let controls = NSStackView()
        for row in [stack, controls] {
            row.orientation = .horizontal
            row.alignment = .centerY
            row.translatesAutoresizingMaskIntoConstraints = false
            row.spacing = 8
            bar.addSubview(row)
        }
        NSLayoutConstraint.activate([
            isStill && narrow ? stack.centerXAnchor.constraint(equalTo: bar.centerXAnchor)
                : stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 17),
            stack.centerYAnchor.constraint(equalTo: bar.centerYAnchor, constant: narrow ? -20 : 0),
            isStill && narrow ? controls.centerXAnchor.constraint(equalTo: bar.centerXAnchor)
                : controls.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -17),
            controls.centerYAnchor.constraint(equalTo: bar.centerYAnchor, constant: narrow ? 20 : 0)
        ])
        if isStill {
            let label = labels("reset")
            let reset = NSButton(title: "", target: self, action: #selector(reselect))
            reset.image = NSImage(systemSymbolName: tool.icon, accessibilityDescription: label)?
                .withSymbolConfiguration(.init(pointSize: 16, weight: .medium))
            reset.imagePosition = .imageOnly
            reset.isBordered = false
            reset.contentTintColor = .labelColor
            reset.setAccessibilityLabel(label)
            reset.toolTip = labels("resetHint")
            reset.widthAnchor.constraint(equalToConstant: 32).isActive = true
            reset.heightAnchor.constraint(equalToConstant: 34).isActive = true
            stack.addArrangedSubview(reset)
            reselectButton = reset
        } else {
            let icon = NSImageView()
            icon.image = NSImage(systemSymbolName: tool.icon, accessibilityDescription: labels.title(tool))
            icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 16, weight: .medium)
            stack.addArrangedSubview(icon)
        }
        stack.addArrangedSubview(hint)
        stack.addArrangedSubview(dimensions)
        let buttonWidth: CGFloat = narrow ? 76 : 84
        if isStill {
            controls.addArrangedSubview(delayButton)
            CaptureBarStyle.capsule(full, width: buttonWidth, fill: .quaternaryLabelColor, text: .labelColor)
            controls.addArrangedSubview(full)
            primary.title = labels("capture")
            primary.toolTip = labels("captureHint")
            CaptureBarStyle.capsule(primary, width: buttonWidth, fill: .systemBlue, text: .white)
            controls.addArrangedSubview(primary)
        } else {
            full.bezelStyle = .rounded
            full.controlSize = .large
            stack.addArrangedSubview(full)
            primary.title = labels("manual")
            primary.toolTip = labels("manualHint")
            alternate.title = labels("automatic")
            alternate.target = self
            alternate.action = #selector(confirmAutomatic)
            alternate.toolTip = labels("automaticHint")
            primary.bezelStyle = .rounded
            primary.controlSize = .large
            primary.widthAnchor.constraint(equalToConstant: buttonWidth).isActive = true
            primary.heightAnchor.constraint(equalToConstant: 34).isActive = true
            CaptureBarStyle.capsule(alternate, width: buttonWidth, fill: .systemBlue, text: .white)
            controls.addArrangedSubview(primary)
            controls.addArrangedSubview(alternate)
        }
        close.isBordered = false
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: labels("cancel"))
        close.imagePosition = .imageOnly
        close.widthAnchor.constraint(equalToConstant: isStill ? 34 : 28).isActive = true
        close.heightAnchor.constraint(equalToConstant: isStill ? 34 : 32).isActive = true
        if !isStill { controls.setCustomSpacing(14, after: alternate) }
        controls.addArrangedSubview(close)
    }

    private func activate() {
        window?.makeKey()
        window?.makeFirstResponder(self)
        onStart?()
    }

    func prepareRecording(_ selection: MenuRecordingTarget, currentDisplay: Bool) {
        guard recordingToolbar != nil else { return }
        switch selection {
        case .region: break
        case .screen:
            if currentDisplay { setSelection(bounds) }
        case .window:
            hint.stringValue = menuText("selectWindow")
            hint.toolTip = menuText("windowHint")
        }
    }

    @objc private func selectScreen() {
        activate()
        setSelection(bounds)
    }
    @objc private func reselect() {
        activate()
        clear()
    }

    // With a full-display selection there is no outside surface to draw on.
    // Reuse the recording bar's full-screen slot without shifting the controls.
    private func updateRecordingExtentButton() {
        guard recordingToolbar != nil else { return }
        let reset = rect == geometry.bounds
        let action = reset ? #selector(reselect) : #selector(selectScreen)
        guard full.action != action else { return }
        let label = labels(reset ? "reset" : "screen")
        full.action = action
        full.image = NSImage(systemSymbolName: reset ? "rectangle.dashed" : "arrow.up.left.and.arrow.down.right",
                             accessibilityDescription: label)
        full.setAccessibilityLabel(label)
        full.toolTip = labels(reset ? "resetHint" : "fullHint")
    }
    @objc private func cancelPicker() { onCancel?() }
    func pressReturn() {
        // Even when editing dimensions, a single Return confirms the screenshot.
        // Starting a recording always requires its own explicit click.
        if isStill || isScroll { confirmSelection() }
        else { window?.makeFirstResponder(self) }
    }
    @objc func confirmSelection() {
        submit(isStill ? .captureStill : isScroll ? .manualScroll : .startRecording)
    }
    @objc private func confirmAutomatic() {
        guard isScroll else { return }
        submit(.automaticScroll)
    }

    private func submit(_ action: RegionAction) {
        guard gesture == nil, let rect else { return }
        guard let final = geometry.sized(rect, width: widthField.currentEditor()?.string ?? widthField.stringValue,
                                        height: heightField.currentEditor()?.string ?? heightField.stringValue)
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
            updateRecordingExtentButton()
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
        }
        for field in [widthField, heightField] {
            field.textColor = valid == nil ? .systemRed : .labelColor
        }
        primary.isEnabled = valid != nil
        alternate.isEnabled = valid != nil
        // Do not move the fields away from the mouse while the user is typing.
    }

    private func refresh() {
        needsDisplay = true
        bar.isHidden = gesture != nil
        guard gesture == nil else { return }
        updateRecordingExtentButton()
        window?.invalidateCursorRects(for: self)
        hint.isHidden = rect != nil
        if isStill {
            delayButton.isHidden = rect == nil
            reselectButton?.isEnabled = rect != nil
        }
        dimensions.isHidden = rect == nil
        primary.isHidden = false
        primary.isEnabled = rect != nil
        alternate.isEnabled = rect != nil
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
        let width = recordingToolbar?.frame.width ?? min(isStill ? 548 : CaptureHUD.size.width, visible.width - 16)
        let height = recordingToolbar?.frame.height ?? (twoRows ? 102 : CaptureHUD.size.height)
        bar.frame = CaptureBarPlacement.frame(size: CGSize(width: width, height: height),
                                              around: rect, visible: visible, gap: 16)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        // NSStackView may forward clicks between controls up the responder
        // chain. A press on the bar must never start a new selection.
        guard bar.isHidden || !bar.frame.contains(point) else { return }
        activate()
        let action = event.modifierFlags.contains(.option) ? .select : geometry.action(at: point, in: rect)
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
        let end = convert(event.locationInWindow, from: nil)
        if recordingToolbar != nil, (start.action == .select || event.clickCount == 2),
           hypot(start.start.x - end.x, start.start.y - end.y) < 3,
           let screen = window?.screen, let top = NSScreen.screens.first?.frame.maxY,
           let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                kCGNullWindowID) as? [[String: Any]],
           let target = geometry.windowSelection(at: end, on: screen.frame, primaryTop: top, windows: info) {
            setSelection(target)
            return
        }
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
            let minimum = Int(geometry.minimumSide * geometry.scale)
            let prompt = geometry.valid(rect) ? "" : "  ·  \(labels("minimum")) \(minimum) × \(minimum)"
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

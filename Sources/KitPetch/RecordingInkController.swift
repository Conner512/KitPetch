import AppKit
import Carbon.HIToolbox
import Combine

/// A drag cuts every intersected annotation. The shared edit number makes
/// one Undo restore the entire drag without resetting any expiry times.
struct RecordingInkHistory {
    let bounds: CGRect
    private(set) var marks: [RecordingInkMark] = []
    private(set) var current: RecordingInkMark?
    private var gestureEraserSize: RecordingEraserSize = .medium
    private var sequence = 0
    private var nextStep = 1
    var cues: [RecordingInkDrawing.Cue] = []

    // Retain only the removed gesture, never a rendered frame or a screen sample.
    private enum Redo {
        case mark(RecordingInkMark)
        case cuts([Int: RecordingInkMark.Cut])
    }
    private var undone: [Redo] = []
    var canRedo: Bool { !undone.isEmpty }

    var canUndo: Bool { marks.contains { !$0.tool.transient } }
    var canClear: Bool { marks.contains { !$0.isErased && !$0.tool.transient } }

    mutating func begin(_ tool: RecordingInkTool, at point: CGPoint, color: CGColor, weight: CGFloat,
                        lifetime: TimeInterval, now: TimeInterval, label: String = "",
                        eraserSize: RecordingEraserSize = .medium) {
        finish(at: now)
        sequence += 1
        current = RecordingInkMark(tool: tool, color: color, weight: weight, lifetime: lifetime,
                                  points: [.init(position: point, time: now)], label: label, sequence: sequence)
        if tool == .step {
            current?.label = String(nextStep)
            nextStep += 1
        }
        if tool == .eraser {
            gestureEraserSize = eraserSize
            erase(from: point, to: point, now: now)
        }
    }

    mutating func move(to point: CGPoint, now: TimeInterval) {
        if let mark = current, mark.tool == .eraser, mark.end != point {
            erase(from: mark.end, to: point, now: now)
        }
        current?.append(point, at: now)
    }

    private mutating func erase(from start: CGPoint, to end: CGPoint, now: TimeInterval) {
        let sweep = gestureEraserSize.sweep(from: start, to: end)
        for i in marks.indices where !marks[i].tool.transient && !marks[i].isErased && marks[i].expires > now {
            marks[i].erase(sweep, in: bounds, gesture: sequence)
        }
    }

    mutating func finish(at time: TimeInterval) {
        guard var mark = current else { return }
        current = nil
        if mark.tool == .eraser {
            if marks.contains(where: { $0.cuts.last?.sequence == mark.sequence }) { undone.removeAll() }
            return
        }
        if [.spotlight, .magnifier].contains(mark.tool) { return }
        if !mark.tool.transient { undone.removeAll() }
        mark.ended = time
        marks.append(mark)
    }

    mutating func undo(allowRedo: Bool = false) {
        guard let action = marks.compactMap({ $0.tool.transient ? nil : $0.cuts.last?.sequence ?? $0.sequence }).max()
        else { return }
        if let i = marks.lastIndex(where: { $0.sequence == action }) {
            if marks[i].tool == .step { nextStep = Int(marks[i].label) ?? nextStep }
            let mark = marks.remove(at: i)
            if allowRedo { undone.append(.mark(mark)) }
        } else {
            var cuts = [Int: RecordingInkMark.Cut]()
            for i in marks.indices where marks[i].cuts.last?.sequence == action {
                let cut = marks[i].cuts.removeLast()
                if allowRedo { cuts[marks[i].sequence] = cut }
            }
            if allowRedo { undone.append(.cuts(cuts)) }
        }
    }

    mutating func redo(at time: TimeInterval) {
        while let action = undone.popLast() {
            switch action {
            case .mark(let mark):
                guard mark.expires > time else { continue }
                marks.append(mark)
                if mark.tool == .step { nextStep = (Int(mark.label) ?? nextStep) + 1 }
            case .cuts(let cuts):
                var applied = false
                for i in marks.indices where marks[i].expires > time {
                    if let cut = cuts[marks[i].sequence] {
                        marks[i].cuts.append(cut)
                        applied = true
                    }
                }
                if !applied { continue }
            }
            return
        }
    }

    mutating func drawing(at time: TimeInterval) -> RecordingInkDrawing {
        marks.removeAll { $0.expires <= time }
        cues.removeAll { $0.time + $0.duration <= time }
        var result = RecordingInkDrawing(bounds: bounds, marks: marks.filter { !$0.isErased }, cues: cues, time: time)
        if let current, current.tool != .eraser { result.marks.append(current) }
        return result
    }
}

private final class RecordingInkPanel: CaptureOverlayPanel {
    override var canBecomeKey: Bool { !ignoresMouseEvents }
    override var canBecomeMain: Bool { false }
}

private extension RecordingEraserSize {
    @MainActor func makeCursor() -> NSCursor {
        let side = diameter + 4
        let image = NSImage(size: CGSize(width: side, height: side), flipped: false) { rect in
            let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 2, dy: 2))
            NSColor.black.setStroke()
            ring.lineWidth = 2.5
            ring.stroke()
            NSColor.white.setStroke()
            ring.lineWidth = 1.25
            ring.stroke()
            return true
        }
        return NSCursor(image: image, hotSpot: CGPoint(x: side / 2, y: side / 2))
    }
}

/// Part of the canvas so the warning stays visible after the toolbar folds,
/// without a new window, event monitor or hit target.
private final class PresentationMosaicWarning: NSView {
    private let visible: CGRect

    init(in visible: CGRect) {
        self.visible = visible
        let message = RecordingStrings.text("presentationMosaicWarning")
        let label = NSTextField(wrappingLabelWithString: message)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        let labelWidth = min(max(1, visible.width - 64), ceil(label.intrinsicContentSize.width) + 12)
        label.preferredMaxLayoutWidth = labelWidth
        label.setFrameSize(CGSize(width: labelWidth, height: ceil(label.intrinsicContentSize.height) + 2))
        label.setFrameOrigin(CGPoint(x: 38, y: 9))
        let width = label.frame.maxX + 14
        super.init(frame: CGRect(x: (visible.midX - width / 2).rounded(), y: visible.minY + 12,
                                 width: width, height: label.frame.height + 18))
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.09, alpha: 0.97).cgColor
        layer?.cornerRadius = 13
        let icon = NSImageView(frame: CGRect(x: 13, y: bounds.midY - 9, width: 18, height: 18))
        icon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
        icon.contentTintColor = .systemYellow
        icon.setAccessibilityElement(false)
        label.setAccessibilityElement(false)
        addSubview(icon)
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(message)
    }

    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func place(avoiding controls: CGRect, showKeys: Bool) {
        var target = frame
        // The shortcut cue is centered 42 points above the bottom edge.
        target.origin.y = max(visible.minY + 12, showKeys ? 78 : 0)
        if controls.intersects(target) { target.origin.y = visible.maxY - target.height - 12 }
        if target != frame { setFrameOrigin(target.origin) }
    }
}

private final class RecordingInkCanvas: NSView {
    weak var owner: RecordingInkController?
    var drawing: RecordingInkDrawing?
    private(set) var warning: PresentationMosaicWarning?

    func showMosaicWarning(_ show: Bool) {
        guard show != (warning != nil) else { return }
        if !show {
            warning?.removeFromSuperview()
            warning = nil
            return
        }
        let visible = window.flatMap { panel in
            panel.screen.map { panel.convertFromScreen($0.visibleFrame).intersection(bounds) }
        } ?? bounds
        let notice = PresentationMosaicWarning(in: visible.isEmpty ? bounds : visible)
        addSubview(notice)
        warning = notice
    }

    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.clear(dirtyRect)
        // WindowServer can pass through completely transparent pixels. A
        // barely visible backing is only needed while the pen is selected.
        if window?.ignoresMouseEvents == false {
            context.setFillColor(gray: 0, alpha: 0.008)
            context.fill(dirtyRect)
        }
        guard let drawing, drawing.visible else { return }
        drawing.draw(in: context, source: drawing.needsSource ? owner?.sourceImage() : nil,
                     samples: owner?.pixels?.images ?? [:])
    }

    override func resetCursorRects() {
        if let owner, owner.enabled {
            let cursor: NSCursor = switch owner.tool {
            case .text: .iBeam
            case .eraser: owner.eraserCursor
            default: .crosshair
            }
            addCursorRect(bounds, cursor: cursor)
        }
    }

    override func mouseDown(with event: NSEvent) { owner?.begin(at: convert(event.locationInWindow, from: nil)) }
    override func mouseDragged(with event: NSEvent) { owner?.drag(to: convert(event.locationInWindow, from: nil)) }
    override func mouseUp(with event: NSEvent) { owner?.finish(at: convert(event.locationInWindow, from: nil)) }
    override func cancelOperation(_ sender: Any?) { owner?.onExit?() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == kVK_Escape { cancelOperation(nil) }
        else if event.keyCode == kVK_ANSI_Z && event.modifierFlags.contains(.command) {
            if event.modifierFlags.contains(.shift), owner?.isPresentation == true { owner?.redo() }
            else { owner?.undo() }
        }
    }
}

@MainActor
final class RecordingInkController: NSObject, NSTextFieldDelegate {
    private let frame: CGRect
    private let output: RecordingInkOutput?
    var isPresentation: Bool { output == nil }
    fileprivate let pixels: PresentationPixels?
    var supportsPixels: Bool { output != nil || pixels?.allowed() == true }
    fileprivate func sourceImage() -> CGImage? { output?.sourceImage() }
    private let panel: RecordingInkPanel
    private let canvas: RecordingInkCanvas
    private var history: RecordingInkHistory
    private var editor: NSTextField?
    private var insertion = CGPoint.zero
    private var timer: Timer?
    private var monitors = Set<AnyCancellable>()
    private var active = false
    private var hidden = false
    private var pausedAt: TimeInterval?
    private var pausedTotal: TimeInterval = 0
    private var now: TimeInterval { (pausedAt ?? ProcessInfo.processInfo.systemUptime) - pausedTotal }
    private var interactive: Bool { active && !hidden && pausedAt == nil }
    private var drawing: Bool { interactive && enabled }
    private var lastUndo = false, lastClear = false, lastRedo = false

    func isPassiveCanvas(_ window: NSWindow?) -> Bool {
        window === panel && panel.ignoresMouseEvents
    }

    var enabled = false {
        didSet {
            guard oldValue != enabled else { return }
            if !enabled { endGesture() }
            if isPresentation { refresh() }
            updatePanel()
        }
    }
    var tool: RecordingInkTool = .pen {
        didSet {
            if oldValue != tool {
                endGesture()
                if isPresentation && (oldValue == .mosaic || tool == .mosaic) { refresh() }
                panel.invalidateCursorRects(for: canvas)
            }
        }
    }
    var color = NSColor(srgbRed: 237.0/255, green: 65.0/255, blue: 57.0/255, alpha: 1)
    private var penWeight: CGFloat = 3.5
    private var markerWeight: CGFloat = 3.5
    var weight: CGFloat {
        get { tool == .marker ? markerWeight : penWeight }
        set {
            if tool == .marker { markerWeight = newValue }
            else { penWeight = newValue }
        }
    }
    private(set) lazy var eraserCursor = eraserSize.makeCursor()
    var eraserSize: RecordingEraserSize = .medium {
        didSet {
            guard oldValue != eraserSize else { return }
            eraserCursor = eraserSize.makeCursor()
            if tool == .eraser { panel.invalidateCursorRects(for: canvas) }
        }
    }
    var lifetime: TimeInterval = 0 // New annotations stay until explicitly cleared.
    var showClicks = false {
        didSet {
            if !showClicks { history.cues.removeAll { $0.shortcut == nil } }
            updateMonitors()
            refresh()
        }
    }
    var showKeys = false {
        didSet {
            if showKeys && !Self.canShowKeys { showKeys = false }
            if !showKeys { history.cues.removeAll { $0.shortcut != nil } }
            updateMonitors()
            refresh()
        }
    }
    static var canShowKeys: Bool { AXIsProcessTrusted() || CGPreflightListenEventAccess() }
    var canUndo: Bool { history.canUndo }
    var canRedo: Bool { history.canRedo }
    var canClear: Bool { history.canClear }
    var onChange: (() -> Void)?
    var onExit: (() -> Void)?
    private var controlsFrame: CGRect = .null

    func avoidPresentationControls(_ frame: CGRect) {
        controlsFrame = frame.isNull ? .null : panel.convertFromScreen(frame)
        canvas.warning?.place(avoiding: controlsFrame, showKeys: showKeys)
    }

    init(frame: CGRect, output: RecordingInkOutput?, pixels: PresentationPixels? = nil) {
        self.pixels = pixels
        self.frame = frame
        self.output = output
        let rect = CGRect(origin: .zero, size: frame.size)
        history = RecordingInkHistory(bounds: rect)
        canvas = RecordingInkCanvas(frame: rect)
        panel = RecordingInkPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                  backing: .buffered, defer: false)
        super.init()
        canvas.owner = self
        pixels?.onChange = { [weak self] in
            self?.canvas.needsDisplay = true
            if self?.supportsPixels == false { self?.onChange?() }
        }
        panel.animationBehavior = .none
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.isExcludedFromWindowsMenu = true
        panel.isRestorable = false
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = canvas
        panel.setFrame(frame, display: false)
    }

    func show() {
        guard !active else { return }
        active = true
        updatePanel()
        updateMonitors()
        refresh()
    }

    func setHidden(_ value: Bool) {
        guard value != hidden else { return }
        if value { endGesture() }
        hidden = value
        updatePanel()
        updateMonitors()
        refresh()
    }

    func setPaused(_ value: Bool) {
        guard value != (pausedAt != nil) else { return }
        if value {
            endGesture()
            pausedAt = ProcessInfo.processInfo.systemUptime
            history.cues.removeAll()
        } else if let stopped = pausedAt {
            pausedTotal += ProcessInfo.processInfo.systemUptime - stopped
            pausedAt = nil
        }
        updatePanel()
        updateMonitors()
        refresh()
    }

    func close() {
        active = false
        timer?.invalidate()
        timer = nil
        monitors.removeAll()
        endText(commit: false)
        pixels?.stop()
        canvas.showMosaicWarning(false)
        canvas.drawing = nil
        panel.ignoresMouseEvents = true
        panel.orderOut(nil)
        panel.close()
        output?.publish(size: frame.size, needsSource: false, draw: nil)
        history = RecordingInkHistory(bounds: canvas.bounds)
    }

    func undo() {
        if editor != nil { endText(commit: false); return }
        history.finish(at: now)
        history.undo(allowRedo: isPresentation)
        refresh()
    }

    func redo() {
        guard isPresentation, editor == nil else { return }
        history.finish(at: now)
        history.redo(at: now)
        refresh()
    }

    func clear() {
        endText(commit: false)
        history = RecordingInkHistory(bounds: canvas.bounds)
        refresh()
    }

    private func updatePanel() {
        guard active else { return }
        panel.ignoresMouseEvents = !drawing
        canvas.needsDisplay = true
        panel.invalidateCursorRects(for: canvas)
        if !drawing, panel.isKeyWindow { panel.resignKey() }
        if hidden { panel.orderOut(nil) }
        else if !panel.isVisible {
            panel.orderFrontRegardless()
            if panel.frame != frame { panel.setFrame(frame, display: true) }
        }
    }

    private func clamped(_ point: CGPoint) -> CGPoint {
        CGPoint(x: max(0, min(frame.width, point.x)), y: max(0, min(frame.height, point.y)))
    }

    private var ink: CGColor { (color.usingColorSpace(.sRGB) ?? .systemRed).cgColor }

    fileprivate func begin(at point: CGPoint) {
        guard drawing else { return }
        if editor != nil { endText(commit: true); return }
        panel.makeKey()
        panel.makeFirstResponder(canvas)
        if showClicks { history.cues.append(.init(point: point, time: now)) }
        if tool == .text { beginText(at: point) }
        else {
            history.begin(tool, at: point, color: ink, weight: weight, lifetime: lifetime, now: now,
                          eraserSize: eraserSize)
        }
        refresh()
    }

    fileprivate func drag(to point: CGPoint) {
        guard drawing, history.current != nil else { return }
        history.move(to: clamped(point), now: now)
        refresh()
    }

    fileprivate func finish(at point: CGPoint) {
        guard drawing, let current = history.current else { return }
        if current.end != clamped(point) { history.move(to: clamped(point), now: now) }
        history.finish(at: now)
        refresh()
    }

    private func endGesture() {
        if editor != nil { endText(commit: true) }
        if history.current != nil { history.finish(at: now); refresh() }
    }

    private func beginText(at point: CGPoint) {
        let width = min(frame.width, 230), height = min(frame.height, 32)
        insertion = point
        let field = NSTextField(frame: CGRect(x: max(0, min(frame.width - width, point.x - 5)),
                                               y: max(0, min(frame.height - height, point.y - height / 2)),
                                               width: width, height: height))
        field.placeholderString = RecordingStrings.text("placeholder")
        field.font = .systemFont(ofSize: 15)
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.bezelStyle = .roundedBezel
        field.delegate = self
        editor = field
        canvas.addSubview(field)
        panel.makeFirstResponder(field)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard control === editor else { return false }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) { endText(commit: false); return true }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) { endText(commit: true); return true }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        if let field = obj.object as? NSTextField, field === editor { endText(commit: true) }
    }

    private func endText(commit: Bool) {
        guard let field = editor else { return }
        editor = nil
        let value = (field.currentEditor()?.string ?? field.stringValue).trimmingCharacters(in: .whitespacesAndNewlines)
        field.delegate = nil
        field.removeFromSuperview()
        if drawing { panel.makeFirstResponder(canvas) }
        guard commit, !value.isEmpty else { return }
        history.begin(.text, at: insertion, color: ink, weight: weight, lifetime: lifetime, now: now,
                      label: String(value.prefix(160)))
        history.finish(at: now)
        refresh()
    }

    static func shortcut(code: UInt16, flags: NSEvent.ModifierFlags, secure: Bool) -> String? {
        guard !secure, !flags.isDisjoint(with: [.command, .control]) else { return nil }
        // Only known shortcut key codes. Never read event.characters or log typed content.
        let chord = KeyChord(keyCode: code, flags: flags)
        guard !chord.menuKey.isEmpty else { return nil }
        return chord.label
    }

    private func updateMonitors() {
        monitors.removeAll()
        guard interactive else { return }
        if showClicks, let mouse = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown],
                                                                    handler: { [weak self] event in
            guard let self, self.interactive, self.showClicks else { return }
            // Global monitor excludes this process, including all recording buttons.
            let location = event.locationInWindow
            guard self.frame.contains(location) else { return }
            let point = CGPoint(x: location.x - self.frame.minX, y: location.y - self.frame.minY)
            self.history.cues.append(.init(point: point, time: self.now))
            self.refresh()
        }) {
            monitors.insert(AnyCancellable { NSEvent.removeMonitor(mouse) })
        }
        if showKeys, Self.canShowKeys, let keys = NSEvent.addGlobalMonitorForEvents(matching: .keyDown,
                                                                                   handler: { [weak self] event in
            guard let self, self.interactive, self.showKeys, self.editor == nil, !event.isARepeat,
                  self.frame.contains(NSEvent.mouseLocation),
                  let label = Self.shortcut(code: event.keyCode, flags: event.modifierFlags,
                                            secure: IsSecureEventInputEnabled()) else { return }
            self.history.cues.removeAll { $0.shortcut != nil }
            self.history.cues.append(.init(point: .zero, time: self.now, shortcut: label))
            self.refresh()
        }) {
            monitors.insert(AnyCancellable { NSEvent.removeMonitor(keys) })
        }
    }

    private func refresh() {
        timer?.invalidate()
        timer = nil
        guard active else { return }
        let snapshot = history.drawing(at: now)
        if isPresentation {
            // A mark describes a screen rectangle, never the content beneath it.
            // In pointer mode discard even in-flight samples and draw the existing
            // opaque fallback. Undo, redo and expiry must not restart sampling.
            pixels?.update(drawing && snapshot.needsSource ? snapshot : nil)
            let hasMosaic = snapshot.marks.contains { $0.tool == .mosaic }
            canvas.showMosaicWarning(interactive && (hasMosaic || (enabled && tool == .mosaic)))
            canvas.warning?.place(avoiding: controlsFrame, showKeys: showKeys)
        }
        canvas.drawing = snapshot
        canvas.needsDisplay = true
        if snapshot.visible {
            output?.publish(size: frame.size, needsSource: snapshot.needsSource) { context, source in
                snapshot.draw(in: context, source: source)
            }
        } else {
            output?.publish(size: frame.size, needsSource: false, draw: nil)
        }
        if lastUndo != canUndo || lastClear != canClear || lastRedo != canRedo {
            lastRedo = canRedo
            lastUndo = canUndo
            lastClear = canClear
            onChange?()
        }
        schedule()
    }

    private func schedule() {
        guard active, pausedAt == nil, let snapshot = canvas.drawing else { return }
        let time = now
        // No repeating timer while idle or while displaying ordinary permanent ink.
        let expiry = history.marks.map(\.expires).min() ?? .infinity
        let animated = !snapshot.cues.isEmpty || snapshot.marks.contains {
            $0.tool == .laser && time - $0.points.last!.time <= 0.38
        }
        let next = animated ? 1.0 / 30 : max(1.0 / 30, expiry - time - 0.34)
        let sample = output != nil && snapshot.needsSource && !hidden
        let delay = sample ? min(next, 1.0 / 24) : next
        guard delay.isFinite else { return }
        let repaintOnly = delay < next
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if repaintOnly {
                    self.canvas.needsDisplay = true
                    self.schedule()
                } else { self.refresh() }
            }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
}

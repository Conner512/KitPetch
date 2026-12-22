import AppKit

/// Only the symbols and dividers change between pages. Each side gets its
/// own slot count, direction and delay, independent of the menu depth.
struct FanPageChange {
    let from: FanFrame
    let previous: [AssistantAction]
    let forward: Bool
    let duration: TimeInterval
    var elapsed: TimeInterval = 0

    func progress(_ index: Int) -> CGFloat {
        FanLogic.swap(index, time: elapsed, reduced: from.reduced)
    }
}

@MainActor final class FanView: NSView {
    var onClose: ((AssistantAction?) -> Void)?
    var onContext: ((NSEvent, NSView) -> Void)?
    var onVisibility: ((CGFloat) -> Void)?
    weak var surface: NativeLiquid?
    weak var elevation: FanShadow?
    var scale: CGFloat = 1
    var pages = [AssistantPreferences.home]
    private(set) var open = false
    private(set) var level = 0
    private(set) var frameState = FanFrame()
    var fanLayout: FanLayout {
        get { frameState.layout }
        set { frameState = FanFrame(layout: newValue) }
    }

    private struct Run {
        let from: FanFrame
        let begin: TimeInterval
        let duration: TimeInterval
        func time(_ now: TimeInterval) -> TimeInterval { min(duration, max(0, now - begin)) }
    }

    private var spin: Run?
    private var highlight: Run?
    private var change: FanPageChange?
    private var changeStart: TimeInterval = 0
    private var hot: Int?
    private var repeatGuard: (slot: Int, until: TimeInterval)?
    private var timer: Timer?
    private var selected: AssistantAction?
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var actions: [AssistantAction] { pages[level] }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addTrackingArea(NSTrackingArea(rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }
    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func accessibilityPerformPress() -> Bool { activate(FanFrame.center); return true }

    private func announce() {
        setAccessibilityLabel(level == 0 ? "收起助手菜单" : "返回上一级")
        let names = actions.enumerated().map { "\($0.offset + 1) \($0.element.title)" }
        setAccessibilityHelp(names.joined(separator: "，") + "。可用数字键选择")
        setAccessibilityCustomActions(actions.enumerated().map { i, action in
            NSAccessibilityCustomAction(name: action.title) { [weak self] in
                guard let self, self.open else { return false }
                self.activate(i)
                return true
            }
        })
    }

    private func schedule() {
        needsDisplay = true
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1.0 / 100, repeats: true) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, self.timer === t else { t.invalidate(); return }
                self.tick(self.now)
            }
        }
        timer = t
        RunLoop.main.add(t, forMode: .common)
        tick(now)
    }

    func tick(_ clock: TimeInterval) {
        var closed = false
        if let run = spin {
            let t = run.time(clock)
            frameState.run(from: run.from, time: t, closing: !open)
            if t >= run.duration { spin = nil; closed = !open }
            onVisibility?(Motion.clamp(frameState.amount.reduce(0, +) / CGFloat(fanLayout.count)))
        }
        if var page = change {
            page.elapsed = max(0, clock - changeStart)
            let back: CGFloat = level == 0 ? 0 : 1
            frameState.hubBack = page.from.hubBack + (back - page.from.hubBack) * Motion.clamp(page.elapsed / 0.085)
            change = page.elapsed >= page.duration ? nil : page
        }
        if let run = highlight {
            let t = run.time(clock)
            frameState.highlight(from: run.from, to: hot, time: t)
            if t >= run.duration { highlight = nil }
        }
        if closed || (spin == nil && change == nil && highlight == nil) {
            timer?.invalidate()
            timer = nil
        }
        refreshMaterial()
        if closed {
            let action = selected
            selected = nil
            onClose?(action)
        }
    }

    func present(level requested: Int = 0) {
        guard !open, !pages.isEmpty else { return }
        level = pages.indices.contains(requested) ? requested : 0
        frameState = FanFrame(layout: FanLayout(edge: fanLayout.edge, count: actions.count))
        frameState.reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        frameState.hubBack = level > 0 ? 1 : 0
        selected = nil
        change = nil
        highlight = nil
        hot = nil
        repeatGuard = nil
        open = true
        spin = Run(from: frameState, begin: now,
                   duration: FanLogic.duration(actions.count, closing: false, reduced: frameState.reduced))
        announce()
        schedule()
    }

    func dismiss() {
        guard open else { return }
        open = false
        repeatGuard = nil
        frameState.pressed = nil
        spin = Run(from: frameState, begin: now,
                   duration: FanLogic.duration(actions.count, closing: true, reduced: frameState.reduced))
        focus(nil)
        schedule()
    }

    private func go(_ page: Int, from slot: Int? = nil) {
        guard pages.indices.contains(page) else { return }
        let old = frameState
        let count = pages[page].count
        let layout = FanLayout(edge: old.layout.edge, count: count)
        let duration = FanLogic.pageDuration(max(count, actions.count), reduced: old.reduced)
        change = FanPageChange(from: old, previous: actions, forward: page > level, duration: duration)
        changeStart = now
        level = page
        spin = nil
        highlight = nil
        hot = old.hubHover > 0 ? FanFrame.center : nil
        frameState = FanFrame(layout: layout, expanded: true)
        frameState.hubBack = old.hubBack
        frameState.hubHover = old.hubHover
        frameState.reduced = old.reduced
        // A double click on More must never invoke the new command under
        // the same pointer, even when the new level has different angles.
        if let slot {
            let point = window.map { convert($0.mouseLocationOutsideOfEventStream, from: nil) }
            let approximate = old.layout.direction(slot) * old.layout.contentRadius
            let offset = point.map(designOffset) ?? approximate
            if let next = layout.hit(offset) ?? layout.hit(approximate) {
                repeatGuard = (next, now + max(0.32, min(0.55, NSEvent.doubleClickInterval)))
            }
        } else {
            repeatGuard = nil
        }
        announce()
        schedule()
    }

    private func isRepeat(_ target: Int) -> Bool {
        guard let info = repeatGuard, target == info.slot else { return false }
        return now < info.until
    }

    func activate(_ target: Int) {
        guard open else { return }
        if target == FanFrame.center {
            if level > 0 { go(level - 1) } else { dismiss() }
            return
        }
        guard !isRepeat(target), actions.indices.contains(target),
              frameState.amount[target] > 0.8, (change?.progress(target) ?? 1) >= 0.8 else { return }
        let action = actions[target]
        if action == .more { go(level + 1, from: target) }
        else { selected = action; dismiss() }
    }

    // Commands in the pin strip follow the same close-then-invoke path as sectors.
    func selectPinCommand(_ action: AssistantAction) {
        guard open, action == .collapsePins || action == .restorePins else { return }
        selected = action
        dismiss()
    }

    private func focus(_ target: Int?) {
        guard target != hot else { return }
        hot = target
        highlight = Run(from: frameState, begin: now, duration: FanLogic.hoverTime)
        schedule()
    }

    private func designOffset(_ point: CGPoint) -> CGPoint {
        (point - bounds.center) * (1 / scale)
    }

    func target(at p: CGPoint) -> Int? {
        guard open else { return nil }
        let delta = designOffset(p)
        if delta.distance(.zero) < fanLayout.inner { return FanFrame.center }
        guard let i = fanLayout.hit(delta, expanded: hot), frameState.amount[i] > 0.8 else { return nil }
        // A rounded end leaves a little of the nominal angle outside the glass.
        return FanArt.outline(frameState).contains(delta) ? i : nil
    }
    private func locate(_ event: NSEvent) -> Int? { target(at: convert(event.locationInWindow, from: nil)) }
    func pointerMoved(to p: CGPoint) {
        guard open else { return }
        let next = target(at: p)
        if let guarded = repeatGuard, let next, next != guarded.slot { repeatGuard = nil }
        focus(next)
    }
    override func mouseMoved(with event: NSEvent) { pointerMoved(to: convert(event.locationInWindow, from: nil)) }
    override func mouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) {
        repeatGuard = nil
        if open { focus(nil) }
    }
    override func mouseDown(with event: NSEvent) {
        guard open else { return }
        window?.makeFirstResponder(self)
        let target = locate(event)
        if let target, isRepeat(target) { return }
        frameState.pressed = target
        refreshMaterial()
        if target == nil && spin == nil { dismiss() }
    }
    override func mouseUp(with event: NSEvent) {
        let initial = frameState.pressed
        frameState.pressed = nil
        refreshMaterial()
        if let i = initial, locate(event) == i { activate(i) }
    }
    override func rightMouseDown(with event: NSEvent) { onContext?(event, self) }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: dismiss()
        case 49, 36: if !event.isARepeat { activate(FanFrame.center) }
        default:
            if open, let number = Int(event.charactersIgnoringModifiers ?? ""), actions.indices.contains(number - 1) {
                if !event.isARepeat { activate(number - 1) }
            } else { super.keyDown(with: event) }
        }
    }

    func refreshMaterial() {
        needsDisplay = true
        surface?.update(frameState, scale: scale)
        elevation?.needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        // AppKit may draw the launcher during orderFront, before present(level:)
        // selects the first page and resolves its actual slot count.
        FanArt.draw(in: bounds, scale: scale) {
            guard pages.indices.contains(level), actions.count == fanLayout.count else { return }
            FanArt.draw(frameState, actions: actions, transition: change, dark: dark)
        }
    }
}

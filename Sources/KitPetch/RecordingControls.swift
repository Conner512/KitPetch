import AppKit
import Combine
import QuartzCore

/// These controls live in separate nonactivating windows. The recording HUD
/// places the windows as a group, while this object owns their shared state.
@MainActor
final class RecordingControls: NSObject {
    enum Detail { case more, style }

    nonisolated static func mainSize(menu: Bool) -> CGSize { CGSize(width: menu ? 312 : 258, height: 58) }
    nonisolated static let toolsSize = CGSize(width: 466, height: 48)
    nonisolated static let presentationToolsSize = CGSize(width: toolsSize.width + 36, height: toolsSize.height)
    nonisolated static let detailsSize = CGSize(width: 236, height: 146)

    let main: NSView = RecordingRow(frame: CGRect(origin: .zero, size: mainSize(menu: false)))
    let tools = NSView(frame: CGRect(origin: .zero, size: toolsSize))
    let details = NSView(frame: CGRect(origin: .zero, size: detailsSize))
    let style = NSView(frame: CGRect(x: 0, y: 0, width: 236, height: 96))
    private let badge = RecordingButton(frame: CGRect(x: 0, y: 0, width: 82, height: 27))
    var capsule: NSView { badge }
    var onPresentationHover: ((Bool) -> Void)?
    func presentationWidth(pencil: Bool) -> CGFloat {
        // Icon, title, optional pencil and 8 pt of breathing room on each end.
        16 + 4 + ceil(miniTitle.intrinsicContentSize.width) + (pencil ? 17 : 0) + 16
    }
    private(set) var detail: Detail?
    var onToggleInk: (() -> Void)?
    var onToggleMenu: (() -> Void)?
    var onFold: (() -> Void)?
    var onChange: (() -> Void)?
    var onTracking: ((Bool) -> Void)?

    var onEndPresentation: (() -> Void)?
    private let strip: CaptureStrip?
    private var presenting: Bool { strip == nil }
    private let presentationTitle = NSTextField(labelWithString: "")
    private let miniTitle = NSTextField(labelWithString: "")
    private let redo = RecordingButton()
    private let ink: RecordingInkController
    private var clockSubscription: AnyCancellable?
    private var lastPhase: CapturePhase?
    private var opensAbove = false
    private weak var trackingMenu: NSMenu?

    private let grip = NSImageView()
    private let dot = NSImageView()
    private let timer = NSTextField(labelWithString: "")
    private let status = NSImageView()
    private let annotate = RecordingButton()
    private let pause = RecordingButton()
    private let stop = RecordingButton()
    private let fold = RecordingButton()
    private let miniDot = NSImageView()
    private let miniTimer = NSTextField(labelWithString: "")
    private let miniPencil = NSImageView()

    private let pointer = RecordingButton()
    private let more = RecordingButton()
    private let moreChevron = NSImageView()
    private let effectDot = NSView(frame: CGRect(x: 29, y: -1, width: 7, height: 7))
    private let color = RecordingButton()
    private let colorDot = NSView()
    private let colorChevron = NSImageView()
    private let lifetime = RecordingButton()
    private let durationChevron = NSImageView()
    private let hint = NSImageView()
    private let undo = RecordingButton()
    private let clear = RecordingButton()
    private let clickSwitch = RecordingSwitch()
    private let keySwitch = RecordingSwitch()
    private let keyLabel = RecordingButton()
    private var toolButtons = [RecordingInkTool: RecordingButton]()
    private var colors = [RecordingButton]()
    private var weights = [RecordingButton]()
    private var eraserButtons = [RecordingEraserSize: RecordingButton]()

    private static let basic: [RecordingInkTool] = [.pen, .marker, .eraser, .arrow, .rectangle]
    private static let extra: [RecordingInkTool] = [.laser, .spotlight, .magnifier, .mosaic, .step, .ellipse, .text]
    private static let palette: [(String, NSColor)] = [
        ("red", NSColor(srgbRed: 237/255, green: 65/255, blue: 57/255, alpha: 1)),
        ("orange", NSColor(srgbRed: 1, green: 173/255, blue: 37/255, alpha: 1)),
        ("green", NSColor(srgbRed: 73/255, green: 207/255, blue: 136/255, alpha: 1)),
        ("blue", NSColor(srgbRed: 48/255, green: 139/255, blue: 1, alpha: 1)),
        ("purple", NSColor(srgbRed: 177/255, green: 132/255, blue: 1, alpha: 1)),
        ("white", .white)
    ]
    private static let sizes: [(String, CGFloat)] = [("thin", 2), ("medium", 3.5), ("thick", 6)]
    private static let durations = [0, 3, 5, 10]

    init(strip: CaptureStrip?, ink: RecordingInkController) {
        self.strip = strip
        self.ink = ink
        super.init()
        for (view, key) in [(main, "controls"), (tools, "tools"), (details, "more"), (style, "style")] {
            view.wantsLayer = true
            view.setAccessibilityLabel(RecordingStrings.text(key))
            CaptureBarStyle.configure(view, compact: view !== main, recording: true)
        }
        if let strip {
            buildMain(strip)
            buildCapsule()
            clockSubscription = strip.state.$phase.combineLatest(strip.state.$elapsed).sink { [weak self] phase, seconds in
                self?.updateClock(phase, seconds: seconds)
            }
        } else {
            buildPresentation()
        }
        buildTools()
        buildDetails()
        buildStyle()
        refresh(menu: presenting, expanded: true, above: false)
    }

    func dismissDetail() {
        detail = nil
    }

    func cancelTracking() {
        trackingMenu?.cancelTracking()
    }

    func refresh(menu: Bool, expanded: Bool, above: Bool, toolsOpen: Bool? = nil, draggable: Bool = false) {
        opensAbove = above
        let annotating = (toolsOpen ?? ink.enabled) && lastPhase == .running
        if !annotating || !expanded { dismissDetail() }
        let size = presenting ? Self.mainSize(menu: false) : Self.mainSize(menu: menu)
        if main.frame.size != size { main.setFrameSize(size) }
        grip.isHidden = !(menu || draggable)
        fold.isHidden = !menu
        let left: CGFloat = menu ? 38 : 30
        dot.frame = CGRect(x: left, y: 22, width: 14, height: 14)
        timer.frame = CGRect(x: left + 16, y: 18, width: 62, height: 22)
        let first = left + (presenting ? 82 : 88)
        let buttons = presenting ? [annotate, stop, fold] : [annotate, pause, stop, fold]
        for (i, button) in buttons.enumerated() {
            button.frame = CGRect(x: first + CGFloat(i * 46), y: 12, width: 34, height: 34)
        }
        status.frame = pause.frame
        annotate.picked = annotating
        miniPencil.isHidden = !ink.enabled || lastPhase != .running
        if !presenting {
            miniDot.frame.origin.x = miniPencil.isHidden ? 12 : 6
            miniTimer.frame.origin.x = miniPencil.isHidden ? 26 : 19
        }
        let label = RecordingStrings.text(presenting ? (expanded ? "presentationFold" : "presentationExpand")
                                                    : (expanded ? "collapse" : "expand"))
        capsule.setAccessibilityLabel(label)
        capsule.toolTip = label
        refreshTools()
    }

    private func buildPresentation() {
        // The compact and expanded status labels identify the mode. There is no
        // stopwatch, recording indicator, format, pause button or recorder here.
        lastPhase = .running
        tools.setFrameSize(Self.presentationToolsSize)
        main.setAccessibilityLabel(RecordingStrings.text("presentation"))
        grip.image = symbol("line.3.horizontal")
        grip.contentTintColor = .white.withAlphaComponent(0.75)
        grip.frame = CGRect(x: 12, y: 20, width: 16, height: 18)
        grip.toolTip = RecordingStrings.text("presentationDrag")
        presentationTitle.frame = CGRect(x: 30, y: 19, width: 83, height: 20)
        presentationTitle.font = .systemFont(ofSize: 14, weight: .semibold)
        miniTitle.font = .systemFont(ofSize: 11.5, weight: .medium)
        for field in [presentationTitle, miniTitle] {
            field.stringValue = RecordingStrings.text("presenting")
            field.alignment = .center
            field.textColor = .white
        }
        for view in [grip, presentationTitle, annotate, stop, fold] as [NSView] { main.addSubview(view) }
        annotate.base = .white.withAlphaComponent(0.15)
        annotate.configure(icon: "pencil.line", label: RecordingStrings.text("annotate")) { [weak self] in self?.onToggleInk?() }
        stop.base = .white
        stop.caption(icon: "xmark", label: RecordingStrings.text("presentationStop"), tint: .black)
        stop.handler = { [weak self] in self?.onEndPresentation?() }
        fold.configure(icon: "chevron.up", label: RecordingStrings.text("presentationFold")) { [weak self] in self?.onFold?() }
        badge.appearance = NSAppearance(named: .darkAqua)
        badge.base = .black
        badge.pillHover = { [weak self] inside in self?.onPresentationHover?(inside) }
        badge.handler = { [weak self] in self?.onToggleMenu?() }
        badge.setAccessibilityValue(RecordingStrings.text("presenting"))
        miniDot.image = symbol("person.and.background.dotted", size: 13)
        miniDot.contentTintColor = .systemMint
        miniPencil.contentTintColor = .systemMint
        miniPencil.image = symbol("pencil", size: 12)
        let group = NSStackView(views: [miniDot, miniTitle, miniPencil])
        group.orientation = .horizontal
        group.alignment = .centerY
        group.spacing = 4
        group.detachesHiddenViews = true
        group.translatesAutoresizingMaskIntoConstraints = false
        for view in group.arrangedSubviews { view.setAccessibilityElement(false) }
        badge.addSubview(group)
        NSLayoutConstraint.activate([
            miniDot.widthAnchor.constraint(equalToConstant: 16),
            miniPencil.widthAnchor.constraint(equalToConstant: 13),
            group.centerXAnchor.constraint(equalTo: badge.centerXAnchor),
            group.centerYAnchor.constraint(equalTo: badge.centerYAnchor)
        ])
    }

    private func buildMain(_ strip: CaptureStrip) {
        grip.image = symbol("line.3.horizontal")
        grip.contentTintColor = .white.withAlphaComponent(0.75)
        grip.frame = CGRect(x: 9, y: 20, width: 16, height: 18)
        grip.toolTip = RecordingStrings.text("drag")
        timer.font = .monospacedDigitSystemFont(ofSize: 17, weight: .semibold)
        timer.alignment = .center
        timer.textColor = .white
        timer.toolTip = RecordingStrings.text("limit", strip.state.format.title, CaptureProgress.clock(strip.state.format.durationLimit))
        status.contentTintColor = .white
        for view in [grip, dot, timer, status] as [NSView] { main.addSubview(view) }
        for button in [annotate, pause, stop] {
            button.base = .white.withAlphaComponent(0.15)
            main.addSubview(button)
        }
        annotate.configure(icon: "pencil.line", label: RecordingStrings.text("annotate")) { [weak self] in
            guard let self, let strip = self.strip, strip.state.phase == .running else { return }
            onToggleInk?()
        }
        pause.handler = { [weak self] in
            guard let strip = self?.strip, [.running, .paused].contains(strip.state.phase) else { return }
            strip.togglePause()
        }
        stop.base = .white
        stop.handler = { [weak self] in
            guard let strip = self?.strip else { return }
            switch strip.state.phase {
            case .starting: strip.discard()
            case .running, .paused: strip.end()
            default: break
            }
        }
        fold.configure(icon: "chevron.up", label: RecordingStrings.text("fold")) { [weak self] in self?.onFold?() }
        main.addSubview(fold)
    }

    private func buildCapsule() {
        badge.appearance = NSAppearance(named: .darkAqua)
        badge.base = .black
        badge.handler = { [weak self] in self?.onToggleMenu?() }
        miniDot.frame = CGRect(x: 6, y: 8, width: 10, height: 11)
        miniTimer.frame = CGRect(x: 19, y: 6, width: 42, height: 15)
        miniTimer.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        miniTimer.alignment = .center
        miniTimer.textColor = .white
        miniPencil.frame = CGRect(x: 63, y: 6, width: 13, height: 15)
        miniPencil.contentTintColor = NSColor(srgbRed: 0.46, green: 0.75, blue: 1, alpha: 1)
        miniPencil.image = symbol("pencil")
        for child in [miniDot, miniTimer, miniPencil] as [NSView] {
            child.autoresizingMask = [.minYMargin, .maxYMargin]
            child.setAccessibilityElement(false)
            badge.addSubview(child)
        }
    }

    private func updateClock(_ phase: CapturePhase, seconds: Int) {
        let value = CaptureProgress.clock(seconds)
        timer.stringValue = value
        miniTimer.stringValue = value
        capsule.setAccessibilityValue(phase == .paused ? RecordingStrings.text("paused", value) : value)
        guard lastPhase != phase else { return }
        lastPhase = phase
        let paused = phase == .paused
        let live = phase == .running || paused
        for (view, size) in [(dot, CGFloat(10)), (miniDot, CGFloat(8))] {
            view.image = symbol(paused ? "pause.fill" : live ? "circle.fill" : "clock", size: size)
            view.contentTintColor = paused ? .systemOrange : live ? .systemRed : .white
        }
        status.isHidden = live
        status.image = symbol(phase == .saving ? "square.and.arrow.down" : "hourglass", size: 17)
        status.toolTip = RecordingStrings.text(phase == .saving ? "saving" : "preparing")
        status.setAccessibilityLabel(status.toolTip)
        annotate.isHidden = !live
        annotate.isEnabled = !paused
        pause.isHidden = !live
        pause.caption(icon: paused ? "play.fill" : "pause.fill",
                      label: RecordingStrings.text(paused ? "resume" : "pause"))
        stop.isHidden = phase == .saving
        stop.caption(icon: live ? "stop.fill" : "xmark", label: RecordingStrings.text(live ? "stop" : "cancel"), tint: .black)
        miniPencil.isHidden = !ink.enabled || phase != .running
        if phase != .running { dismissDetail() }
    }

    private func buildTools() {
        pointer.configure(icon: "cursorarrow", label: RecordingStrings.text("pointer")) { [weak self] in
            guard let self else { return }
            detail = nil
            ink.enabled = false
            onChange?()
        }
        let basic = Self.basic.map { toolButton($0) }
        more.configure(icon: "ellipsis", label: RecordingStrings.text("more")) { [weak self] in self?.toggle(.more) }
        for (index, button) in ([pointer] + basic + [more]).enumerated() {
            button.frame = CGRect(x: 7 + index * 34, y: 8, width: 32, height: 32)
            tools.addSubview(button)
        }
        more.layer?.masksToBounds = false
        moreChevron.contentTintColor = .white
        more.addSubview(moreChevron)
        effectDot.wantsLayer = true
        effectDot.layer?.cornerRadius = 3.5
        effectDot.layer?.backgroundColor = NSColor(srgbRed: 0.44, green: 0.94, blue: 0.72, alpha: 1).cgColor
        more.addSubview(effectDot)
        // Swap the contents of this slot without moving the drawing or history controls.
        let options = CGRect(x: 252, y: 8, width: 128, height: 32)
        for x in [options.minX - 5, options.maxX + 5] {
            separator(in: tools, frame: CGRect(x: x, y: 11, width: 1, height: 26))
        }
        buildEraserSizes(in: options)
        color.configure(icon: nil, label: RecordingStrings.text("style")) { [weak self] in self?.toggle(.style) }
        color.frame = CGRect(x: options.minX, y: 7, width: 46, height: 34)
        decorateDot(colorDot, x: 5, y: 7, tone: ink.color)
        colorChevron.contentTintColor = .white
        colorChevron.frame = CGRect(x: 27, y: 9, width: 12, height: 16)
        color.addSubview(colorDot)
        color.addSubview(colorChevron)
        tools.addSubview(color)
        lifetime.handler = { [weak self] in self?.showLifetimeMenu() }
        lifetime.frame = CGRect(x: options.maxX - 80, y: 7, width: 80, height: 34)
        durationChevron.contentTintColor = .white
        durationChevron.frame = CGRect(x: 64, y: 9, width: 11, height: 16)
        lifetime.addSubview(durationChevron)
        tools.addSubview(lifetime)
        hint.frame = lifetime.frame
        hint.contentTintColor = .white.withAlphaComponent(0.85)
        tools.addSubview(hint)
        undo.configure(icon: "arrow.uturn.backward", label: RecordingStrings.text("undo")) { [weak self] in
            self?.ink.undo()
            self?.onChange?()
        }
        clear.configure(icon: "trash", label: RecordingStrings.text("clear")) { [weak self] in
            self?.ink.clear()
            self?.onChange?()
        }
        if presenting {
            redo.configure(icon: "arrow.uturn.forward", label: RecordingStrings.text("redo")) { [weak self] in
                self?.ink.redo()
                self?.onChange?()
            }
            redo.frame = CGRect(x: tools.bounds.maxX - 77, y: 7, width: 34, height: 34)
            tools.addSubview(redo)
        }
        undo.frame = CGRect(x: tools.bounds.maxX - (presenting ? 113 : 77), y: 7, width: 34, height: 34)
        clear.frame = CGRect(x: tools.bounds.maxX - 41, y: 7, width: 34, height: 34)
        tools.addSubview(undo)
        tools.addSubview(clear)
    }

    private func buildEraserSizes(in slot: CGRect) {
        let sizes = RecordingEraserSize.allCases
        let step = slot.width / CGFloat(sizes.count)
        for (index, size) in sizes.enumerated() {
            let frame = CGRect(x: slot.minX + CGFloat(index) * step, y: slot.minY, width: step, height: slot.height)
            let button = RecordingButton(frame: frame)
            button.configure(icon: nil, label: RecordingStrings.text("eraserSize", size.rawValue)) { [weak self] in
                guard let self, ink.enabled, ink.tool == .eraser else { return }
                detail = nil
                ink.eraserSize = size
                onChange?()
            }
            // Smaller previews share the same full-size hit target.
            let diameter = (size.diameter * 0.65).rounded()
            let image = NSImage(size: CGSize(width: diameter, height: diameter), flipped: false) { rect in
                NSColor.black.setFill()
                NSBezierPath(ovalIn: rect).fill()
                return true
            }
            image.isTemplate = true
            button.image = image
            tools.addSubview(button)
            eraserButtons[size] = button
        }
    }

    private func buildDetails() {
        for (index, tool) in Self.extra.enumerated() {
            let button = toolButton(tool)
            let row = index / 4
            let count = min(4, Self.extra.count - row * 4)
            let left = details.bounds.midX - CGFloat(count - 1) * 28 - 20
            button.frame = CGRect(x: left + CGFloat(index % 4) * 56, y: CGFloat(100 - row * 43), width: 40, height: 34)
            details.addSubview(button)
        }
        separator(in: details, frame: CGRect(x: 10, y: 49, width: 216, height: 1))
        let clickLabel = RecordingButton()
        clickLabel.configure(icon: "cursorarrow.click", label: RecordingStrings.text("clicks")) { [weak self] in
            self?.toggleEffect(clicks: true)
        }
        keyLabel.configure(icon: "keyboard", label: RecordingStrings.text("keys")) { [weak self] in
            self?.toggleEffect(clicks: false)
        }
        for (i, pair) in [(clickLabel, clickSwitch), (keyLabel, keySwitch)].enumerated() {
            let (label, control) = pair
            let x = 18 + 118 * i
            label.frame = CGRect(x: x, y: 8, width: 34, height: 34)
            control.controlSize = .small
            control.sizeToFit()
            control.frame.origin = CGPoint(x: CGFloat(x + 42), y: (25 - control.frame.height / 2).rounded())
            control.setAccessibilityLabel(label.accessibilityLabel())
            control.toolTip = label.toolTip
            control.target = self
            control.action = #selector(switchEffect(_:))
            details.addSubview(label)
            details.addSubview(control)
        }
    }

    private func buildStyle() {
        for (i, item) in Self.palette.enumerated() {
            let button = RecordingButton(frame: CGRect(x: 11 + 36 * i, y: 52, width: 34, height: 34))
            button.configure(icon: nil, label: RecordingStrings.text(item.0)) { [weak self] in
                self?.ink.color = item.1
                self?.onChange?()
            }
            let swatch = NSView()
            decorateDot(swatch, x: 7, y: 7, tone: item.1)
            button.addSubview(swatch)
            button.layer?.borderColor = NSColor.white.cgColor
            colors.append(button)
            style.addSubview(button)
        }
        for (i, item) in Self.sizes.enumerated() {
            let button = RecordingButton(frame: CGRect(x: 14 + i * 72, y: 10, width: 64, height: 34))
            let label = RecordingStrings.text("width", RecordingStrings.text(item.0))
            button.configure(icon: nil, label: label) { [weak self] in
                self?.ink.weight = item.1
                self?.onChange?()
            }
            button.image = strokeSample(width: item.1)
            weights.append(button)
            style.addSubview(button)
        }
    }

    private func toggle(_ item: Detail) {
        detail = detail == item ? nil : item
        if detail == .more { updateKeyPermission() }
        onChange?()
    }

    private func toolButton(_ tool: RecordingInkTool) -> RecordingButton {
        let button = RecordingButton()
        button.configure(icon: tool.symbolName, label: RecordingStrings.text(tool.rawValue)) { [weak self] in
            guard let self else { return }
            if (tool == .magnifier || tool == .mosaic) && !ink.supportsPixels {
                updatePixelPermission()
                return
            }
            detail = nil
            ink.tool = tool
            ink.enabled = true
            onChange?()
        }
        if tool == .eraser { button.toolTip = RecordingStrings.text("eraseHint") }
        toolButtons[tool] = button
        return button
    }

    private func updatePixelPermission() {
        guard presenting else { return }
        let enabled = ink.supportsPixels
        for tool in [RecordingInkTool.magnifier, .mosaic] {
            let button = toolButtons[tool]
            button?.isEnabled = enabled
            let help = tool == .mosaic ? "presentationMosaicWarning" : tool.rawValue
            let hint = RecordingStrings.text(enabled ? help : "presentationPixels")
            button?.toolTip = hint
            button?.setAccessibilityHelp(hint)
        }
    }

    private func refreshTools() {
        if detail == .more { updatePixelPermission() }
        let tool = ink.tool
        let extra = ink.enabled && Self.extra.contains(tool)
        for (kind, button) in toolButtons { button.picked = ink.enabled && tool == kind }
        pointer.picked = !ink.enabled
        more.picked = detail == .more || extra
        more.image = symbol(extra ? tool.symbolName : "ellipsis")
        more.toolTip = extra ? RecordingStrings.text("activeMore", RecordingStrings.text(tool.rawValue)) : RecordingStrings.text("more")
        more.setAccessibilityExpanded(detail == .more)
        moreChevron.isHidden = !extra
        moreChevron.image = symbol(opensAbove ? "arrowtriangle.up.fill" : "arrowtriangle.down.fill", size: 5)
        moreChevron.frame = CGRect(x: 25, y: opensAbove ? 7 : 21, width: 6, height: 6)
        effectDot.isHidden = !ink.showKeys && !ink.showClicks
        let erasing = ink.enabled && tool == .eraser
        for (size, button) in eraserButtons {
            button.isHidden = !erasing
            button.picked = size == ink.eraserSize
        }
        color.isHidden = erasing
        color.isEnabled = !ink.enabled || ![.eraser, .spotlight, .magnifier, .mosaic].contains(tool)
        color.picked = detail == .style
        color.setAccessibilityExpanded(detail == .style)
        colorDot.layer?.backgroundColor = ink.color.cgColor
        colorChevron.image = symbol(opensAbove ? "chevron.up" : "chevron.down", size: 10)
        for (i, button) in colors.enumerated() {
            let selected = ink.color.isEqual(Self.palette[i].1)
            button.layer?.borderWidth = selected ? 1.5 : 0
            button.setAccessibilityValue(selected)
        }
        for (i, button) in weights.enumerated() { button.picked = ink.weight == Self.sizes[i].1 }
        let transient: (symbol: String, key: String)?
        switch tool {
        case .mosaic: transient = presenting ? ("exclamationmark.triangle", "presentationMosaicWarning")
                                             : ("infinity", "mosaicHint")
        case .magnifier: transient = ("hand.draw", "magnifierHint")
        case .laser, .spotlight: transient = ("hand.draw", "dragHint")
        default: transient = nil
        }
        hint.isHidden = transient == nil
        if let transient {
            hint.image = symbol(transient.symbol)
            hint.toolTip = RecordingStrings.text(transient.key)
            hint.setAccessibilityLabel(hint.toolTip)
        }
        lifetime.isHidden = erasing || transient != nil
        let seconds = Int(ink.lifetime)
        durationChevron.image = colorChevron.image
        lifetime.caption(Self.durationText(seconds), icon: "timer", label: Self.durationLabel(seconds),
                         size: seconds == 0 ? 17 : 12)
        undo.isEnabled = ink.canUndo
        if presenting { redo.isEnabled = ink.canRedo }
        clear.isEnabled = ink.canClear
        clickSwitch.state = ink.showClicks ? .on : .off
        keySwitch.state = ink.showKeys ? .on : .off
    }

    private func updateKeyPermission() {
        let available = RecordingInkController.canShowKeys
        keyLabel.isEnabled = available
        keySwitch.isEnabled = available
        let help = RecordingStrings.text(available ? "keysHelp" : "keysPermission")
        keySwitch.toolTip = help
        keyLabel.toolTip = help
    }

    private func toggleEffect(clicks: Bool) {
        if clicks { ink.showClicks.toggle() }
        else {
            updateKeyPermission()
            ink.showKeys = keySwitch.isEnabled && !ink.showKeys
        }
        onChange?()
    }

    @objc private func switchEffect(_ sender: NSSwitch) {
        toggleEffect(clicks: sender === clickSwitch)
    }

    private static func durationText(_ seconds: Int) -> String { seconds == 0 ? "∞" : "\(seconds)s" }

    private static func durationLabel(_ seconds: Int) -> String {
        let name = seconds == 0 ? RecordingStrings.text("permanent") : RecordingStrings.text("seconds", seconds)
        return RecordingStrings.text("duration", name)
    }

    func lifetimeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for seconds in Self.durations {
            let item = menu.addItem(withTitle: Self.durationText(seconds), action: #selector(setLifetime(_:)), keyEquivalent: "")
            let label = Self.durationLabel(seconds)
            item.setAccessibilityLabel(label)
            item.toolTip = label
            item.tag = seconds
            item.target = self
            item.state = Int(ink.lifetime) == seconds ? .on : .off
        }
        return menu
    }

    private func showLifetimeMenu() {
        guard lifetime.window != nil else { return }
        if detail != nil {
            dismissDetail()
            onChange?()
        }
        let menu = lifetimeMenu()
        onTracking?(true)
        trackingMenu = menu
        defer { trackingMenu = nil; onTracking?(false) }
        // NSButton is flipped. Use the unflipped toolbar to position the
        // menu's top-left corner on the same side as the annotation panels.
        let y = opensAbove ? tools.bounds.maxY + menu.size.height + 4 : -4
        menu.popUp(positioning: nil, at: CGPoint(x: lifetime.frame.minX, y: y), in: tools)
    }

    @objc private func setLifetime(_ sender: NSMenuItem) {
        ink.lifetime = TimeInterval(sender.tag)
        onChange?()
    }
}

private extension RecordingInkTool {
    var symbolName: String {
        switch self {
        case .pen: return "pencil"
        case .marker: return "highlighter"
        case .arrow: return "arrow.up.right"
        case .rectangle: return "rectangle"
        case .laser: return "wand.and.stars"
        case .spotlight: return "eye"
        case .magnifier: return "plus.magnifyingglass"
        case .mosaic: return "square.grid.3x3"
        case .step: return "list.number"
        case .ellipse: return "circle"
        case .text: return "textformat"
        case .eraser: return "eraser"
        }
    }
}

@MainActor
private func symbol(_ name: String, size: CGFloat = 15) -> NSImage? {
    NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: size, weight: .medium))
}

@MainActor
private func strokeSample(width: CGFloat) -> NSImage {
    let image = NSImage(size: CGSize(width: 32, height: 12), flipped: false) { rect in
        let bar = CGRect(x: 1, y: rect.midY - width / 2, width: rect.width - 2, height: width)
        NSColor.black.setFill()
        NSBezierPath(roundedRect: bar, xRadius: width / 2, yRadius: width / 2).fill()
        return true
    }
    image.isTemplate = true
    return image
}

@MainActor
private func decorateDot(_ dot: NSView, x: CGFloat, y: CGFloat, tone: NSColor) {
    dot.frame = CGRect(x: x, y: y, width: 20, height: 20)
    dot.wantsLayer = true
    dot.layer?.cornerRadius = 10
    dot.layer?.backgroundColor = tone.cgColor
    dot.layer?.borderWidth = 1.5
    dot.layer?.borderColor = NSColor.white.cgColor
}

@MainActor
private func separator(in view: NSView, frame: CGRect) {
    let line = NSView(frame: frame)
    line.wantsLayer = true
    line.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.23).cgColor
    view.addSubview(line)
}

private final class RecordingRow: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        // The timer, dot and grip form a single draggable area.
        return hit is NSImageView || hit is NSTextField ? self : hit
    }
}

private final class RecordingSwitch: NSSwitch {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
}

private final class RecordingButton: NSButton {
    var pillHover: ((Bool) -> Void)?
    var handler: (() -> Void)?
    var base: NSColor = .clear { didSet { updateFill() } }
    var picked = false {
        didSet {
            guard picked != oldValue else { return }
            setAccessibilityValue(picked)
            updateFill()
        }
    }
    private var hovering = false
    private var tracking: NSTrackingArea?

    override init(frame: CGRect) {
        super.init(frame: frame)
        title = ""
        isBordered = false
        wantsLayer = true
        layer?.masksToBounds = true
        target = self
        action = #selector(fire)
        alignment = .center
        imageHugsTitle = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Color chips and the capsule's timer must not steal the first click.
        super.hitTest(point) == nil ? nil : self
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = pillHover == nil ? min(17, bounds.height / 2) : bounds.height / 2
    }

    override var isEnabled: Bool {
        didSet {
            guard oldValue != isEnabled else { return }
            alphaValue = isEnabled ? 1 : 0.45
            updateFill()
        }
    }

    func configure(icon: String?, label: String, action: @escaping () -> Void) {
        handler = action
        caption(icon: icon, label: label)
    }

    func caption(_ text: String = "", icon: String?, label: String, size: CGFloat = 15, tint: NSColor = .white) {
        setAccessibilityLabel(label)
        toolTip = label
        contentTintColor = tint
        image = icon.flatMap { symbol($0, size: text.isEmpty ? size : 13) }
        imagePosition = text.isEmpty ? .imageOnly : .imageLeading
        attributedTitle = NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .medium),
            .foregroundColor: tint
        ])
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        if let pillHover { pillHover(true); return }
        hovering = true
        updateFill()
    }

    override func mouseExited(with event: NSEvent) {
        if let pillHover { pillHover(false); return }
        hovering = false
        updateFill()
    }

    private func updateFill() {
        let fill: NSColor = picked ? .systemBlue : base
        let target = hovering && isEnabled ? fill.blended(withFraction: 0.14, of: .white) ?? fill : fill
        if let layer, let old = layer.backgroundColor, window?.isVisible == true,
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let animation = CABasicAnimation(keyPath: "backgroundColor")
            animation.fromValue = layer.presentation()?.backgroundColor ?? old
            animation.toValue = target.cgColor
            animation.duration = 0.13
            layer.add(animation, forKey: "recording.hover")
        }
        layer?.backgroundColor = target.cgColor
    }

    @objc private func fire() {
        if isEnabled { handler?() }
    }
}

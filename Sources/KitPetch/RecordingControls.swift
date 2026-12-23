import AppKit
import Combine
import QuartzCore

/// These controls live in separate nonactivating windows. The recording HUD
/// places the windows as a group, while this object owns their shared state.
@MainActor
final class RecordingControls: NSObject {
    enum Detail { case more, style }

    static func mainSize(menu: Bool) -> CGSize { CGSize(width: menu ? 454 : 390, height: 58) }

    let main: NSView = RecordingRow(frame: CGRect(origin: .zero, size: mainSize(menu: false)))
    let tools = NSView(frame: CGRect(x: 0, y: 0, width: 442, height: 48))
    let details = NSView(frame: CGRect(x: 0, y: 0, width: 384, height: 172))
    private static let fullStyleSize = CGSize(width: 236, height: 96)
    let style = NSView(frame: CGRect(origin: .zero, size: fullStyleSize))
    private var inlineWeight: Bool { ink.enabled && ink.tool == .marker }
    var styleSize: CGSize {
        inlineWeight ? CGSize(width: Self.fullStyleSize.width, height: 52) : Self.fullStyleSize
    }
    private let badge = RecordingButton(frame: CGRect(x: 0, y: 0, width: 82, height: 27))
    var capsule: NSView { badge }
    private(set) var detail: Detail?
    var onToggleInk: (() -> Void)?
    var onToggleMenu: (() -> Void)?
    var onFold: (() -> Void)?
    var onChange: (() -> Void)?
    var onTracking: ((Bool) -> Void)?

    private let strip: CaptureStrip
    private let ink: RecordingInkController
    private var clockSubscription: AnyCancellable?
    private var lastPhase: CapturePhase?
    private var opensAbove = false
    private weak var trackingMenu: NSMenu?

    private let grip = NSImageView()
    private let dot = NSImageView()
    private let timer = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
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
    private let hint = NSTextField(labelWithString: "")
    private let undo = RecordingButton()
    private let clear = RecordingButton()
    private let clickSwitch = RecordingSwitch()
    private let keySwitch = RecordingSwitch()
    private let keyLabel = RecordingButton()
    private var toolButtons = [RecordingInkTool: RecordingButton]()
    private var colors = [RecordingButton]()
    private var weights = [RecordingButton]()
    private var markerWeights = [RecordingButton]()
    private let weightTrack = NSView(frame: CGRect(x: 245, y: 11, width: 70, height: 26))

    private static let basic: [RecordingInkTool] = [.pen, .marker, .arrow, .rectangle]
    private static let extra: [RecordingInkTool] = [.laser, .spotlight, .magnifier, .mosaic, .step, .ellipse, .text, .eraser]
    private static let palette: [(String, NSColor)] = [
        ("红色", NSColor(srgbRed: 237/255, green: 65/255, blue: 57/255, alpha: 1)),
        ("橙色", NSColor(srgbRed: 1, green: 173/255, blue: 37/255, alpha: 1)),
        ("绿色", NSColor(srgbRed: 73/255, green: 207/255, blue: 136/255, alpha: 1)),
        ("蓝色", NSColor(srgbRed: 48/255, green: 139/255, blue: 1, alpha: 1)),
        ("紫色", NSColor(srgbRed: 177/255, green: 132/255, blue: 1, alpha: 1)),
        ("白色", .white)
    ]
    private static let sizes: [(String, CGFloat)] = [("细", 2), ("中", 3.5), ("粗", 6)]
    private static let durations: [Int] = [3, 5, 10, 0]

    init(strip: CaptureStrip, ink: RecordingInkController) {
        self.strip = strip
        self.ink = ink
        super.init()
        for (view, name) in [(main, "录制控制"), (tools, "批注工具"), (details, "更多批注工具"), (style, "颜色与粗细")] {
            view.wantsLayer = true
            view.setAccessibilityLabel(name)
            CaptureBarStyle.configure(view, compact: view !== main, recording: true)
        }
        buildMain()
        buildCapsule()
        buildTools()
        buildDetails()
        buildStyle()
        clockSubscription = strip.state.$phase.combineLatest(strip.state.$elapsed).sink { [weak self] phase, seconds in
            self?.updateClock(phase, seconds: seconds)
        }
        refresh(menu: false, expanded: true, above: false)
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
        let size = Self.mainSize(menu: menu)
        if main.frame.size != size { main.setFrameSize(size) }
        grip.isHidden = !(menu || draggable)
        fold.isHidden = !menu
        let left: CGFloat = menu ? 38 : 30
        dot.frame = CGRect(x: left, y: 22, width: 14, height: 14)
        timer.frame = CGRect(x: left + 16, y: 18, width: 62, height: 22)
        let first: CGFloat = menu ? 130 : 117
        for (i, button) in [annotate, pause, stop].enumerated() {
            button.frame = CGRect(x: first + CGFloat(i * 89), y: 12, width: 78, height: 34)
        }
        annotate.picked = annotating
        miniPencil.isHidden = !ink.enabled || lastPhase != .running
        miniDot.frame.origin.x = miniPencil.isHidden ? 12 : 6
        miniTimer.frame.origin.x = miniPencil.isHidden ? 26 : 19
        capsule.setAccessibilityLabel(expanded ? "收起录制控制" : "展开录制控制")
        capsule.toolTip = expanded ? "收起录制控制" : "展开录制控制"
        refreshTools()
    }

    private func buildMain() {
        grip.image = symbol("line.3.horizontal")
        grip.contentTintColor = .white.withAlphaComponent(0.75)
        grip.frame = CGRect(x: 9, y: 20, width: 16, height: 18)
        grip.toolTip = "拖动录制栏"
        timer.font = .monospacedDigitSystemFont(ofSize: 17, weight: .semibold)
        timer.alignment = .center
        timer.textColor = .white
        timer.toolTip = "\(strip.state.format.title) 无声录制，最长 " + CaptureProgress.clock(strip.state.format.durationLimit)
        status.font = .systemFont(ofSize: 13, weight: .medium)
        status.textColor = .white
        status.frame = CGRect(x: 133, y: 19, width: 150, height: 20)
        for view in [grip, dot, timer, status] as [NSView] { main.addSubview(view) }
        for button in [annotate, pause, stop] {
            button.base = .white.withAlphaComponent(0.15)
            main.addSubview(button)
        }
        annotate.configure("批注", icon: "pencil.line", label: "切换批注") { [weak self] in
            guard let self, strip.state.phase == .running else { return }
            onToggleInk?()
        }
        pause.handler = { [weak self] in
            guard let self, [.running, .paused].contains(strip.state.phase) else { return }
            strip.togglePause()
        }
        stop.base = .white
        stop.handler = { [weak self] in
            guard let self else { return }
            switch strip.state.phase {
            case .starting: strip.discard()
            case .running, .paused: strip.end()
            default: break
            }
        }
        fold.configure("", icon: "chevron.up", label: "收起录制栏") { [weak self] in self?.onFold?() }
        fold.frame = CGRect(x: 405, y: 12, width: 34, height: 34)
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
        capsule.setAccessibilityValue((phase == .paused ? "已暂停 " : "") + value)
        guard lastPhase != phase else { return }
        lastPhase = phase
        let paused = phase == .paused
        let live = phase == .running || paused
        for (view, size) in [(dot, CGFloat(10)), (miniDot, CGFloat(8))] {
            view.image = symbol(paused ? "pause.fill" : live ? "circle.fill" : "clock", size: size)
            view.contentTintColor = paused ? .systemOrange : live ? .systemRed : .white
        }
        status.isHidden = live
        status.stringValue = phase == .saving ? "正在生成预览…" : "准备录制…"
        annotate.isHidden = !live
        annotate.isEnabled = !paused
        pause.isHidden = !live
        pause.caption(paused ? "继续" : "暂停", icon: paused ? "play.fill" : "pause.fill",
                      label: paused ? "继续录制" : "暂停录制")
        stop.isHidden = phase == .saving
        stop.caption(live ? "结束" : "取消", icon: live ? "stop.fill" : nil,
                     label: live ? "结束录制" : "取消启动录制", tint: .black)
        miniPencil.isHidden = !ink.enabled || phase != .running
        if phase != .running { dismissDetail() }
    }

    private func buildTools() {
        pointer.configure("", icon: "cursorarrow", label: "切回鼠标") { [weak self] in
            guard let self else { return }
            detail = nil
            ink.enabled = false
            onChange?()
        }
        let basic = Self.basic.map { toolButton($0, labeled: false) }
        more.configure("", icon: "ellipsis", label: "更多批注工具") { [weak self] in self?.toggle(.more) }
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
        separator(in: tools, frame: CGRect(x: 213, y: 8, width: 1, height: 32))
        color.configure("", icon: nil, label: "颜色与粗细") { [weak self] in self?.toggle(.style) }
        color.layer?.borderColor = NSColor.white.withAlphaComponent(0.85).cgColor
        decorateDot(colorDot, x: 5, y: 7, tone: ink.color)
        colorChevron.contentTintColor = .white
        colorChevron.frame = CGRect(x: 27, y: 9, width: 12, height: 16)
        color.addSubview(colorDot)
        color.addSubview(colorChevron)
        tools.addSubview(color)
        weightTrack.wantsLayer = true
        weightTrack.layer?.cornerRadius = weightTrack.bounds.height / 2
        weightTrack.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
        weightTrack.setAccessibilityElement(false)
        tools.addSubview(weightTrack)
        for i in Self.sizes.indices {
            let button = weightButton(at: i, marker: true)
            button.frame = CGRect(x: weightTrack.frame.minX + 2 + CGFloat(i * 22), y: 13, width: 22, height: 22)
            markerWeights.append(button)
            tools.addSubview(button)
        }
        lifetime.handler = { [weak self] in self?.showLifetimeMenu() }
        durationChevron.contentTintColor = .white
        durationChevron.frame = CGRect(x: 64, y: 9, width: 11, height: 16)
        lifetime.addSubview(durationChevron)
        tools.addSubview(lifetime)
        hint.frame = CGRect(x: 274, y: 15, width: 80, height: 18)
        hint.alignment = .center
        hint.textColor = .white.withAlphaComponent(0.85)
        hint.font = .systemFont(ofSize: 12)
        tools.addSubview(hint)
        separator(in: tools, frame: CGRect(x: 361, y: 8, width: 1, height: 32))
        undo.configure("", icon: "arrow.uturn.backward", label: "撤销上一笔") { [weak self] in
            self?.ink.undo()
            self?.onChange?()
        }
        clear.configure("", icon: "trash", label: "清空笔迹") { [weak self] in
            self?.ink.clear()
            self?.onChange?()
        }
        undo.frame = CGRect(x: 365, y: 7, width: 34, height: 34)
        clear.frame = CGRect(x: 401, y: 7, width: 34, height: 34)
        tools.addSubview(undo)
        tools.addSubview(clear)
    }

    private func buildDetails() {
        for (index, tool) in Self.extra.enumerated() {
            let button = toolButton(tool, labeled: true)
            button.frame = CGRect(x: 10 + (index % 4) * 92, y: 111 - (index / 4) * 55, width: 88, height: 52)
            details.addSubview(button)
        }
        separator(in: details, frame: CGRect(x: 10, y: 49, width: 364, height: 1))
        let clickLabel = RecordingButton()
        clickLabel.configure("点击高亮", icon: "cursorarrow.click", label: "点击高亮", size: 12) { [weak self] in
            self?.toggleEffect(clicks: true)
        }
        keyLabel.configure("按键显示", icon: "keyboard", label: "按键显示", size: 12) { [weak self] in
            self?.toggleEffect(clicks: false)
        }
        for (i, pair) in [(clickLabel, clickSwitch), (keyLabel, keySwitch)].enumerated() {
            let (label, control) = pair
            let x = 12 + 184 * i
            label.frame = CGRect(x: x, y: 9, width: 109, height: 34)
            control.controlSize = .small
            control.sizeToFit()
            control.frame.origin = CGPoint(x: CGFloat(x + 112), y: (26 - control.frame.height / 2).rounded())
            control.setAccessibilityLabel(label.title)
            control.target = self
            control.action = #selector(switchEffect(_:))
            details.addSubview(label)
            details.addSubview(control)
        }
    }

    private func buildStyle() {
        for (i, item) in Self.palette.enumerated() {
            let button = RecordingButton(frame: CGRect(x: 11 + 36 * i, y: 52, width: 34, height: 34))
            button.configure("", icon: nil, label: item.0) { [weak self] in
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
        for i in Self.sizes.indices {
            let button = weightButton(at: i, marker: false)
            button.frame = CGRect(x: 14 + i * 72, y: 10, width: 64, height: 34)
            weights.append(button)
            style.addSubview(button)
        }
    }

    private func weightButton(at index: Int, marker: Bool) -> RecordingButton {
        let button = RecordingButton()
        let (title, weight) = Self.sizes[index]
        let label = marker ? "荧光笔粗细" : "笔迹粗细"
        button.configure(title, icon: nil, label: "\(label) · \(title)", size: 12) { [weak self] in
            self?.ink.weight = weight
            self?.onChange?()
        }
        return button
    }

    private func toggle(_ item: Detail) {
        detail = detail == item ? nil : item
        if detail == .more { updateKeyPermission() }
        onChange?()
    }

    private func toolButton(_ tool: RecordingInkTool, labeled: Bool) -> RecordingButton {
        let button = RecordingButton()
        let item = tool.control
        button.configure(labeled ? item.title : "", icon: item.symbol, label: item.title, size: 12, vertical: labeled) { [weak self] in
            guard let self else { return }
            detail = nil
            ink.tool = tool
            ink.enabled = true
            onChange?()
        }
        toolButtons[tool] = button
        return button
    }

    private func refreshTools() {
        let tool = ink.tool
        let extra = ink.enabled && Self.extra.contains(tool)
        for (kind, button) in toolButtons { button.picked = ink.enabled && tool == kind }
        pointer.picked = !ink.enabled
        more.picked = detail == .more || extra
        more.image = symbol(extra ? tool.control.symbol : "ellipsis")
        more.toolTip = extra ? "\(tool.control.title) · 更多批注工具" : "更多批注工具"
        more.setAccessibilityExpanded(detail == .more)
        moreChevron.isHidden = !extra
        moreChevron.image = symbol(opensAbove ? "arrowtriangle.up.fill" : "arrowtriangle.down.fill", size: 5)
        moreChevron.frame = CGRect(x: 25, y: opensAbove ? 7 : 21, width: 6, height: 6)
        effectDot.isHidden = !ink.showKeys && !ink.showClicks
        color.isEnabled = ![.eraser, .spotlight, .magnifier, .mosaic].contains(tool)
        let marker = inlineWeight
        let paletteLabel = marker ? "荧光笔颜色" : "颜色与粗细"
        color.setAccessibilityLabel(paletteLabel)
        color.toolTip = paletteLabel
        style.setAccessibilityLabel(paletteLabel)
        color.picked = !marker && detail == .style
        color.layer?.borderWidth = marker && detail == .style ? 1 : 0
        color.setAccessibilityExpanded(detail == .style)
        colorDot.layer?.backgroundColor = ink.color.cgColor
        colorChevron.image = symbol(opensAbove ? "chevron.up" : "chevron.down", size: 10)
        // The marker's only width selector is in the toolbar. Resize the
        // palette as well, so no invisible controls occupy the missing row.
        let size = styleSize
        if style.frame.size != size { style.setFrameSize(size) }
        for (i, button) in colors.enumerated() {
            button.frame.origin.y = marker ? (size.height - button.frame.height) / 2 : 52
            let selected = ink.color.isEqual(Self.palette[i].1)
            button.layer?.borderWidth = selected ? 1.5 : 0
            button.setAccessibilityValue(selected)
        }
        color.frame = marker ? CGRect(x: 217, y: 11, width: 26, height: 26)
                             : CGRect(x: 222, y: 7, width: 46, height: 34)
        colorDot.frame.origin = marker ? CGPoint(x: 3, y: 3) : CGPoint(x: 5, y: 7)
        colorChevron.isHidden = marker
        weightTrack.isHidden = !marker
        for i in Self.sizes.indices {
            let selected = ink.weight == Self.sizes[i].1
            weights[i].isHidden = marker
            weights[i].picked = !marker && selected
            markerWeights[i].isHidden = !marker
            markerWeights[i].picked = marker && selected
        }
        let transient: String?
        switch tool {
        case .eraser: transient = "局部擦除"
        case .mosaic: transient = "框选常驻"
        case .magnifier: transient = "按住 2×"
        case .laser, .spotlight: transient = "按住拖动"
        default: transient = nil
        }
        hint.stringValue = transient ?? ""
        hint.isHidden = transient == nil
        lifetime.isHidden = transient != nil
        let text = Self.durationText(Int(ink.lifetime))
        lifetime.frame = CGRect(x: marker ? 318 : 274, y: 7, width: marker ? 42 : 80, height: 34)
        durationChevron.isHidden = marker
        durationChevron.image = colorChevron.image
        let label = "新笔迹保留时间 · \(text)"
        if marker {
            lifetime.caption(text.replacingOccurrences(of: " ", with: ""), icon: nil, label: label, size: 11)
            lifetime.image = symbol(opensAbove ? "chevron.up" : "chevron.down", size: 8)
            lifetime.imagePosition = .imageTrailing
        } else {
            lifetime.caption(text, icon: "timer", label: label, size: 12)
        }
        undo.isEnabled = ink.canUndo
        clear.isEnabled = ink.canClear
        clickSwitch.state = ink.showClicks ? .on : .off
        keySwitch.state = ink.showKeys ? .on : .off
    }

    private func updateKeyPermission() {
        let available = RecordingInkController.canShowKeys
        keyLabel.isEnabled = available
        keySwitch.isEnabled = available
        let help = available ? "仅显示 ⌘ / ⌃ 组合键，隐藏普通输入" : "授予辅助功能或输入监控权限后，可显示 ⌘ / ⌃ 组合键"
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

    private static func durationText(_ seconds: Int) -> String { seconds == 0 ? "常驻" : "\(seconds) 秒" }

    private func showLifetimeMenu() {
        guard lifetime.window != nil else { return }
        if detail != nil {
            dismissDetail()
            onChange?()
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for seconds in Self.durations {
            let item = menu.addItem(withTitle: Self.durationText(seconds), action: #selector(setLifetime(_:)), keyEquivalent: "")
            item.tag = seconds
            item.target = self
            item.state = Int(ink.lifetime) == seconds ? .on : .off
        }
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
    var control: (title: String, symbol: String) {
        switch self {
        case .pen: return ("画笔", "pencil")
        case .marker: return ("荧光笔", "highlighter")
        case .arrow: return ("箭头", "arrow.up.right")
        case .rectangle: return ("矩形", "rectangle")
        case .laser: return ("激光笔", "wand.and.stars")
        case .spotlight: return ("聚光灯", "eye")
        case .magnifier: return ("放大镜", "plus.magnifyingglass")
        case .mosaic: return ("马赛克", "square.grid.3x3")
        case .step: return ("步骤编号", "list.number")
        case .ellipse: return ("椭圆", "circle")
        case .text: return ("文字", "textformat")
        case .eraser: return ("橡皮擦", "eraser")
        }
    }
}

@MainActor
private func symbol(_ name: String, size: CGFloat = 15) -> NSImage? {
    NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: size, weight: .medium))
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
        layer?.cornerRadius = min(17, bounds.height / 2)
    }

    override var isEnabled: Bool {
        didSet {
            guard oldValue != isEnabled else { return }
            alphaValue = isEnabled ? 1 : 0.45
            updateFill()
        }
    }

    func configure(_ title: String, icon: String?, label: String, size: CGFloat = 13,
                   vertical: Bool = false, action: @escaping () -> Void) {
        handler = action
        caption(title, icon: icon, label: label, size: size, vertical: vertical)
    }

    func caption(_ text: String, icon: String?, label: String, size: CGFloat = 13,
                 vertical: Bool = false, tint: NSColor = .white) {
        setAccessibilityLabel(label)
        toolTip = label
        contentTintColor = tint
        image = icon.flatMap { symbol($0, size: vertical || text.isEmpty ? 15 : size) }
        imagePosition = text.isEmpty ? .imageOnly : icon == nil ? .noImage : vertical ? .imageAbove : .imageLeading
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: size, weight: size < 13 ? .regular : .medium),
            .foregroundColor: tint,
            .baselineOffset: vertical ? -3 : 0
        ]
        attributedTitle = NSAttributedString(string: text, attributes: attrs)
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
        hovering = true
        updateFill()
    }

    override func mouseExited(with event: NSEvent) {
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

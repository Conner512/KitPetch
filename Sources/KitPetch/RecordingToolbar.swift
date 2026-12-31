import AppKit
import Combine
import QuartzCore

/// Decoration must not mask the controls or intercept their clicks when
/// the toolbar moves from the selection surface into its own panel.
private final class CaptureBarBackground: NSView {
    let tone = NSView()
    weak var effect: NSVisualEffectView?

    func apply(recording: Bool, solid: Bool) {
        effect?.material = recording ? .hudWindow : .popover
        let color = recording ? NSColor(srgbRed: 0.105, green: 0.14, blue: 0.21, alpha: 1) : .windowBackgroundColor
        tone.layer?.backgroundColor = color.withAlphaComponent(solid ? 1 : recording ? 0.78 : 0.34).cgColor
        layer?.borderWidth = solid ? 1.5 : 0.8
        layer?.borderColor = NSColor.white.withAlphaComponent(solid ? 0.6 : 0.25).cgColor
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
enum CaptureBarStyle {
    static func configure(_ bar: NSView, compact: Bool, recording: Bool) {
        if recording { bar.appearance = NSAppearance(named: .darkAqua) }
        let radius: CGFloat = compact ? 24 : 32
        let workspace = NSWorkspace.shared
        let solid = workspace.accessibilityDisplayShouldReduceTransparency ||
                    workspace.accessibilityDisplayShouldIncreaseContrast
        // Selection and live controls share the very same material. Replacing
        // it on a fast start would restart the backdrop during the crossfade.
        if let existing = bar.subviews.first as? CaptureBarBackground {
            existing.apply(recording: recording, solid: solid)
            return
        }
        let surface = CaptureBarBackground(frame: bar.bounds)
        surface.autoresizingMask = [.width, .height]
        surface.wantsLayer = true
        surface.layer?.cornerRadius = radius
        surface.layer?.cornerCurve = .continuous
        surface.layer?.masksToBounds = true
        let material: NSView
        if #available(macOS 26, *), !solid {
            let glass = NSGlassEffectView(frame: surface.bounds)
            glass.style = .regular
            glass.cornerRadius = radius
            material = glass
        } else {
            let effect = NSVisualEffectView(frame: surface.bounds)
            surface.effect = effect
            effect.blendingMode = .behindWindow
            effect.state = .active
            material = effect
        }
        material.autoresizingMask = [.width, .height]
        surface.addSubview(material)
        // The backing survives compositing changes, including the first live
        // frame in a nonactivating panel. It never covers the control stacks.
        surface.tone.frame = surface.bounds
        surface.tone.autoresizingMask = [.width, .height]
        surface.tone.wantsLayer = true
        surface.addSubview(surface.tone)
        surface.apply(recording: recording, solid: solid)
        bar.addSubview(surface, positioned: .below, relativeTo: nil)
    }

    // Non-key panels dim the standard accent bezel. Use the same readable
    // capsule during selection and while the recorded app owns focus.
    static func capsule(_ button: NSButton, width: CGFloat, height: CGFloat = 34, fill: NSColor, text: NSColor) {
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.cornerRadius = height / 2
        button.layer?.backgroundColor = fill.cgColor
        button.contentTintColor = text
        button.alignment = .center
        button.imageHugsTitle = true
        button.attributedTitle = NSAttributedString(string: button.title, attributes: [
            .foregroundColor: text, .font: NSFont.systemFont(ofSize: 14, weight: .semibold)
        ])
        button.widthAnchor.constraint(equalToConstant: width).isActive = true
        button.heightAnchor.constraint(equalToConstant: height).isActive = true
    }
}

/// One foreground per phase, sharing the same fixed glass background.
/// During handoff only the new controls can receive clicks or VoiceOver focus.
final class RecordingToolbarContent: NSView {
    let first = NSStackView()
    let second = NSStackView()
    let actions = NSStackView()
    private var retired = false

    init(size: CGSize, compact: Bool) {
        super.init(frame: CGRect(origin: .zero, size: size))
        wantsLayer = true
        autoresizingMask = [.width, .height]
        for row in [first, second, actions] {
            row.orientation = .horizontal
            row.spacing = 9
            row.alignment = .centerY
            row.translatesAutoresizingMaskIntoConstraints = false
            addSubview(row)
        }
        let left = compact ? -19.0 : 0
        let right = compact ? 19.0 : 0
        NSLayoutConstraint.activate([
            first.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            first.centerYAnchor.constraint(equalTo: centerYAnchor, constant: left),
            second.leadingAnchor.constraint(equalTo: compact ? leadingAnchor : first.trailingAnchor,
                                             constant: compact ? 14 : 13),
            second.centerYAnchor.constraint(equalTo: centerYAnchor, constant: right),
            actions.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            actions.centerYAnchor.constraint(equalTo: second.centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func retire() {
        retired = true
        setAccessibilityElement(false)
        setAccessibilityChildren([])
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        retired ? nil : super.hitTest(point)
    }
    override var mouseDownCanMoveWindow: Bool { true }
}

/// The picker and the live recording use the same instance. Only its host
/// changes, from a full-screen picker to a pass-through capture border and a
/// control-sized panel. Every control stays at the chosen screen position.
@MainActor
final class RecordingToolbar: NSView {
    private let progress: CaptureProgress
    private let labels: CaptureLabels
    private let compact: Bool
    private let format = NSSegmentedControl(labels: RecordingFormat.allCases.map(\.title),
                                            trackingMode: .selectOne, target: nil, action: nil)
    private let status = NSTextField(labelWithString: "")
    private let timer = NSTextField(labelWithString: "")
    private let indicator = NSImageView()
    private let mute = NSImageView()
    private let dimensions = NSTextField(labelWithString: "")
    private let pause = NSButton()
    private let stop = NSButton()
    private let grip = NSImageView()
    private(set) var content: RecordingToolbarContent
    private(set) weak var outgoingContent: NSView?
    private var displayedPhase: CapturePhase?
    private var animatesChanges = false
    private var commands: CaptureStrip?
    private var updates: AnyCancellable?
    private var formats: AnyCancellable?
    private(set) var position = CGRect.zero

    init(state: CaptureProgress, availableWidth: CGFloat, labels: CaptureLabels = .init()) {
        self.labels = labels
        self.progress = state
        compact = availableWidth < 642
        let size = CGSize(width: min(620, availableWidth - 16), height: compact ? 102 : 66)
        content = RecordingToolbarContent(size: size, compact: compact)
        super.init(frame: CGRect(origin: .zero, size: size))

        addSubview(content)
        let second = content.second
        let limit = NSTextField(labelWithString: "")
        mute.image = NSImage(systemSymbolName: "mic.slash", accessibilityDescription: labels("silent"))
        mute.contentTintColor = .secondaryLabelColor
        mute.toolTip = labels("silentHint")
        limit.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        limit.textColor = .secondaryLabelColor
        second.addArrangedSubview(mute)
        second.addArrangedSubview(limit)
        second.spacing = 6
        format.segmentStyle = .rounded
        format.target = self
        format.action = #selector(changeFormat)
        format.setAccessibilityLabel(labels("format"))
        format.toolTip = labels("formatHint")
        for index in RecordingFormat.allCases.indices {
            format.setWidth(compact ? 34 : 40, forSegment: index)
        }
        formats = state.$format.sink { [weak self, weak limit] value in
            guard let index = RecordingFormat.allCases.firstIndex(of: value) else { return }
            self?.format.selectedSegment = index
            limit?.stringValue = labels("limit") + " " + CaptureProgress.clock(value.durationLimit)
        }
        grip.image = NSImage(systemSymbolName: "line.3.horizontal", accessibilityDescription: labels("drag"))
        grip.contentTintColor = .secondaryLabelColor
        grip.toolTip = labels("drag")
        dimensions.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        dimensions.textColor = .secondaryLabelColor
        status.font = .systemFont(ofSize: 13, weight: .semibold)
        for button in [pause, stop] {
            button.bezelStyle = .rounded
            button.controlSize = .large
            button.target = self
        }
        pause.action = #selector(togglePause)
        stop.action = #selector(finish)
        stop.imagePosition = .imageLeading
        stop.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        let buttonWidth: CGFloat = compact ? 90 : 106
        CaptureBarStyle.capsule(stop, width: buttonWidth, fill: .white, text: .black)
        CaptureBarStyle.capsule(pause, width: buttonWidth, fill: .white.withAlphaComponent(0.16), text: .white)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { commands != nil }

    func configure(hint: NSTextField, fields: NSStackView, full: NSButton, cancel: NSButton, start: NSButton) {
        let first = content.first, actions = content.actions
        first.spacing = compact ? 5 : 7
        full.imagePosition = .imageOnly
        full.title = ""
        full.bezelStyle = .rounded
        full.controlSize = .large
        full.widthAnchor.constraint(equalToConstant: 32).isActive = true
        start.title = labels("start")
        start.toolTip = labels("startHint")
        // Match the compact full-screen control. Size the buttons themselves
        // so the blue fill and the hit target cover the same footprint.
        for button in [cancel, start] {
            CaptureBarStyle.capsule(button, width: 72, height: 28,
                                    fill: button === start ? .systemBlue : .quaternaryLabelColor,
                                    text: button === start ? .white : .labelColor)
            actions.addArrangedSubview(button)
        }
        first.addArrangedSubview(hint)
        first.addArrangedSubview(fields)
        first.addArrangedSubview(full)
        first.addArrangedSubview(format)
    }

    @objc private func changeFormat() {
        let index = format.selectedSegment
        guard format.isEnabled, commands == nil, RecordingFormat.allCases.indices.contains(index) else { return }
        progress.selectFormat(RecordingFormat.allCases[index])
    }

    /// Freeze the original frame before the picker is torn down, including
    /// after keyboard resizing, which intentionally keeps the inputs still.
    func transfer(to screenOrigin: CGPoint, pixels: CGSize) {
        format.isEnabled = false
        position = frame.offsetBy(dx: screenOrigin.x, dy: screenOrigin.y)
        let output = (try? RecordingSize(points: pixels, scale: 1, format: progress.format))?.pixels ?? pixels
        dimensions.stringValue = "\(Int(output.width)) × \(Int(output.height))"
        dimensions.toolTip = output == pixels ? labels("sourceSize") :
            String(format: labels("resize"), Int(pixels.width), Int(pixels.height), dimensions.stringValue)
        window?.makeFirstResponder(nil)
        content.retire()
        removeFromSuperview()
    }

    func bind(_ strip: CaptureStrip, animated: Bool) {
        guard commands == nil else { return }
        // The picker follows the current system theme. Live actions use the
        // dark recording surface to keep white controls legible over any app.
        CaptureBarStyle.configure(self, compact: compact, recording: true)
        commands = strip
        formats = nil
        animatesChanges = animated
        let previous = content
        content = RecordingToolbarContent(size: bounds.size, compact: compact)
        addSubview(content)
        let first = content.first, second = content.second, actions = content.actions
        second.addArrangedSubview(timer)
        first.spacing = 16
        first.addArrangedSubview(grip)
        indicator.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .bold)
        indicator.widthAnchor.constraint(equalToConstant: 16).isActive = true
        first.addArrangedSubview(indicator)
        dimensions.stringValue = progress.format.title + "  ·  " + dimensions.stringValue
        let info = NSStackView(views: [status, dimensions])
        info.orientation = .vertical
        info.alignment = .leading
        info.spacing = 2
        info.widthAnchor.constraint(equalToConstant: 154).isActive = true
        first.addArrangedSubview(info)
        if !compact {
            let divider = NSBox()
            divider.boxType = .separator
            divider.heightAnchor.constraint(equalToConstant: 28).isActive = true
            divider.widthAnchor.constraint(equalToConstant: 1).isActive = true
            first.addArrangedSubview(divider)
        }
        timer.alignment = .center
        timer.widthAnchor.constraint(equalToConstant: compact ? 72 : 102).isActive = true
        timer.font = .monospacedDigitSystemFont(ofSize: compact ? 17 : 20, weight: .semibold)
        timer.textColor = .labelColor
        timer.toolTip = RecordingStrings.text("limit", language: labels.language,
                                              progress.format.title, CaptureProgress.clock(progress.format.durationLimit))
        actions.addArrangedSubview(pause)
        actions.addArrangedSubview(stop)
        for view in [indicator, status, pause, stop] as [NSView] { view.wantsLayer = true }
        updates = progress.$phase.combineLatest(progress.$elapsed).sink { [weak self] phase, seconds in
            self?.refresh(phase, seconds)
        }
        layoutSubtreeIfNeeded()
        if animated {
            outgoingContent = previous
            let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            RecordingToolbarMotion(reduceMotion: reduced).animate(from: previous, to: content)
        } else {
            previous.removeFromSuperview()
        }
    }

    private func refresh(_ phase: CapturePhase, _ seconds: Int) {
        timer.stringValue = CaptureProgress.clock(seconds)
        // Elapsed time and phase share a subscription. Only actual state
        // changes may dissolve the labels, never a tick of the clock.
        guard phase != displayedPhase else { return }
        let prior = displayedPhase
        displayedPhase = phase
        let active = phase == .running || phase == .paused
        let paused = phase == .paused
        let canAnimate = animatesChanges && prior != nil
        if canAnimate && phase != .saving {
            // The live bar can become ready before its entrance completes.
            // Update children in place without restarting the parent animation.
            for view in [indicator, status, prior == .starting ? stop : pause] as [NSView] {
                let transition = CATransition()
                transition.type = .fade
                transition.duration = 0.14
                transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                view.layer?.add(transition, forKey: "recording.phase")
            }
        }
        switch phase {
        case .selecting, .starting: status.stringValue = labels("preparing")
        case .running: status.stringValue = labels("running")
        case .paused: status.stringValue = labels("paused")
        case .saving: status.stringValue = labels("saving")
        }
        indicator.image = NSImage(systemSymbolName: paused ? "pause.fill" : active ? "circle.fill" : "clock",
                                  accessibilityDescription: nil)
        indicator.contentTintColor = paused ? .systemOrange : active ? .systemRed : .secondaryLabelColor
        pause.isHidden = !active
        stop.isHidden = phase == .saving
        // Keep the rightmost action in the same slot, so the change from
        // Cancel to Stop doesn't push an existing button across the bar.
        if active && prior == .starting && canAnimate {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = 0.16
            pause.layer?.add(fade, forKey: "recording.ready")
        }
        let font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        pause.attributedTitle = NSAttributedString(string: labels(paused ? "resume" : "pause"),
            attributes: [.foregroundColor: NSColor.white, .font: font])
        if prior == nil || prior == .starting || prior == .selecting {
            stop.attributedTitle = NSAttributedString(string: labels(active ? "stop" : "cancel"),
                attributes: [.foregroundColor: NSColor.black, .font: font])
            stop.image = active ? NSImage(systemSymbolName: "stop.fill", accessibilityDescription: nil) : nil
        }
    }

    @objc private func togglePause() {
        guard progress.phase == .running || progress.phase == .paused else { return }
        commands?.togglePause()
    }

    @objc private func finish() {
        switch progress.phase {
        case .starting: commands?.discard()
        case .running, .paused: commands?.end()
        default: break
        }
    }
}

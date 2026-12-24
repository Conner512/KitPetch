import AppKit

enum AreaDelay: Int, CaseIterable {
    case immediate = 0, three = 3, five = 5, ten = 10

    var title: String {
        self == .immediate ? RecordingStrings.text("immediate", table: "Delay")
            : RecordingStrings.text("seconds", table: "Delay", rawValue)
    }
}

/// Owned by one selection view. RecentCaptureRegion only remembers the geometry.
final class AreaDelayButton: NSButton {
    private(set) var delay: AreaDelay = .immediate
    private weak var tracking: NSMenu?

    override init(frame: NSRect) {
        super.init(frame: frame)
        let name = RecordingStrings.text("delay", table: "Delay")
        title = ""
        target = self
        action = #selector(openOptions)
        image = NSImage(systemSymbolName: "clock", accessibilityDescription: name)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
        imageHugsTitle = true
        isBordered = false
        font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        widthAnchor.constraint(equalToConstant: 62).isActive = true
        heightAnchor.constraint(equalToConstant: 34).isActive = true
        setAccessibilityLabel(name)
        updateLabel()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func updateLabel() {
        toolTip = RecordingStrings.text("delay", table: "Delay") + " · " + delay.title
        setAccessibilityValue(delay.title)
        imagePosition = delay == .immediate ? .imageOnly : .imageLeading
        contentTintColor = delay == .immediate ? .labelColor : .systemBlue
        title = delay == .immediate ? "" : " " + RecordingStrings.text("short", table: "Delay", delay.rawValue)
    }

    func options() -> NSMenu {
        let menu = NSMenu()
        for value in AreaDelay.allCases {
            let item = menu.addItem(withTitle: value.title, action: #selector(selectDelay(_:)), keyEquivalent: "")
            item.tag = value.rawValue
            item.target = self
            item.state = value == delay ? .on : .off
        }
        return menu
    }

    @objc private func openOptions() {
        let menu = options()
        tracking = menu
        defer { tracking = nil }
        menu.popUp(positioning: menu.item(withTag: delay.rawValue), at: .zero, in: self)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { tracking?.cancelTrackingWithoutAnimation() }
        super.viewWillMove(toWindow: newWindow)
    }

    @objc private func selectDelay(_ item: NSMenuItem) {
        guard let value = AreaDelay(rawValue: item.tag) else { return }
        delay = value
        updateLabel()
    }
}

/// A display can keep its ID when the backing scale, rotation or origin
/// changes. Check the actual screen again at handoff and after acquisition.
struct DelayedSelection {
    let id: CGDirectDisplayID
    let frame: CGRect
    let region: RecentCaptureRegion

    func matches(id: CGDirectDisplayID, frame: CGRect, mode: RecentCaptureRegion.Display) -> Bool {
        id == self.id && frame == self.frame && frame.size == mode.size &&
            region.selection(on: mode, for: .area) != nil
    }

    @MainActor func validate() throws {
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[.init("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }), let mode = RecentCaptureRegion.Display.current(screen),
           matches(id: id, frame: screen.frame, mode: mode) else { throw AreaCountdown.Failure.changed }
    }
}

@MainActor
final class AreaCountdown: NSObject {
    enum Failure: String, LocalizedError {
        case changed, escape
        var errorDescription: String? { RecordingStrings.text(rawValue, table: "Delay") }
    }

    enum Phase { case idle, counting, capturing, finished }
    private(set) var phase: Phase = .idle
    private(set) var invalidated = false
    private let hud = CaptureHUD()
    private var unbind: (() -> Void)?
    private var abort: (() -> Void)?

    func present(_ delay: AreaDelay, around selection: CGRect, visible: CGRect,
                 keys: HotKeys?, abort: @escaping () -> Void) async throws {
        let label = NSTextField(labelWithString: "")
        label.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        label.alignment = .center
        try await wait(delay, bind: { keys?.setScreenTextCancel($0) ?? false }, abort: abort) { seconds in
            label.stringValue = RecordingStrings.text("countdown", table: "Delay", seconds)
            if label.window == nil {
                hud.showCountdown(label, around: selection, visible: visible)
            }
        }
    }

    /// Use one absolute clock so UI work never extends later ticks.
    /// The shortcut registry reserves only Esc, leaving keyboard focus with
    /// the target application. If it cannot be reserved, don't start.
    func wait(_ delay: AreaDelay, bind: @escaping ((() -> Void)?) -> Bool,
              abort: @escaping () -> Void, update: (Int) -> Void,
              sleep: (ContinuousClock.Instant) async throws -> Void = { try await Task.sleep(until: $0, clock: .continuous) })
        async throws {
        guard phase == .idle, delay != .immediate else { throw CancellationError() }
        try Task.checkCancellation()
        let start = ContinuousClock.now
        phase = .counting
        self.abort = abort
        unbind = { _ = bind(nil) }
        guard bind({ [weak self] in self?.cancel() }) else {
            finish()
            throw Failure.escape
        }
        NotificationCenter.default.addObserver(self, selector: #selector(displayChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(stop),
            name: NSApplication.willTerminateNotification, object: nil)
        for event in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.willSleepNotification,
                      NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(displayChanged), name: event, object: nil)
        }
        for tick in 1...delay.rawValue {
            let deadline = start + .seconds(tick)
            if deadline <= .now { continue }
            update(delay.rawValue - tick + 1)
            try await sleep(deadline)
            try Task.checkCancellation()
            guard phase == .counting else { throw CancellationError() }
        }
    }

    /// Keep watching for display/Space changes until the actual frame has
    /// arrived. Once acquisition starts, new shortcuts wait for completion.
    func beginCapture() throws {
        try Task.checkCancellation()
        guard phase == .counting else { throw CancellationError() }
        phase = .capturing
        unbind?()
        unbind = nil
    }

    @objc private func displayChanged() {
        invalidated = true
        stop()
    }

    func cancel() {
        if phase == .counting { stop() }
    }

    @objc private func stop() {
        let cancelTask = abort
        finish()
        cancelTask?()
    }

    func finish() {
        guard phase != .finished else { return }
        phase = .finished
        abort = nil
        unbind?()
        unbind = nil
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        hud.close()
    }
}

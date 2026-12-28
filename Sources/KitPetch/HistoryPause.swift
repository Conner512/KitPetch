import AppKit
import Combine

/// The deadline is absolute. Moving to .recording is an explicit transition,
/// so the pasteboard generation is reset before polling can resume.
enum HistoryPause: Equatable {
    case recording
    case indefinitely
    case until(Date)

    func expired(at now: Date) -> Bool {
        guard case .until(let end) = self else { return false }
        return end <= now
    }

    static func timed(minutes: String, from now: Date) -> Self? {
        guard let count = Int(minutes.trimmingCharacters(in: .whitespacesAndNewlines)), count > 0 else { return nil }
        let end = now.addingTimeInterval(TimeInterval(count) * 60)
        guard end <= Date.distantFuture else { return nil }
        return .until(end)
    }

    var menuTitle: String {
        switch self {
        case .recording: return RecordingStrings.text("pauseHistory", table: "Menu")
        case .indefinitely: return RecordingStrings.text("paused", table: "Menu")
        case .until(let end):
            let format = DateFormatter()
            format.dateFormat = Calendar.current.isDateInToday(end) ? "HH:mm" : RecordingStrings.text("dayAndTime", table: "Menu")
            return RecordingStrings.text("until", table: "Menu", format.string(from: end))
        }
    }
}

enum HistoryPauseCommand: String, CaseIterable {
    case resume = "恢复记录"
    case fifteen = "暂停 15 分钟"
    case custom = "暂停一段时间…"
    case indefinite = "一直暂停"

    static func choices(paused: Bool) -> [Self] {
        allCases.filter { paused || $0 != .resume }
    }
}

extension AppController {
    func scheduleHistoryResume() {
        historyResumeTimer = nil
        guard prefs.onboarded, prefs.history, case .until(let end) = prefs.historyPause else { return }
        let timer = Timer(fire: end, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconcileHistoryPause() }
        }
        historyResumeTimer = AnyCancellable { timer.invalidate() }
        RunLoop.main.add(timer, forMode: .common)
    }

    func reconcileHistoryPause(now: Date = .now) {
        if prefs.historyPause.expired(at: now) {
            setHistoryPause(.recording)
        } else {
            scheduleHistoryResume()
        }
    }

    func setHistoryPause(_ next: HistoryPause) {
        guard prefs.onboarded, prefs.history, prefs.historyPause != next else { return }
        prefs.historyPause = next
    }

    @objc func enableHistory() {
        guard prefs.onboarded, !prefs.history else { return }
        var updated = prefs
        updated.history = true
        updated.historyPause = .recording
        prefs = updated
    }

    func historyPauseMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.font = .systemFont(ofSize: 14)
        for choice in HistoryPauseCommand.choices(paused: prefs.paused) {
            if choice == .indefinite { menu.addItem(.separator()) }
            let title: String = switch choice {
            case .resume: menuText("resume")
            case .fifteen: menuText("fifteen")
            case .custom: menuText("custom")
            case .indefinite: menuText("indefinite")
            }
            let command = menu.addItem(withTitle: title, action: #selector(chooseHistoryPause(_:)), keyEquivalent: "")
            command.target = self
            command.representedObject = choice
            if choice == .indefinite && prefs.historyPause == .indefinitely { command.state = .on }
            if choice == .resume { menu.addItem(.separator()) }
        }
        return menu
    }

    @objc func chooseHistoryPause(_ item: NSMenuItem) {
        guard let command = item.representedObject as? HistoryPauseCommand else { return }
        applyHistoryPause(command)
    }

    func applyHistoryPause(_ command: HistoryPauseCommand, now: Date = .now) {
        guard prefs.onboarded, prefs.history else { return }
        switch command {
        case .resume: setHistoryPause(.recording)
        case .fifteen: setHistoryPause(.until(now.addingTimeInterval(15 * 60)))
        case .indefinite: setHistoryPause(.indefinitely)
        case .custom:
            // Let either menu finish tracking before raising the native prompt.
            DispatchQueue.main.async { [weak self] in self?.askForPauseDuration() }
        }
    }

    private func askForPauseDuration() {
        guard prefs.history, presentationDepth == 0 else { return }
        let alert = NSAlert()
        alert.messageText = "暂停记录剪贴板"
        alert.informativeText = "输入暂停的分钟数。到时自动恢复，只记录之后新复制的内容。"
        let duration = NSTextField(string: "15")
        duration.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
        duration.setAccessibilityLabel("暂停分钟数")
        alert.accessoryView = duration
        alert.window.initialFirstResponder = duration
        let apply = alert.addButton(withTitle: "暂停")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        let edits = NotificationCenter.default.publisher(for: NSControl.textDidChangeNotification, object: duration)
            .sink { _ in apply.isEnabled = HistoryPause.timed(minutes: duration.stringValue, from: .now) != nil }
        defer { edits.cancel() }
        guard runModal({ alert.runModal() }) == .alertFirstButtonReturn,
              let pause = HistoryPause.timed(minutes: duration.stringValue, from: .now) else { return }
        setHistoryPause(pause)
    }
}

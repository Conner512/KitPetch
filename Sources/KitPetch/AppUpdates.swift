import AppKit
import Combine
import Sparkle

/// Keep a single update session alive when the settings window closes.
@MainActor
final class AppUpdates: NSObject, ObservableObject, SPUUpdaterDelegate, @preconcurrency SPUStandardUserDriverDelegate {
    static let releases = URL(string: "https://github.com/Conner512/KitPetch/releases")!
    private var controller: SPUStandardUpdaterController?
    private var subscriptions = Set<AnyCancellable>()
    private weak var owner: AppController?
    @Published private(set) var canCheck = false
    @Published private(set) var automatic = true
    @Published private(set) var reminder = false
    @Published private(set) var unavailable: String?
    @Published private(set) var lastCheck: Date?

    func start(for app: AppController) {
        guard controller == nil else { return }
        guard Bundle.main.bundleIdentifier == PermissionRecovery.appID,
              Bundle.main.bundleURL.pathExtension == "app" else {
            unavailable = "请使用已打包的应用检查更新。"
            return
        }
        owner = app
        let driver = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
        let updater = driver.updater
        do {
            try updater.start()
        } catch {
            unavailable = "在线更新未能启动，可从 GitHub 下载新版。"
            return
        }
        controller = driver
        updater.publisher(for: \.canCheckForUpdates).sink { [weak self] in self?.canCheck = $0 }
            .store(in: &subscriptions)
        updater.publisher(for: \.automaticallyChecksForUpdates).sink { [weak self] in self?.automatic = $0 }
            .store(in: &subscriptions)
        updater.publisher(for: \.lastUpdateCheckDate).sink { [weak self] in self?.lastCheck = $0 }
            .store(in: &subscriptions)
    }

    func setAutomatic(_ enabled: Bool) {
        controller?.updater.automaticallyChecksForUpdates = enabled
    }

    func check() {
        guard canCheck, let controller else { return }
        NSApp.activate()
        controller.checkForUpdates(nil)
    }

    var supportsGentleScheduledUpdateReminders: Bool { true }

    // Let the menu bar show a reminder without opening a window over a capture.
    // An explicit check brings Sparkle’s existing session to the front.
    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem,
                                                             andInImmediateFocus immediateFocus: Bool) -> Bool {
        false
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem,
                                                   state: SPUUserUpdateState) {
        reminder = true
    }

    func standardUserDriverWillFinishUpdateSession() { reminder = false }

    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool {
        guard let owner else { return false }
        guard owner.readyForUpdateRestart else {
            owner.inform("请稍后再安装更新", "请先完成截图、录制或导出，保存编辑内容并处理悬浮预览，然后重新检查更新。")
            return false
        }
        return true
    }
}

extension AppController {
    var readyForUpdateRestart: Bool {
        !isCapturing && advancedCapture == nil && pendingStillExports == 0 && pendingRecordingUpdates == 0
            && !panels.hasBusyRecording && !panels.hasPendingPreview && !editorDirty
    }
}

// A separate view preserves the template tint of both the normal and paused icons.
@MainActor
final class UpdateBadge: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let dot = NSBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5))
        NSColor.systemRed.setFill()
        dot.fill()
        NSColor.white.withAlphaComponent(0.94).setStroke()
        dot.lineWidth = 1
        dot.stroke()
    }

    func attach(to button: NSButton) {
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(false)
        button.addSubview(self)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 7),
            heightAnchor.constraint(equalToConstant: 7),
            centerXAnchor.constraint(equalTo: button.centerXAnchor, constant: 6.5),
            centerYAnchor.constraint(equalTo: button.centerYAnchor, constant: -6.5)
        ])
    }
}

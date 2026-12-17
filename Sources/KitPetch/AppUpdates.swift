import AppKit
import Combine
import Sparkle

/// Keep a single update session alive when the settings window closes.
@MainActor
final class AppUpdates: NSObject, ObservableObject, SPUUpdaterDelegate, @preconcurrency SPUStandardUserDriverDelegate {
    static let releases = URL(string: "https://github.com/Conner512/KitPetch/releases")!
    private let windowPlacement = UpdateWindowPlacement()
    private var controller: SPUStandardUpdaterController?
    private var subscriptions = Set<AnyCancellable>()
    private weak var owner: AppController?
    @Published private(set) var canCheck = false
    @Published private(set) var automatic = true
    // Only persist the identity of a validated offer, never a download URL.
    // An explicit check still goes through Sparkle and its signature checks.
    struct Offer: Codable, Equatable {
        let build: Int
        let version: String
    }

    private static let offerKey = "updates.pending.v1"
    private let defaults: UserDefaults
    private let installedBuild: Int
    @Published private(set) var offer: Offer?
    var reminder: Bool { offer != nil }
    @Published private(set) var unavailable: String?
    @Published private(set) var lastCheck: Date?

    init(defaults: UserDefaults = .standard,
         installedBuild: Int = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0) {
        self.defaults = defaults
        self.installedBuild = installedBuild
        super.init()
        if let data = defaults.data(forKey: Self.offerKey) {
            if let saved = try? JSONDecoder().decode(Offer.self, from: data), saved.build > installedBuild {
                offer = saved
            } else {
                defaults.removeObject(forKey: Self.offerKey)
            }
        }
    }

    func start(for app: AppController) {
        guard controller == nil else { return }
        guard Bundle.main.bundleIdentifier == PermissionRecovery.appID,
              Bundle.main.bundleURL.pathExtension == "app" else {
            unavailable = "请使用已打包的应用检查更新。"
            return
        }
        owner = app
        windowPlacement.observe { [weak app] in app?.settings }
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
        windowPlacement.prepareForCheck()
        controller.checkForUpdates(nil)
    }

    func standardUserDriverWillShowModalAlert() { windowPlacement.willShowModalAlert() }
    func standardUserDriverDidShowModalAlert() { windowPlacement.didShowModalAlert() }

    var supportsGentleScheduledUpdateReminders: Bool { true }

    // Let the menu bar show a reminder without opening a window over a capture.
    // An explicit check brings Sparkle’s existing session to the front.
    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem,
                                                             andInImmediateFocus immediateFocus: Bool) -> Bool {
        false
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        found(build: item.versionString, version: item.displayVersionString)
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem,
                                                   state: SPUUserUpdateState) {
        // Sparkle can also resume a previously downloaded update.
        found(build: update.versionString, version: update.displayVersionString)
    }

    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate item: SUAppcastItem,
                 state: SPUUserUpdateState) {
        if choice == .skip { skipped(build: item.versionString) }
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        clearOffer()
    }

    // Dismissal, "remind me later", connection errors, and cancelled installs
    // all finish a presentation session without resolving the offered update.
    func found(build: String, version: String) {
        guard let number = Int(build), number > installedBuild else { return }
        let value = Offer(build: number, version: version.isEmpty ? build : version)
        guard offer != value else { return }
        defaults.set(try? JSONEncoder().encode(value), forKey: Self.offerKey)
        offer = value
    }

    func skipped(build: String) {
        guard let number = Int(build), offer?.build == number else { return }
        clearOffer()
    }

    private func clearOffer() {
        defaults.removeObject(forKey: Self.offerKey)
        offer = nil
    }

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

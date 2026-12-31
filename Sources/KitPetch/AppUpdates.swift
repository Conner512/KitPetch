import AppKit
import Combine
import OSLog
import Sparkle

enum UpdateChannel: String {
    case main, beta

    /// Only the branch component changes. The signed app bundle supplies the
    /// repository and the filename, never a URL saved in user preferences.
    func feedURL(from main: URL) -> URL {
        guard self == .beta else { return main }
        return main.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(rawValue).appendingPathComponent(main.lastPathComponent)
    }

    var offerKey: String { self == .main ? "updates.pending.v1" : "updates.pending.beta.v1" }
    var dateKey: String { "updates.lastCheck." + rawValue }
}

/// Sparkle 2.11 wraps a failed feed request in the appcast, download and
/// temporary-data drivers. Package downloads do not have this three-level chain.
/// Use it only to explain a failed check, never to retry or authorize an update.
enum UpdateCheckFailure: Equatable {
    case http(Int), network(Int)

    init?(_ error: Error) {
        func download(_ value: Any?) -> NSError? {
            guard let error = value as? NSError, error.domain == SUSparkleErrorDomain,
                  error.code == Int(SUError.downloadError.rawValue) else { return nil }
            return error
        }
        guard let feed = download(error as NSError),
              let request = download(feed.userInfo[NSUnderlyingErrorKey]),
              let response = download(request.userInfo[NSUnderlyingErrorKey]) else { return nil }

        if let cause = response.userInfo[NSUnderlyingErrorKey] as? NSError {
            guard cause.domain == NSURLErrorDomain else { return nil }
            switch URLError.Code(rawValue: cause.code) {
            case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
                 .dnsLookupFailed, .notConnectedToInternet:
                self = .network(cause.code)
            default: return nil
            }
            return
        }

        // SPUDownloader reports HTTP status only in this message. Reject
        // unrecognized formats and never display or log the embedded URL.
        guard let message = response.userInfo[NSLocalizedDescriptionKey] as? String,
              message.hasPrefix("A network error occurred while downloading "),
              let status = Int(message.dropLast().suffix(3)), (400...599).contains(status),
              message.hasSuffix(". \(HTTPURLResponse.localizedString(forStatusCode: status)) (\(status))") else { return nil }
        self = .http(status)
    }

    var code: String {
        switch self {
        case let .http(status): return "HTTP \(status)"
        case let .network(number): return "NSURLError \(number)"
        }
    }

    func suggestion(language: String? = nil) -> String {
        let key: String
        switch self {
        case .http: key = "updateHTTPError"
        case .network(NSURLErrorTimedOut): key = "updateTimeout"
        case .network: key = "updateNetworkError"
        }
        return RecordingStrings.text(key, table: "Menu", language: language, code)
    }

    static func presentationError(_ error: Error) -> Error {
        let original = error as NSError
        guard original.localizedRecoverySuggestion == nil, let failure = Self(error) else { return error }
        var details = original.userInfo
        details[NSLocalizedRecoverySuggestionErrorKey] = failure.suggestion()
        return NSError(domain: original.domain, code: original.code, userInfo: details)
    }
}

/// A scheduled alert kept in the background would leave a live session
/// pointing at the previous branch. The badge already holds the validated
/// offer. Finish this cycle so the next check always reads the selected feed.
@MainActor
private final class UpdateUserDriver: SPUStandardUserDriver {
    weak var app: AppController?

    override func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        super.showUpdaterError(UpdateCheckFailure.presentationError(error), acknowledgement: acknowledgement)
    }

    override func showInstallingUpdate(withApplicationTerminated terminated: Bool,
                                       retryTerminatingApplication retry: @escaping () -> Void) {
        super.showInstallingUpdate(withApplicationTerminated: terminated, retryTerminatingApplication: retry)
        app?.updates.restart.installerReady(applicationTerminated: terminated) { [weak app] in
            // Do not generate a second quit event if a new edit is in progress.
            // The original event still goes through the delegate's safety check.
            guard let app, app.readyForUpdateRestart, !app.comparisons.hasPendingWrites,
                  NSApp.modalWindow == nil else { return }
            NSApp.terminate(nil)
        }
    }

    override func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState,
                                  reply: @escaping (SPUUserUpdateChoice) -> Void) {
        if !state.userInitiated && state.stage == .notDownloaded {
            reply(.dismiss)
        } else if state.userInitiated, let request = app?.updates.takeMenuUpdate(),
                  request.matches(build: item.versionString, version: item.displayVersionString,
                                  channel: item.channel, stage: state.stage),
                  item.signingValidationStatus == .succeeded, !item.isInformationOnlyUpdate, !item.isMajorUpgrade {
            // The standard showUpdateFound normally closes the checking panel. Dismiss
            // that UI before Sparkle takes over download, verification and final confirmation.
            super.dismissUpdateInstallation()
            reply(.install)
        } else {
            super.showUpdateFound(with: item, state: state, reply: reply)
        }
    }
}

/// Keep a single update session alive when the settings window closes.
@MainActor
final class AppUpdates: NSObject, ObservableObject, SPUUpdaterDelegate, @preconcurrency SPUStandardUserDriverDelegate {
    private static let log = Logger(subsystem: "com.conner.kitpetch", category: "UpdateCheck")
    static let releases = URL(string: "https://github.com/Conner512/KitPetch/releases")!
    let restart = UpdateRestart()
    private let windowPlacement = UpdateWindowPlacement()
    private var updater: SPUUpdater?
    private var subscriptions = Set<AnyCancellable>()
    private weak var owner: AppController?
    @Published private(set) var canCheck = false
    @Published private(set) var automatic = true
    @Published private(set) var intervalHours = 24
    @Published private(set) var schedule = UpdateSchedule()
    private var clock: UpdateClock?
    private var alarm: AnyCancellable?
    // Only persist the identity of a validated offer, never a download URL.
    // An explicit check still goes through Sparkle and its signature checks.
    struct Offer: Codable, Equatable {
        let build: Int
        let version: String
    }

    struct MenuUpdate: Equatable {
        let channel: UpdateChannel
        let offer: Offer

        var title: String {
            let version = offer.version.trimmingCharacters(in: .whitespacesAndNewlines)
            let number = version.first == "v" || version.first == "V" ? String(version.dropFirst()) : version
            return RecordingStrings.text("update", table: "Menu", number.isEmpty ? String(offer.build) : number)
        }

        func matches(build: String, version: String, channel itemChannel: String?, stage: SPUUserUpdateStage) -> Bool {
            // Replying .install at the installing stage could immediately quit the app.
            (stage == .notDownloaded || stage == .downloaded) &&
                itemChannel == (channel == .beta ? UpdateChannel.beta.rawValue : nil) &&
                Int(build) == offer.build && (version.isEmpty ? build : version) == offer.version
        }
    }

    var menuUpdate: MenuUpdate? { offer.map { MenuUpdate(channel: channel, offer: $0) } }
    private var requestedUpdate: MenuUpdate?

    private static let betaKey = "updates.betaEnabled"
    @Published private(set) var betaEnabled: Bool
    @Published private(set) var channelLocked = false
    var channel: UpdateChannel { betaEnabled ? .beta : .main }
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
        betaEnabled = defaults.bool(forKey: Self.betaKey)
        super.init()
        if let saved = UpdateClock.load(from: defaults) {
            clock = saved
            schedule = saved.schedule
            automatic = saved.enabled
        }
        restoreChannel()
    }

    private func restoreChannel() {
        lastCheck = defaults.object(forKey: channel.dateKey) as? Date
        if let data = defaults.data(forKey: channel.offerKey),
           let saved = try? JSONDecoder().decode(Offer.self, from: data), saved.build > installedBuild {
            offer = saved
        } else {
            clearOffer()
        }
    }

    func feedURLString(for updater: SPUUpdater) -> String? {
        guard let address = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              let main = URL(string: address) else { return nil }
        return channel.feedURL(from: main).absoluteString
    }

    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        betaEnabled ? [UpdateChannel.beta.rawValue] : []
    }

    func setBetaEnabled(_ enabled: Bool) {
        guard enabled != betaEnabled, !channelLocked, updater?.sessionInProgress != true else { return }
        defaults.set(enabled, forKey: Self.betaKey)
        betaEnabled = enabled
        restoreChannel()
        guard automatic, let updater else { return }
        if schedule.usesClock {
            updater.checkForUpdateInformation()
        } else {
            updater.resetUpdateCycle()
        }
    }

    func start(for app: AppController) {
        guard updater == nil else { return }
        guard Bundle.main.bundleIdentifier == PermissionRecovery.appID,
              Bundle.main.bundleURL.pathExtension == "app" else {
            unavailable = "请使用已打包的应用检查更新。"
            return
        }
        owner = app
        windowPlacement.observe { [weak app] in app?.settings }
        let driver = UpdateUserDriver(hostBundle: .main, delegate: self)
        driver.app = app
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: self)
        // Keep the app's regular Sparkle timer off while a wall-clock
        // schedule is active, including the first run-loop after startup.
        if schedule.usesClock && updater.automaticallyChecksForUpdates {
            updater.automaticallyChecksForUpdates = false
        }
        do {
            try updater.start()
        } catch {
            unavailable = "在线更新未能启动，可从 GitHub 下载新版。"
            return
        }
        self.updater = updater
        updater.publisher(for: \.sessionInProgress).removeDuplicates()
            .sink { [weak self] in
                self?.channelLocked = $0
                if !$0 {
                    self?.requestedUpdate = nil
                    self?.restart.reset()
                }
            }.store(in: &subscriptions)
        updater.publisher(for: \.canCheckForUpdates).sink { [weak self] in self?.canCheck = $0 }
            .store(in: &subscriptions)
        updater.publisher(for: \.automaticallyChecksForUpdates).sink { [weak self] value in
            guard let self, !self.schedule.usesClock else { return }
            self.automatic = value
        }.store(in: &subscriptions)
        updater.publisher(for: \.updateCheckInterval).sink { [weak self] seconds in
            guard seconds.isFinite, (3600...86400).contains(seconds) else { return }
            self?.intervalHours = Int(seconds / 3600)
        }.store(in: &subscriptions)
        // Before channel selection existed, Sparkle's shared date belonged to main.
        if lastCheck == nil, defaults.object(forKey: Self.betaKey) == nil, let date = updater.lastUpdateCheckDate {
            recordCheck(date)
        }

        let center = NotificationCenter.default
        Publishers.Merge3(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification),
                          center.publisher(for: .NSSystemTimeZoneDidChange),
                          center.publisher(for: .NSSystemClockDidChange))
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.armClock() }
            .store(in: &subscriptions)
        armClock()
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        // A delayed Sparkle cycle reset can race with disabling automatic
        // checks and changing feeds. Never let it issue an unwanted request.
        if updateCheck == .updatesInBackground && (!automatic || schedule.usesClock) {
            throw CancellationError()
        }
        recordCheck(updater.lastUpdateCheckDate ?? .now)
    }

    private func recordCheck(_ date: Date) {
        lastCheck = date
        defaults.set(date, forKey: channel.dateKey)
    }

    func setAutomatic(_ enabled: Bool) {
        guard enabled != automatic else { return }
        automatic = enabled
        applySchedule()
    }

    func setSchedule(_ value: UpdateSchedule) {
        guard value.valid, value != schedule else { return }
        schedule = value
        applySchedule()
    }

    func setIntervalHours(_ hours: Int) {
        guard !schedule.usesClock, (1...24).contains(hours), hours != intervalHours else { return }
        updater?.updateCheckInterval = TimeInterval(hours * 3600)
    }

    private func applySchedule() {
        let setting = UpdateClock(schedule: schedule, enabled: automatic, anchor: .now)
        setting.save(to: defaults)
        clock = schedule.usesClock ? setting : nil
        let intervalEnabled = automatic && !schedule.usesClock
        if let updater, updater.automaticallyChecksForUpdates != intervalEnabled {
            updater.automaticallyChecksForUpdates = intervalEnabled
            if !intervalEnabled { updater.resetUpdateCycle() }
        }
        armClock()
    }

    private func armClock() {
        alarm = nil
        guard let updater, var clock, automatic else { return }
        let step = clock.advance(now: .now, lastCheck: lastCheck)
        if clock != self.clock {
            self.clock = clock
            clock.save(to: defaults)
        }
        if let next = step.next {
            let timer = Timer(fire: next, interval: 0, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.armClock() }
            }
            alarm = AnyCancellable { timer.invalidate() }
            RunLoop.main.add(timer, forMode: .common)
        }
        // Use Sparkle's signed information probe. It updates the existing
        // delegate/badge without opening an alert or holding a session.
        if step.due && !updater.sessionInProgress {
            updater.checkForUpdateInformation()
        }
    }

    func check(requesting update: MenuUpdate? = nil) {
        guard canCheck, let updater else { return }
        // An active session can only be brought forward. Never turn a previous
        // manual check into an implicit download by clicking the menu again.
        if !updater.sessionInProgress {
            requestedUpdate = update == menuUpdate ? update : nil
        }
        NSApp.activate()
        windowPlacement.prepareForCheck()
        updater.checkForUpdates()
    }

    fileprivate func takeMenuUpdate() -> MenuUpdate? {
        defer { requestedUpdate = nil }
        return requestedUpdate == menuUpdate ? requestedUpdate : nil
    }

    func standardUserDriverWillShowModalAlert() { windowPlacement.willShowModalAlert() }
    func standardUserDriverDidShowModalAlert() { windowPlacement.didShowModalAlert() }

    var supportsGentleScheduledUpdateReminders: Bool { true }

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

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        guard let error, let failure = UpdateCheckFailure(error) else { return }
        Self.log.error("Feed request failed channel=\(self.channel.rawValue, privacy: .public) check=\(updateCheck.rawValue, privacy: .public) code=\(failure.code, privacy: .public)")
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
        defaults.set(try? JSONEncoder().encode(value), forKey: channel.offerKey)
        offer = value
    }

    func skipped(build: String) {
        guard let number = Int(build), offer?.build == number else { return }
        clearOffer()
    }

    private func clearOffer() {
        defaults.removeObject(forKey: channel.offerKey)
        offer = nil
    }

    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool {
        guard let owner else { return false }
        return restart.canRelaunch(owner)
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        guard let owner else { return false }
        return restart.postponeIfNeeded(owner.comparisons, resume: installHandler)
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        restart.willRelaunch()
    }
}

extension AppController {
    var readyForUpdateRestart: Bool {
        !isCapturing && !isPresenting && advancedCapture == nil && pendingStillExports == 0 && pendingRecordingUpdates == 0
            && !panels.hasBusyRecording && !panels.hasPendingPreview && !editorNeedsOutput && !editorDirty
            && comparisons.session?.hasAnnotations != true && presentationDepth == 0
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

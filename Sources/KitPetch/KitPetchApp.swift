import AppKit
import Combine
import SwiftUI
import ServiceManagement

@main
enum KitPetchMain {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppController()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    // A borderless history panel can be the only interactive window in an
    // accessory app. It must participate in main-window keyboard routing even
    // when no settings or editor window exists. Leave Quick Look secondary.
    override var canBecomeMain: Bool { !styleMask.contains(.titled) }
    weak var historyKeyObserver: HistoryKeyEvents.Observer?

    override func keyDown(with event: NSEvent) {
        // Direct window delivery can bypass the application-level monitor.
        // Events already handled by that monitor never reach the responder chain.
        if historyKeyObserver?.consume(event, in: self) == true { return }
        super.keyDown(with: event)
    }
}

@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate, ObservableObject {
    let defaults: UserDefaults
    let updates: AppUpdates
    @Published var prefs: Preferences {
        didSet {
            prefs.save(defaults)
            if prefs.assistant != oldValue.assistant { refreshAssistant() }
            if prefs.previewOnLeft != oldValue.previewOnLeft { panels.previewOnLeft = prefs.previewOnLeft }
            if prefs.previewSeconds != oldValue.previewSeconds {
                panels.changeDuration(to: prefs.previewSeconds)
            }
            if oldValue.appearance != prefs.appearance { NSApp.appearance = prefs.appearance.value }
            if oldValue.recording != prefs.recording || oldValue.excluded != prefs.excluded {
                updateMonitor()
            }
            if oldValue.historyPause != prefs.historyPause || oldValue.history != prefs.history {
                scheduleHistoryResume()
                refreshPanel()
            }
            if isCapturing && prefs.hideIslandDuringCapture != oldValue.hideIslandDuringCapture {
                shelf.setCapturing(true, hide: prefs.hideIslandDuringCapture)
            }
            panels.comparisonEnabled = prefs.comparison.enabled
            if servicesStarted {
                comparisons.configure(prefs)
                if prefs.fileTray != oldValue.fileTray || prefs.musicControls != oldValue.musicControls ||
                    prefs.playbackSource != oldValue.playbackSource {
                    shelf.configure(files: prefs.fileTray, music: prefs.musicControls, source: prefs.playbackSource)
                }
                if prefs.recognizeImages != oldValue.recognizeImages || prefs.recording != oldValue.recording ||
                    prefs.excluded != oldValue.excluded {
                    configureImageText()
                }
            }
        }
    }

    // Resolve a just-picked app while Launch Services is still indexing it.
    // Paths live only in memory. The stored exclusion is its bundle ID.
    var preferredExclusionURLs = [String: URL]()
    let keys: HotKeys
    let clipboard: ClipboardService
    let pasteSelectedText = PassthroughSubject<Void, Never>()
    let captureService = CaptureService()
    let capturePalette = CapturePalette()
    var advancedCapture: AdvancedCapture?
    var presentationSession: PresentationSession?
    var isPresenting: Bool { presentationSession != nil }
    private var stillCaptureActive = false
    private var reopenRequest: DispatchWorkItem?
    private var pendingShortcut: (action: ShortcutAction, selection: MenuRecordingTarget)?
    var pendingRecordingUpdates = 0
    var pendingStillExports = 0
    let imageText: HistoryImageText
    let screenText = ScreenTextSession()
    let shelf: TopShelfController
    private var servicesStarted = false
    let panels: ImagePanels
    private(set) var assistant: AssistantDesktop?
    let comparisons: ComparisonService
    var comparisonWindow: NSWindow?
    lazy var store = HistoryStore(directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("KitPetch", isDirectory: true), days: prefs.days,
        byteLimit: HistoryStore.bytes(forMB: prefs.storageLimitMB) ?? HistoryStore.defaultByteLimit)
    private var status: NSStatusItem?
    private let updateBadge = UpdateBadge(frame: .zero)
    private var statusMenuSession: StatusMenuSession?
    private var timer: Timer?
    var historyResumeTimer: AnyCancellable?
    private var events = Set<AnyCancellable>()
    let historyMotion = HistoryMotion()
    private(set) var historyDismissal: HistoryDismissal?
    private(set) var historyPlayback = HistoryInlinePlayback()
    var panel: NSPanel? {
        didSet {
            guard panel !== oldValue else { return }
            presentationSession?.historyChanged(panel)
            historyPlayback.stop()
            if panel != nil { historyPlayback = HistoryInlinePlayback() }
            historyDismissal = panel.map { HistoryDismissal(owner: self, panel: $0) }
        }
    }
    var quickLook: NSPanel?
    var quickItem: ClipRecord?
    var historyTarget: String?
    var editor: NSWindow?
    // A pending original still needs quit/restart protection. It is not an
    // edit. At close time SwiftUI may not have delivered onChange yet.
    var editorNeedsOutput = false
    var editorDirtyCheck: (() -> Bool)?
    private var reportedEditorDirty = false
    var editorDirty: Bool {
        get { editorDirtyCheck?() ?? reportedEditorDirty }
        set { reportedEditorDirty = newValue }
    }
    var editorReference: ShotReference?
    var editorRecord: UUID? { editorReference?.recordID }
    var settings: NSWindow?
    var welcome: NSWindow?
    @Published var isCapturing = false {
        didSet {
            if isCapturing { cancelReopen() }
            refreshAssistant()
            if servicesStarted && isCapturing && screenText.active {
                keys.setScreenTextCancel(nil)
                screenText.cancel()
            }
            shelf.setCapturing(isCapturing, hide: prefs.hideIslandDuringCapture)
        }
    }
    var presentationDepth = 0
    @Published var section = SettingsSection.general
    @Published var settingsSearch = ""
    @Published var showingSettingsHelp = false
    var presentEditAlert: @MainActor (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }
    var onToast: ((String) -> Void)?
    var toastPanel: NSPanel?
    var hideToast: DispatchWorkItem?

    init(defaults: UserDefaults = .standard, store: HistoryStore? = nil, clipboard: ClipboardService? = nil,
         imageText: HistoryImageText? = nil, comparisons: ComparisonService? = nil,
         updates: AppUpdates? = nil, panels previewPanels: ImagePanels? = nil) {
        self.panels = previewPanels ?? ImagePanels()
        self.comparisons = comparisons ?? ComparisonService()
        self.defaults = defaults
        self.updates = updates ?? AppUpdates(defaults: defaults)
        self.shelf = TopShelfController(defaults: defaults)
        self.prefs = Preferences.load(defaults)
        self.keys = HotKeys(defaults: defaults)
        self.clipboard = clipboard ?? ClipboardService()
        self.imageText = imageText ?? HistoryImageText()
        super.init()
        panels.comparisonEnabled = prefs.comparison.enabled
        panels.comparisonBlocked = { [weak self] shot in
            self?.toast(shot.restriction?.message ?? ShotRestriction(.unknown).message, warning: true)
        }
        if let store { self.store = store }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let id = Bundle.main.bundleIdentifier, let other = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .first(where: { $0.processIdentifier != getpid() && !$0.isTerminated }) {
            other.activate(options: [])
            NSApp.terminate(nil)
            return
        }
        PreviewAttachment.recoverPreviousDrops()
        NSApp.appearance = prefs.appearance.value
        updates.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &events)
        updates.start(for: self)
        installMainMenu()
        installStatusItem(NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength))
        keys.onAction = { [weak self] action in self?.requestShortcut(action) }
        clipboard.onNew = { [weak self] clip, source in
            guard let self, self.prefs.recording else { return }
            self.store.add(clip, source: source)
        }
        clipboard.onError = { [weak self] in self?.toast($0, warning: true) }
        if prefs.onboarded { start() } else { showWelcome() }
    }

    func installStatusItem(_ status: NSStatusItem) {
        self.status = status
        if let button = status.button { updateBadge.attach(to: button) }
        // Resolve the button at click time. macOS can move it between displays
        // or change its position as other menu bar items appear.
        panels.statusItemAnchor = { [weak status] in
            guard let button = status?.button, let window = button.window,
                  !button.bounds.isEmpty else { return nil }
            return window.convertToScreen(button.convert(button.bounds, to: nil)).center
        }
        updates.$offer.map { $0 != nil }.removeDuplicates().sink { [weak self] available in
            self?.refreshStatusIcon(updateAvailable: available)
        }.store(in: &events)
        let menu = NSMenu()
        menu.delegate = self
        status.menu = menu
    }

    func startAssistant() {
        guard assistant == nil else { return }
        let desktop = AssistantDesktop(defaults: defaults, panels: panels)
        assistant = desktop
        desktop.onShortcut = { [weak self] action in self?.handle(action) }
        desktop.onSettings = { [weak self] in
            self?.showingSettingsHelp = false
            self?.showSettings(.assistant)
        }
        refreshAssistant()
    }

    private func refreshAssistant() {
        assistant?.configure(prefs.assistant, capturing: isCapturing || capturePalette.isVisible)
    }

    func start() {
        guard !servicesStarted else { return }
        servicesStarted = true
        startAssistant()
        comparisons.closeWindow = { [weak self] in self?.comparisonWindow?.close() }
        comparisons.onFailure = { [weak self] message in self?.toast(message, warning: true) }
        comparisons.configure(prefs)
        shelf.onCopy = { [weak self] names in
            guard let self, clipboard.write(.text(names)) else { return }
            toast("已复制文件名")
        }
        shelf.onError = { [weak self] in self?.toast($0, warning: true) }
        shelf.configure(files: prefs.fileTray, music: prefs.musicControls, source: prefs.playbackSource)
        imageText.onChange = { [weak self] in self?.refreshPanel() }
        configureImageText()
        store.onError = { [weak self] in self?.toast($0, warning: true) }
        store.$records.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in
            guard let self else { return }
            self.imageText.sync(with: self.store)
            self.validateOpenRecords()
        }.store(in: &events)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.assistant?.reposition()
                self?.shelf.reposition()
                self?.panels.arrange()
                self?.closeHistory(animated: false)
            }.store(in: &events)
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.store.purge()
                self?.comparisons.purgeIfNeeded()
            }
        }
        timer?.tolerance = 8
        keys.start()
        keys.appActivationChanged(NSApp.isActive)
        let workspace = NSWorkspace.shared.notificationCenter
        Publishers.MergeMany([NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                              NSWorkspace.sessionDidResignActiveNotification].map { workspace.publisher(for: $0) })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.cancelReopen()
                self?.keys.cancelRecording()
                self?.closeHistory(animated: false)
            }.store(in: &events)
        keys.observeWake(in: workspace, active: { NSApp.isActive }) { [weak self] in
            self?.panels.arrange()
        }
        let center = NotificationCenter.default
        Publishers.Merge3(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification),
                          center.publisher(for: .NSSystemClockDidChange),
                          center.publisher(for: .NSSystemTimeZoneDidChange))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reconcileHistoryPause() }
            .store(in: &events)
        reconcileHistoryPause()
        updateMonitor()
        if let issue = keys.issue { toast(issue, warning: true) }
    }

    func updateMonitor() {
        clipboard.monitor(enabled: prefs.recording, excluding: prefs.excluded)
        refreshStatusIcon(updateAvailable: updates.reminder)
    }

    private func refreshStatusIcon(updateAvailable: Bool) {
        guard let button = status?.button else { return }
        let title = prefs.recording ? "KitPetch" : (prefs.history ? "KitPetch · 记录已暂停" : "KitPetch · 历史已关闭")
        let description = updateAvailable ? title + " · 有新版本可用" : title
        button.image = KitPetchBrand.statusIcon(paused: !prefs.recording)
        button.toolTip = description
        button.setAccessibilityLabel(description)
        updateBadge.isHidden = !updateAvailable
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Launch Services may deliver a reopen immediately before a shortcut.
        // Consume it here so AppKit cannot order a background settings window
        // in front of the capture target while the shortcut is being dispatched.
        cancelReopen()
        guard canReopenWindow else { return false }
        let request = DispatchWorkItem { [weak self] in
            guard let self, self.canReopenWindow else { return }
            self.reopenRequest = nil
            if let welcome = self.welcome { self.focus(welcome) }
            else if let editor = self.editor { self.focusEditor(editor) }
            else { self.showSettings() }
        }
        reopenRequest = request
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: request)
        return false
    }

    var canReopenWindow: Bool {
        pendingShortcut == nil && !isCapturing && !isPresenting && !screenText.active &&
            !capturePalette.isVisible && panel == nil && presentationDepth == 0
    }

    func cancelReopen() {
        reopenRequest?.cancel()
        reopenRequest = nil
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let reply = updates.restart.terminationReply(for: self) { return reply }
        if let session = advancedCapture {
            session.requestEnd()
            return .terminateCancel
        }
        if pendingStillExports > 0 {
            toast("图片副本正在导出，完成后再退出。", warning: true)
            return .terminateCancel
        }
        if panels.hasBusyRecording || pendingRecordingUpdates > 0 {
            toast("录制正在导出，完成后再退出。", warning: true)
            return .terminateCancel
        }
        if (editorDirty || editorNeedsOutput || panels.hasPendingPreview) && !confirmDiscard() { return .terminateCancel }
        if comparisons.hasPendingWrites {
            Task { @MainActor [comparisons] in
                await comparisons.finishPendingWrites()
                sender.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        cancelReopen()
        stopPresentation()
        pendingShortcut = nil
        closeHistory(animated: false)
        assistant?.hide()
        assistant = nil
        capturePalette.close()
        panels.closeAllPreviews()
        statusMenuSession?.dismiss()
        statusMenuSession = nil
        timer?.invalidate()
        historyResumeTimer = nil
        comparisonWindow?.close()
        shelf.stop()
        screenText.cancel()
        imageText.reset()
        clipboard.shutdown()
        keys.stop()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender !== editor || !editorDirty || confirmDiscardEdits()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === welcome {
            welcome = nil
            if !prefs.onboarded { DispatchQueue.main.async { NSApp.terminate(nil) } }
        }
        if window === comparisonWindow {
            comparisons.session?.close()
            window.contentView = nil
            comparisonWindow = nil
        }
        if window === settings {
            showingSettingsHelp = false
            settingsSearch = ""
            settings = nil
        }
        if window === panel { panel = nil; historyTarget = nil; quickLook?.close() }
        if window === editor {
            let reference = editorReference
            editor = nil
            editorReference = nil
            editorDirtyCheck = nil
            editorNeedsOutput = false
            editorDirty = false
            if let reference {
                // A completed edit already retired the old pixels. On cancel,
                // restore only a still-accessible preview that has not been closed.
                panels.removeInvalidPreviews { store.isCurrentAndAccessible($0) }
                panels.endEditing(reference)
            }
        }
        if window === quickLook {
            window.parent?.removeChildWindow(window)
            window.contentView = nil
            quickLook = nil
            quickItem = nil
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === panel else { return }
        historyDismissal?.resignedKey()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        keys.appActivationChanged(true)
        historyDismissal?.activationFinished()
    }

    func applicationDidResignActive(_ notification: Notification) {
        cancelReopen()
        keys.appActivationChanged(false)
        statusMenuSession?.dismiss()
        if !isCapturing { historyDismissal?.deactivated() }
    }

    private func installMainMenu() {
        let main = NSMenu()
        let app = main.addItem(withTitle: "KitPetch", action: nil, keyEquivalent: "")
        app.submenu = NSMenu()
        app.submenu?.addItem(withTitle: "设置…", action: #selector(openSettings), keyEquivalent: ",").target = self
        app.submenu?.addItem(withTitle: "退出 KitPetch", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = main.addItem(withTitle: "编辑", action: nil, keyEquivalent: "")
        edit.submenu = NSMenu(title: "编辑")
        for (title, action, key) in [("撤销", "undo:", "z"), ("重做", "redo:", "Z"), ("剪切", "cut:", "x"),
                                     ("复制", "copy:", "c"), ("粘贴", "paste:", "v"), ("全选", "selectAll:", "a")] {
            edit.submenu?.addItem(withTitle: title, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        let window = main.addItem(withTitle: "窗口", action: nil, keyEquivalent: "")
        window.submenu = NSMenu(title: "窗口")
        window.submenu?.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        NSApp.mainMenu = main
    }

    func menuWillOpen(_ menu: NSMenu) {
        statusMenuSession = StatusMenuSession(menu: menu)
        keys.statusMenu(menu, tracking: true)
    }

    func menuDidClose(_ menu: NSMenu) {
        keys.statusMenu(menu, tracking: false)
        statusMenuSession = nil
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard statusMenuSession == nil || menu.items.isEmpty else { return }
        menu.removeAllItems()
        menu.showsStateColumn = false
        menu.autoenablesItems = false
        // Size the actual set of commands, including the short recording menu.
        defer {
            StatusMenuLayout.apply(to: menu, availableHeight: screen?.visibleFrame.height ?? .infinity,
                                   fullMenu: prefs.onboarded && advancedCapture == nil && !isPresenting)
        }
        @discardableResult
        func add(_ name: String, _ icon: String, _ action: Selector?, localKey: String = "") -> NSMenuItem {
            let item = NSMenuItem(title: name, action: action, keyEquivalent: localKey)
            item.target = self
            item.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
            #if compiler(>=6.4)
            if #available(macOS 27, *) { item.preferredImageVisibility = .visible }
            #endif
            menu.addItem(item)
            return item
        }
        if !prefs.onboarded {
            add(menuText("start"), "hand.wave", #selector(openSettings))
            menu.addItem(.separator())
        } else if let session = presentationSession {
            add(RecordingStrings.text("presentationStop"), "xmark.circle", #selector(endPresentation(_:)))
                .representedObject = session.id
            menu.addItem(.separator())
        } else if let session = advancedCapture {
            if let pause = session.pauseTitle {
                add(pause, pause == "暂停录制" ? "pause.circle" : "play.circle", #selector(pauseAdvanced(_:)))
                    .representedObject = session
            }
            let item = add(session.menuTitle, "stop.circle", #selector(endAdvanced(_:)))
            item.representedObject = session
            item.isEnabled = session.canEnd
            return
        } else {
            let layout = prefs.menu
            for group in MenuGroup.allCases {
                let start = menu.numberOfItems
                for command in layout.commands(in: group) where layout.visible.contains(command) {
                    switch command {
                    case .screenText where screenText.active:
                        add(menuText("cancelScreenText"), "xmark.circle", #selector(cancelScreenText))
                    case .pauseHistory where prefs.history:
                        let item = add(prefs.historyPause.menuTitle, prefs.recording ? "pause.circle" : "play.circle", nil)
                        item.submenu = historyPauseMenu()
                    case .pauseHistory:
                        add(menuText("enableHistory"), "play.circle", #selector(enableHistory))
                    case .shelf:
                        guard prefs.fileTray || prefs.musicControls else { continue }
                        let playback = prefs.playbackSource == .system ? "playback" : "music"
                        add(menuText(prefs.fileTray ? "files" : playback), prefs.fileTray ? "tray" : "play.circle", #selector(openShelf))
                    case .help:
                        add(command.title, command.icon, #selector(help))
                    case .closePins:
                        add(command.title, command.icon, #selector(closePins)).isEnabled = panels.hasPins
                    default:
                        let item = add(command.title, command.icon, #selector(menuShortcut(_:)))
                        item.representedObject = command.rawValue
                        if command == .collapsePins { item.isEnabled = panels.hasVisiblePins }
                        if command == .restorePins { item.isEnabled = panels.hasCollapsedPins }
                        if let shortcut = command.shortcut { keys.configureMenuShortcut(item, for: shortcut) }
                        if command == .videoWindow { item.toolTip = menuText("windowHint") }
                    }
                }
                if menu.numberOfItems > start { menu.addItem(.separator()) }
            }
        }
        if prefs.onboarded {
            add(menuText("settings"), "gearshape", #selector(openSettings), localKey: ",")
            let update = updates.menuUpdate
            add(update?.title ?? menuText("check"), update == nil ? "arrow.triangle.2.circlepath" : "arrow.down.circle.fill",
                #selector(showUpdate(_:))).representedObject = update
        }
        add(menuText("quit"), "power", #selector(quit), localKey: "q")
    }

    @objc private func endPresentation(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID, id == presentationSession?.id else { return }
        stopPresentation()
    }

    @objc private func pauseAdvanced(_ sender: NSMenuItem) {
        guard let session = sender.representedObject as? AdvancedCapture, session === advancedCapture,
              session.pauseTitle == sender.title else { return }
        session.togglePause()
    }

    @objc private func endAdvanced(_ sender: NSMenuItem) {
        // The menu stays frozen during tracking. A stale Cancel command
        // must never finish and save a recording that has since started.
        guard let session = sender.representedObject as? AdvancedCapture, session === advancedCapture,
              session.canEnd, session.menuTitle == sender.title else { return }
        session.requestEnd()
    }

    @objc private func menuShortcut(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let command = MenuCommand(rawValue: raw) else { return }
        switch command {
        case .videoWindow: requestShortcut(.video, selection: .window)
        case .videoScreen: requestShortcut(.video, selection: .screen)
        default:
            if let shortcut = command.shortcut { requestShortcut(shortcut) }
        }
    }
    @objc private func showUpdate(_ sender: NSMenuItem) {
        presentationSession?.hud.usePointer()
        // The menu is frozen during tracking. Only request the version the user actually saw.
        let update = sender.representedObject as? AppUpdates.MenuUpdate
        DispatchQueue.main.async { [weak self] in self?.updates.check(requesting: update) }
    }

    @objc func openSettings() {
        // Let AppKit finish restoring focus from the status menu first.
        DispatchQueue.main.async { [weak self] in
            self?.showingSettingsHelp = false
            self?.showSettings(nil)
        }
    }

    @objc private func openShelf() {
        DispatchQueue.main.async { [weak self] in self?.shelf.openFromMenu() }
    }
    @objc private func closePins() { panels.closePins() }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc func help() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.showSettings()
            if self.settings != nil { self.showingSettingsHelp = true }
        }
    }

    private func requestShortcut(_ action: ShortcutAction, selection: MenuRecordingTarget = .region) {
        guard prefs.onboarded else { return }
        cancelReopen()
        statusMenuSession?.dismiss()
        if action == .plainText {
            pasteAsPlainText()
            return
        }
        pendingShortcut = (action, selection)
        resumeShortcut()
    }

    // Leave the current menu callback or capture completion before presenting
    // another picker. A newer request supersedes an older waiting command.
    func resumeShortcut() {
        guard pendingShortcut != nil else { return }
        RunLoop.main.perform(inModes: [.default, .modalPanel]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let pending = self.pendingShortcut else { return }
                self.handle(pending.action, selection: pending.selection)
            }
        }
    }

    func beginStillCapture() {
        stillCaptureActive = true
        advancedCapture?.setControlsHidden(true)
        isCapturing = true
        panels.suspendForCapture()
    }

    func finishStillCapture() {
        stillCaptureActive = false
        advancedCapture?.setControlsHidden(false)
        captureDidFinish()
    }

    func captureDidFinish() {
        if !stillCaptureActive && advancedCapture == nil {
            isCapturing = false
            panels.finishCapture()
        }
        resumeShortcut()
    }

    func handle(_ action: ShortcutAction, selection: MenuRecordingTarget = .region, on display: NSScreen? = nil) {
        cancelReopen()
        pendingShortcut = nil
        guard prefs.onboarded else { return }
        if isPresenting && ShortcutAction.captureCommands.contains(action) && action != .restorePreview {
            if action == .presentation { startPresentation() }
            else { toast(RecordingStrings.text("presentationBusy"), warning: true) }
            return
        }
        if [.restorePreview, .restorePins, .plainText].contains(action) {
            presentationSession?.hud.usePointer()
        }
        // Never stop a recording or queue an unexpected presentation after it ends.
        if action == .presentation && (advancedCapture != nil || screenText.active || stillCaptureActive) {
            toast(RecordingStrings.text("captureBusy"), warning: true)
            return
        }
        let route = ShortcutRoute.resolve(action, stillActive: stillCaptureActive,
                                          session: advancedCapture.map { ($0.tool, $0.phase) })
        switch route {
        case .replaceStill:
            pendingShortcut = (action, selection)
            captureService.cancelSelectionForShortcut()
            return
        case .replaceSelection:
            pendingShortcut = (action, selection)
            advancedCapture?.cancelSelectionForShortcut()
            return
        case .wait:
            pendingShortcut = (action, selection)
            return
        case .finish, .finishAndSwitch:
            if route == .finishAndSwitch { pendingShortcut = (action, selection) }
            advancedCapture?.finishIfRunning()
            return
        case .invoke: break
        }
        let isOpen = capturePalette.isVisible
        // A tool chosen in the palette takes over its suppression through
        // isCapturing. If it cannot start (e.g. permission denied), restore here.
        defer { refreshAssistant() }
        capturePalette.close()
        switch action {
        case .allInOne:
            guard !isOpen, let screen = display ?? screen else { return }
            closeHistory(animated: false)
            toastPanel?.orderOut(nil)
            capturePalette.present(on: screen, select: { [weak self] tool in
                if let selected = ShortcutAction(rawValue: tool.rawValue) { self?.requestShortcut(selected) }
            }, dismiss: { [weak self] in self?.refreshAssistant() })
        case .presentation: startPresentation()
        case .screenText: captureScreenText()
        case .restorePreview: showRecentPreviews()
        case .collapsePins:
            refreshAssistant()
            panels.collapseAllPins()
        case .restorePins: panels.restoreAllPins()
        case .history: togglePanel(on: display)
        case .plainText: pasteAsPlainText()
        case .area: capture(.area)
        case .window: capture(.window)
        case .screen: capture(.screen)
        case .scroll, .video:
            closeHistory(animated: false)
            toastPanel?.orderOut(nil)
            guard ensureCaptureAccess() else { return }
            isCapturing = true
            panels.suspendForCapture()
            let session = AdvancedCapture(owner: self, tool: action == .scroll ? .scroll : .video)
            advancedCapture = session
            session.choose(selection: selection)
        }
    }
}

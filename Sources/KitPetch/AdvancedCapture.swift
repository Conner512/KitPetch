import AppKit
import Combine

/// The duration limit and the visible stopwatch both count active time.
struct CaptureStopwatch {
    private var since: TimeInterval?
    private var accumulated: TimeInterval = 0

    mutating func resume(at now: TimeInterval) {
        if since == nil { since = now }
    }

    mutating func pause(at now: TimeInterval) {
        accumulated = seconds(at: now)
        since = nil
    }

    func seconds(at now: TimeInterval) -> TimeInterval {
        accumulated + max(0, now - (since ?? now))
    }
}

@MainActor
final class AdvancedCapture {
    private weak var owner: AppController?
    private let state: CaptureProgress
    private let picker = RegionPicker()
    private let hud = CaptureHUD()
    private let scroll = ScrollCapture()
    private let scrollPreview = ScrollPreview()
    private let recorder = ScreenRecorder()
    private var region: CaptureRegion?
    private weak var permissionWindow: NSWindow?
    private var scratch: RecordingScratch?
    private var recordingExcluded = false
    private var skipRecordingHistory = false
    private let exclusions: Set<String>
    private let visibility: CaptureVisibility
    private let originalSource = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    private var observers = Set<AnyCancellable>()
    private var clock: Timer?
    private var stopwatch = CaptureStopwatch()
    private var starting: Task<Void, Never>?
    private var current: Bool { owner?.advancedCapture === self }
    var phase: CapturePhase { state.phase }
    var tool: CaptureTool { state.tool }
    var canCancelSelectionForShortcut: Bool {
        current && state.phase == .selecting && !picker.selectionConfirmed
    }

    @discardableResult
    func cancelSelectionForShortcut() -> Bool {
        guard canCancelSelectionForShortcut else { return false }
        picker.cancel()
        close()
        return true
    }

    var menuTitle: String { state.menuTitle }
    var canEnd: Bool { state.phase != .saving }
    var pauseTitle: String? {
        if state.tool == .scroll { return nil }
        switch state.phase {
        case .running: return "暂停录制"
        case .paused: return "继续录制"
        default: return nil
        }
    }

    init(owner: AppController, tool: CaptureTool) {
        self.owner = owner
        exclusions = owner.prefs.excluded
        visibility = owner.captureVisibility
        state = CaptureProgress(tool: tool, video: owner.prefs.videoFormat)
    }

    func choose(selection: MenuRecordingTarget = .region) {
        Task { [weak self] in
            guard let self, current, state.phase == .selecting else { return }
            do {
                guard let result = try await picker.choose(state: state, hud: hud, exclusions: exclusions,
                                                          visibility: visibility, selection: selection) else { close(); return }
                guard current else { return }
                region = result
                // The HUD is already visible. Watch for display changes even
                // while a permission alert is running its nested event loop.
                let workspace = NSWorkspace.shared.notificationCenter
                let changes = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
                let names = [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.willSleepNotification,
                             NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification]
                Publishers.MergeMany([changes] + names.map { workspace.publisher(for: $0) })
                    .sink { [weak self] _ in self?.interrupt() }.store(in: &observers)
                var useAutomatic = result.action == .automaticScroll
                if useAutomatic && !CGPreflightPostEventAccess() {
                    guard let owner else { close(); return }
                    let alert = NSAlert()
                    alert.messageText = "自动滚动需要设备控制权限"
                    alert.informativeText = "请在系统设置的「\(PermissionLabels.directPaste)」中允许 KitPetch，再重新框选。也可以直接手动滚动。"
                    alert.addButton(withTitle: "前往授权")
                    alert.addButton(withTitle: "改用手动滚动")
                    alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
                    alert.window.level = .statusBar
                    permissionWindow = alert.window
                    let answer = owner.runModal { alert.runModal() }
                    permissionWindow = nil
                    guard current else { return }
                    if answer == .alertFirstButtonReturn { close(); owner.requestAccessibility(); return }
                    guard answer == .alertSecondButtonReturn else { close(); return }
                    useAutomatic = false
                }

                // A permission dialog may have run a nested event loop.
                try result.desktopMask?.validate()
                state.phase = result.action == .startRecording ? .starting : .running
                let strip = CaptureStrip(state: state, togglePause: { [weak self] in self?.togglePause() },
                                         end: { [weak self] in self?.finishIfRunning() },
                                         discard: { [weak self] in self?.discard() })
                hud.present(result, strip: strip, placement: owner?.prefs.recordingPlacement ?? .automatic)
                if result.action == .startRecording {
                    // Remember only eligibility, never the sequence of applications.
                    // A pause at any point suppresses history even if it expires
                    // before encoding finishes. A manually saved, non-private
                    // file can still be reopened without creating history.
                    owner?.$prefs.filter { !$0.recording }.sink { [weak self] _ in
                        self?.skipRecordingHistory = true
                    }.store(in: &observers)
                    checkRecordingSource(originalSource)
                    checkRecordingSource(NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
                    workspace.publisher(for: NSWorkspace.didActivateApplicationNotification)
                        .sink { [weak self] notification in
                            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                            self?.checkRecordingSource(app?.bundleIdentifier)
                        }.store(in: &observers)
                    beginRecording()
                } else {
                    beginScroll(result, automatic: useAutomatic)
                    owner?.resumeShortcut()
                }
            } catch { close(error.localizedDescription) }
        }
    }

    func requestEnd() {
        switch state.phase {
        case .selecting: picker.cancel(); close()
        case .starting: cancelStart()
        case .running, .paused: finishIfRunning()
        case .saving: break
        }
    }

    private func interrupt() {
        guard current else { return }
        if state.phase == .running && state.tool == .scroll {
            // The driver drops the in-flight frame and finalizes the last
            // accepted image. Never acquire a frame from a different space.
            scrollPreview.close()
        } else { requestEnd() }
    }

    private func cancelStart() {
        guard current, state.phase == .starting else { return }
        starting?.cancel()
        let pending = scratch
        Task { [recorder] in
            await recorder.cancel()
            withExtendedLifetime(pending) {}
        }
        close()
    }

    private func discard() {
        guard current else { return }
        if state.phase == .starting { cancelStart() }
        else if state.phase == .running && state.tool == .scroll { scroll.cancel() }
    }

    private func beginScroll(_ region: CaptureRegion, automatic: Bool) {
        state.automaticScroll = automatic
        state.retryScroll = { [weak scroll] in scroll?.recover(.retry) }
        state.manualScroll = { [weak scroll] in scroll?.recover(.manual) }
        state.hint = automatic ? "正在准备自动滚动…" : "正在准备首屏…"
        scrollPreview.present(region)
        scroll.start(region: region, automatic: automatic, exclusions: exclusions, progress: { [weak self] height, frames, hint, preview, blocked in
            guard let self, current, state.phase == .running else { return }
            state.hint = hint
            state.scrollBlocked = blocked
            state.scrollSize = frames == 0 ? "" :
                RecordingStrings.text(frames == 1 ? "oneFrame" : "frameCount", table: "Capture", height, frames)
            if let preview {
                state.scrollThumbnail = preview
                scrollPreview.update(image: preview, height: height, count: frames)
            }
        }, prepareExport: { [weak self] in
            guard let self, current, let owner else { return nil }
            if state.phase == .running { saving() }
            if owner.prefs.autoSave { return owner.prefs.stillFormat }
            return owner.prefs.autoCopy ? .png : nil
        }, completion: { [weak self] image, prepared, message in
            guard let self, current, let controller = self.owner else { return }
            if image != nil {
                do { try region.desktopMask?.validate() }
                catch { close(error.localizedDescription); return }
            }
            var privacy = CapturePrivacy(owners: region.capturedBundleIDs)
            if let check = region.occlusionCheck {
                privacy.record(check.result, for: check.candidates)
            }
            let target = scroll.sourceBundleID
            let restriction = privacy.restriction(excluding: exclusions.union(controller.prefs.excluded),
                                                  scrollTarget: target, unverifiedScrollApps: scroll.unverifiedApps)
            close()
            if let image {
                controller.receive(image, on: region.screen, restriction: restriction, source: target, prepared: prepared)
            }
            if let message { controller.toast(message, warning: true) }
        })
    }

    private func beginRecording() {
        guard current, let region, state.phase == .starting, region.action == .startRecording else { return }
        let draft: RecordingScratch
        do { draft = try RecordingScratch(format: state.format) }
        catch { close("无法创建临时录制文件，请检查可用空间。"); return }
        scratch = draft
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
            guard let self, self.current, self.state.phase == .starting else { return }
            self.cancelStart()
            self.owner?.toast("录制启动超时，请检查屏幕录制权限。", warning: true)
        }
        recorder.onFinalizing = { [weak self] in self?.saving() }
        recorder.onSystemStop = { [weak self] in self?.presentRecording() }
        starting = Task { [weak self] in
            guard let self, current else { return }
            defer { starting = nil }
            do {
                try Task.checkCancellation()
                try await recorder.start(region: region, format: draft.format, destination: draft.url,
                                         ink: hud.recording?.output) { [weak self] message in
                    self?.close(message)
                }
                guard current, state.phase == .starting else { return }
                region.rememberSelection()
                state.phase = .running
                hud.recording?.changePhase(.running)
                startClock()
                owner?.resumeShortcut()
            } catch {
                if current && state.phase == .starting {
                    close(Task.isCancelled ? "桌面已变化，已取消录制。" : "无法开始录制。\(error.localizedDescription)")
                }
            }
        }
    }

    nonisolated static func fileURL(in folder: URL, format: RecordingFormat) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return folder.appendingPathComponent("KitPetch \(formatter.string(from: Date())) \(UUID().uuidString.prefix(6))")
            .appendingPathExtension(format.rawValue)
    }

    private func startClock() {
        stopwatch.resume(at: ProcessInfo.processInfo.systemUptime)
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.current else { timer.invalidate(); return }
                guard self.state.phase == .running else { return }
                let elapsed = Int(self.stopwatch.seconds(at: ProcessInfo.processInfo.systemUptime))
                if elapsed != self.state.elapsed { self.state.elapsed = elapsed }
                if elapsed >= self.state.format.durationLimit { self.finishIfRunning() }
            }
        }
        clock = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func setControlsHidden(_ hidden: Bool) {
        if current && tool == .video { hud.setHidden(hidden) }
    }

    func togglePause() {
        guard current, state.tool != .scroll, state.phase == .running || state.phase == .paused else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let pause = state.phase == .running
        recorder.setPaused(pause)
        if pause { stopwatch.pause(at: now) } else { stopwatch.resume(at: now) }
        state.elapsed = Int(stopwatch.seconds(at: now))
        state.phase = pause ? .paused : .running
        hud.recording?.changePhase(state.phase)
    }

    func finishIfRunning() {
        guard current, state.phase == .running || state.phase == .paused else { return }
        saving()
        if state.tool == .scroll { scroll.finish(); return }
        Task { [weak self] in
            guard let self, current, !recorder.isFinalizing else { return }
            do { try await recorder.stop(); presentRecording() }
            catch { close("未能完成录制。\(error.localizedDescription)") }
        }
    }

    private func saving() {
        clock?.invalidate()
        state.phase = .saving
        hud.recording?.changePhase(.saving)
    }

    private func checkRecordingSource(_ bundleID: String?) {
        guard let owner, !recordingExcluded else { return }
        if !owner.prefs.recording { skipRecordingHistory = true }
        if let bundleID, owner.prefs.excluded.contains(where: { $0.caseInsensitiveCompare(bundleID) == .orderedSame }) {
            recordingExcluded = true
        }
    }

    private func presentRecording() {
        guard current, let owner, let draft = scratch else { return }
        do { try region?.desktopMask?.validate() }
        catch { close(error.localizedDescription); return }
        let target = region?.screen
        let elapsed = state.elapsed
        checkRecordingSource(NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        checkRecordingSource(Bundle.main.bundleIdentifier)
        close()
        owner.presentRecording(draft, on: target, elapsed: elapsed, excluded: recordingExcluded,
                               skipHistory: skipRecordingHistory)
    }

    private func close(_ error: String? = nil) {
        guard current, let owner else { return }
        owner.advancedCapture = nil
        observers.removeAll()
        if let permissionWindow, NSApp.modalWindow === permissionWindow { NSApp.abortModal() }
        clock?.invalidate()
        starting = nil
        scratch = nil
        hud.close()
        scrollPreview.close()
        owner.captureDidFinish()
        if let error { owner.toast(error, warning: true) }
    }
}

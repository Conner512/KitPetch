import AppKit
import Combine
import OSLog

/// Coordinate Sparkle's install request with the app's normal quit path.
/// Never wait for derived thumbnails, feature indexing or search results.
@MainActor
final class UpdateRestart {
    private static let log = Logger(subsystem: "com.conner.kitpetch", category: "UpdateRestart")
    private var drain: AnyCancellable?
    private var fallback: Task<Void, Never>?
    private var postponed = false
    private(set) var expectingQuit = false
    private var receivedQuit = false

    /// Sparkle calls the relaunch check again when the continuation runs,
    /// but only offers postponement once per installation.
    func canRelaunch(_ app: AppController) -> Bool {
        guard app.readyForUpdateRestart else {
            Self.log.info("Installation deferred for active work")
            app.toast("请先完成拍摄、导出或编辑，并处理未保存的预览及对照标注。", warning: true)
            return false
        }
        if postponed && app.comparisons.hasPendingWrites {
            Self.log.info("Installation deferred for pending writes")
            app.toast("截图仍在保存，稍后请重新检查更新。", warning: true)
            return false
        }
        return true
    }

    /// Stay in the normal run loop while the last originals/deletions finish.
    /// A deadline re-enters canRelaunch, which vetoes a still-busy install.
    func postponeIfNeeded(_ service: ComparisonService, deadline: DispatchQueue.SchedulerTimeType.Stride = .seconds(3),
                          resume: @escaping () -> Void) -> Bool {
        guard !postponed, service.hasPendingWrites else { return false }
        postponed = true
        Self.log.info("Waiting for pending screenshot writes")
        drain = service.$loading.combineLatest(service.$pendingBytes)
            .filter { !$0 && $1 == 0 }
            .map { _ in () }
            .merge(with: Just(()).delay(for: deadline, scheduler: DispatchQueue.main))
            .first()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.drain = nil
                resume()
            }
        return true
    }

    func willRelaunch() {
        Self.log.info("Installer preparing to relaunch")
        expectingQuit = true
        receivedQuit = false
    }

    /// Only called after the installer confirms stage two. The standard
    /// driver closes its panel here, even if the quit Apple event was lost.
    /// Use the normal AppKit termination delegate once, never force an exit.
    func installerReady(applicationTerminated: Bool, delay: Duration = .seconds(1),
                        requestQuit: @escaping @MainActor () -> Void) {
        guard !applicationTerminated else { reset(); return }
        guard expectingQuit, !receivedQuit, fallback == nil else { return }
        Self.log.info("Installer ready for application exit")
        fallback = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.expectingQuit, !self.receivedQuit else { return }
            Self.log.info("Quit event delayed, requesting normal AppKit termination")
            requestQuit()
        }
    }

    /// A capture or edit might have started since preflight. Do not let a
    /// delayed update event stop a new recording or trigger a discard dialog.
    func terminationReply(for app: AppController) -> NSApplication.TerminateReply? {
        guard expectingQuit else { return nil }
        receivedQuit = true
        fallback?.cancel()
        if app.readyForUpdateRestart && !app.comparisons.hasPendingWrites {
            Self.log.info("Application ready to exit for update")
            return .terminateNow
        }
        Self.log.info("Application exit cancelled for new work")
        reset()
        app.toast("仍有操作未完成。处理后请重新检查更新。", warning: true)
        return .terminateCancel
    }

    func reset() {
        drain = nil
        postponed = false
        expectingQuit = false
        receivedQuit = false
        fallback?.cancel()
        fallback = nil
    }
}

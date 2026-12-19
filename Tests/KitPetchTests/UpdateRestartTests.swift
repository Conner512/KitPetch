import AppKit
import XCTest
@testable import KitPetch

@MainActor
final class UpdateRestartTests: XCTestCase {
    private func controller() throws -> AppController {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        let app = AppController(defaults: defaults, comparisons: ComparisonService(directory: dir))
        app.onToast = { _ in }
        return app
    }

    func testSparkleDelegateHooksAndImmediateIdleExit() async throws {
        let app = try controller()
        let restart = app.updates.restart
        for name in ["updaterShouldRelaunchApplication:", "updaterWillRelaunchApplication:",
                     "updater:shouldPostponeRelaunchForUpdate:untilInvokingBlock:"] {
            XCTAssertTrue(app.updates.responds(to: NSSelectorFromString(name)), name)
        }
        XCTAssertTrue(restart.canRelaunch(app))
        XCTAssertFalse(restart.postponeIfNeeded(app.comparisons) { XCTFail("Idle restart must not defer") })
        XCTAssertNil(restart.terminationReply(for: app))
        restart.willRelaunch()
        XCTAssertEqual(app.applicationShouldTerminate(NSApp), .terminateNow)
    }

    func testDrainBeforeAppKitTerminationDoesNotWaitForFeatureIndex() async throws {
        let app = try controller()
        let restart = app.updates.restart
        var prefs = Preferences()
        prefs.comparison.enabled = true
        app.comparisons.configure(prefs)
        let shot = DesignFixture.schedule()
        XCTAssertTrue(app.comparisons.enqueue(shot, reference: ShotReference(id: nil), source: nil, png: nil))
        XCTAssertTrue(app.comparisons.hasPendingWrites)
        XCTAssertTrue(restart.canRelaunch(app))
        var resumes = 0
        XCTAssertTrue(restart.postponeIfNeeded(app.comparisons) {
            resumes += 1
            XCTAssertFalse(app.comparisons.hasPendingWrites)
            XCTAssertTrue(restart.canRelaunch(app))
            restart.willRelaunch()
            XCTAssertEqual(app.applicationShouldTerminate(NSApp), .terminateNow)
        })
        // A second check while the write is outstanding must veto, not
        // force-quit or enter another AppKit modal wait.
        XCTAssertFalse(restart.canRelaunch(app))
        XCTAssertFalse(restart.postponeIfNeeded(app.comparisons) { XCTFail("Duplicate resume") })
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        while resumes == 0 || app.comparisons.busy {
            guard ContinuousClock.now < deadline else { XCTFail("Timed out waiting for cache"); return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(resumes, 1)
        XCTAssertEqual(app.comparisons.records.count, 1)
    }

    func testCancellationDisarmsWriteContinuationAndMissingQuitFallback() async throws {
        let app = try controller()
        let restart = app.updates.restart
        app.comparisons.configure(Preferences())
        XCTAssertTrue(restart.postponeIfNeeded(app.comparisons, deadline: .milliseconds(15)) { XCTFail("Stale continuation") })
        restart.reset()
        restart.installerReady(applicationTerminated: false, delay: .zero) { XCTFail("No install requested") }
        restart.willRelaunch()
        restart.installerReady(applicationTerminated: false, delay: .milliseconds(10)) { XCTFail("Cancelled session") }
        restart.reset()
        await app.comparisons.finishPendingWrites()
        restart.willRelaunch()
        restart.installerReady(applicationTerminated: false, delay: .milliseconds(10)) { XCTFail("Normal quit arrived") }
        XCTAssertEqual(app.applicationShouldTerminate(NSApp), .terminateNow)
        try await Task.sleep(for: .milliseconds(50))
    }

    func testOnlyOneFallbackAfterVerifiedInstallStage() async throws {
        let app = try controller()
        let restart = app.updates.restart
        var calls = 0
        restart.willRelaunch()
        for _ in 0..<3 {
            restart.installerReady(applicationTerminated: false, delay: .milliseconds(5)) { calls += 1 }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while calls == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(calls, 1)
        restart.installerReady(applicationTerminated: true) { XCTFail("Already terminated") }
        XCTAssertNil(restart.terminationReply(for: app))
    }

    func testNewWorkOrPendingWritesVetoLateQuitWithoutDiscardingAnything() async throws {
        let app = try controller()
        let restart = app.updates.restart
        for key in [\AppController.editorDirty, \.isCapturing] {
            restart.willRelaunch()
            app[keyPath: key] = true
            XCTAssertFalse(restart.canRelaunch(app))
            XCTAssertEqual(app.applicationShouldTerminate(NSApp), .terminateCancel)
            XCTAssertTrue(app[keyPath: key])
            app[keyPath: key] = false
        }
        restart.willRelaunch()
        app.comparisons.configure(Preferences())
        XCTAssertEqual(app.applicationShouldTerminate(NSApp), .terminateCancel)
        await app.comparisons.finishPendingWrites()
        XCTAssertFalse(restart.expectingQuit)
    }
}

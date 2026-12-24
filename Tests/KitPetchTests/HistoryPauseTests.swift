import AppKit
import XCTest
@testable import KitPetch

private final class PauseBoard: ClipboardBoard {
    var changeCount = 0
    var clipboardAccessNote: String? { nil }
    var reads = 0
    var received: [ClipContent] = []
    private var items = [NSPasteboardItem]()
    var pasteboardItems: [NSPasteboardItem]? { reads += 1; return items }
    func clearContents() -> Int {
        changeCount += 1
        items = []
        return changeCount
    }
    func writeObjects(_ objects: [NSPasteboardWriting]) -> Bool {
        guard let incoming = objects as? [NSPasteboardItem] else { return false }
        items = incoming
        changeCount += 1
        return true
    }
    func externalCopy(_ value: String, marker: String? = nil) {
        let item = NSPasteboardItem()
        XCTAssertTrue(item.setString(value, forType: .string))
        if let marker { XCTAssertTrue(item.setString("1", forType: .init(marker))) }
        XCTAssertTrue(writeObjects([item]))
    }
}

@MainActor
final class HistoryPauseTests: XCTestCase {
    private func defaults() throws -> UserDefaults {
        let suite = "KitPetch.HistoryPause." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func makeController(_ board: PauseBoard) throws -> AppController {
        _ = NSApplication.shared
        let suite = try defaults()
        var prefs = Preferences()
        prefs.completeOnboarding(history: true)
        prefs.save(suite)
        let service = ClipboardService(board: board, foreground: { nil }, destination: { nil })
        service.onNew = { value, _ in board.received.append(value) }
        let controller = AppController(defaults: suite, clipboard: service)
        controller.updateMonitor()
        return controller
    }

    func testWakeAtDeadlineNeverImportsContentFromPause() async throws {
        let board = PauseBoard()
        let app = try makeController(board)
        defer { app.clipboard.shutdown() }
        board.externalCopy("before")
        app.clipboard.poll()
        let now = Date()
        app.applyHistoryPause(.fifteen, now: now)
        XCTAssertEqual(app.prefs.historyPause, .until(now.addingTimeInterval(900)))
        XCTAssertFalse(app.prefs.recording)
        XCTAssertNotNil(app.historyResumeTimer)
        let reads = board.reads
        board.externalCopy("during")
        let generation = board.changeCount
        app.clipboard.poll()
        app.reconcileHistoryPause(now: now.addingTimeInterval(899))
        XCTAssertFalse(app.prefs.recording)
        app.reconcileHistoryPause(now: now.addingTimeInterval(900))
        XCTAssertTrue(app.prefs.recording)
        XCTAssertNil(app.historyResumeTimer)
        app.clipboard.poll()
        XCTAssertEqual(board.reads, reads)
        XCTAssertEqual(board.changeCount, generation)
        board.externalCopy("sensitive", marker: "org.nspasteboard.ConcealedType")
        app.clipboard.poll()
        board.externalCopy("after")
        app.clipboard.poll()
        XCTAssertEqual(board.received, [.text("before"), .text("after")])
    }

    func testRestartPreservesTimedAndLegacyPausesAndClearsExpiredDeadline() async throws {
        let suite = try defaults()
        var prefs = Preferences()
        prefs.completeOnboarding(history: true)
        prefs.paused = true
        prefs.save(suite)
        XCTAssertEqual(Preferences.load(suite).historyPause, .indefinitely)
        prefs.historyPause = .until(Date().addingTimeInterval(600))
        prefs.save(suite)
        XCTAssertEqual(Preferences.load(suite), prefs)
        prefs.historyPause = .until(Date().addingTimeInterval(-60))
        prefs.save(suite)
        let board = PauseBoard()
        board.externalCopy("while closed")
        let service = ClipboardService(board: board, foreground: { nil })
        service.onNew = { value, _ in board.received.append(value) }
        defer { service.shutdown() }
        let app = AppController(defaults: suite, clipboard: service)
        app.updateMonitor()
        XCTAssertTrue(app.prefs.recording)
        XCTAssertEqual(Preferences.load(suite).historyPause, .recording)
        service.poll()
        XCTAssertEqual(board.reads, 0)
        board.externalCopy("after")
        service.poll()
        XCTAssertEqual(board.received, [.text("after")])
    }

    func testOneShotTimerRearmsOnlyForNewDeadlineAndResumesAutomatically() async throws {
        let board = PauseBoard()
        let app = try makeController(board)
        defer { app.clipboard.shutdown() }
        let now = Date()
        app.applyHistoryPause(.fifteen, now: now)
        app.applyHistoryPause(.fifteen, now: now.addingTimeInterval(60))
        app.reconcileHistoryPause(now: now.addingTimeInterval(900))
        XCTAssertEqual(app.prefs.historyPause, .until(now.addingTimeInterval(960)))
        board.externalCopy("paused")
        app.setHistoryPause(.until(Date().addingTimeInterval(0.08)))
        let limit = ContinuousClock.now.advanced(by: .seconds(4))
        while app.prefs.paused && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(app.prefs.recording)
        app.clipboard.poll()
        XCTAssertTrue(board.received.isEmpty)
        board.externalCopy("fresh")
        app.clipboard.poll()
        XCTAssertEqual(board.received, [.text("fresh")])
    }

    func testBothMenuPathsHandleIndefiniteEarlyResumeAndDisable() async throws {
        let board = PauseBoard()
        let app = try makeController(board)
        defer { app.clipboard.shutdown() }
        func menu() throws -> NSMenu {
            let root = NSMenu()
            app.menuNeedsUpdate(root)
            return try XCTUnwrap(root.item(withTitle: app.prefs.historyPause.menuTitle)?.submenu)
        }
        let menuBefore = try menu()
        XCTAssertEqual(menuBefore.items.filter { !$0.isSeparatorItem }.map(\.title), ["fifteen", "custom", "indefinite"].map(menuText))
        menuBefore.performActionForItem(at: 0)
        XCTAssertTrue(app.prefs.historyPause.menuTitle.hasPrefix(RecordingStrings.text("until", table: "Menu", "")))
        board.externalCopy("not for history")
        let menuWhilePaused = try menu()
        XCTAssertEqual(menuWhilePaused.items.first?.title, menuText("resume"))
        menuWhilePaused.performActionForItem(at: 0)
        XCTAssertTrue(app.prefs.recording)
        app.clipboard.poll()
        XCTAssertTrue(board.received.isEmpty)
        app.perform(.pause(.fifteen), id: nil)
        XCTAssertNotNil(app.historyResumeTimer)
        app.perform(.pause(.indefinite), id: nil)
        app.reconcileHistoryPause(now: .distantFuture)
        XCTAssertEqual(app.prefs.historyPause, .indefinitely)
        XCTAssertNil(app.historyResumeTimer)
        app.perform(.pause(.resume), id: nil)
        XCTAssertTrue(app.prefs.recording)
        app.applyHistoryPause(.fifteen)
        app.prefs.history = false
        app.reconcileHistoryPause(now: .distantFuture)
        app.applyHistoryPause(.resume)
        XCTAssertFalse(app.prefs.history)
        XCTAssertNil(app.historyResumeTimer)
        XCTAssertFalse(app.prefs.recording)
    }

    func testUnavailableDaemonDoesNotReplayLastPausedCopyOnReconnect() async throws {
        let board = PauseBoard()
        let app = try makeController(board)
        defer { app.clipboard.shutdown() }
        app.applyHistoryPause(.indefinite)
        XCTAssertTrue(app.clipboard.write(.text("internal")))
        board.externalCopy("before sleep")
        let generation = board.changeCount
        board.changeCount = -1
        app.applyHistoryPause(.resume)
        board.changeCount = generation
        app.clipboard.poll()
        XCTAssertEqual(board.reads, 0)
        board.externalCopy("fresh")
        app.clipboard.poll()
        XCTAssertEqual(board.received, [.text("fresh")])
    }

    func testCustomDurationRequiresWholePositiveMinutes() async {
        let now = Date()
        XCTAssertEqual(HistoryPause.timed(minutes: " 42 ", from: now), .until(now.addingTimeInterval(2520)))
        for invalid in ["", "0", "1.5", "-5", "10m", String(Int.max)] {
            XCTAssertNil(HistoryPause.timed(minutes: invalid, from: now))
        }
    }
}

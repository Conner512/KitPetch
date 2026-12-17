import AppKit
import XCTest
@testable import KitPetch

@MainActor
final class ScreenshotMenuTests: XCTestCase {
    func testPreferencesPropagateToNewAndExistingPreviewsOnLaunchAndToggle() throws {
        _ = NSApplication.shared
        let name = "KitPetch.Menu." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var prefs = Preferences()
        prefs.completeOnboarding(history: false)
        prefs.autoCopy = false
        prefs.comparison.enabled = true
        prefs.save(defaults)
        let app = AppController(defaults: defaults)
        let panels = app.panels
        defer { panels.closeAllPreviews() }
        let shot = ShotReference(id: nil)
        var actions: [PreviewAction] = []
        panels.preview(DesignFixture.note(), on: nil, outcome: .init(copyStatus: nil), seconds: 0,
                       reference: shot, record: nil, drag: { NSItemProvider() }) { actions.append($0); return true }
        func menu() throws -> NSMenu { try XCTUnwrap(panels.screenshotMenu(for: shot.sessionID)) }
        let first = try menu()
        let item = try XCTUnwrap(first.item(withTitle: "截图对照"))
        XCTAssertTrue(item.isEnabled)
        XCTAssertEqual(item.keyEquivalent, "d")
        XCTAssertEqual(item.keyEquivalentModifierMask, .command)
        first.performActionForItem(at: first.index(of: item))
        XCTAssertEqual(actions, [.compare])
        XCTAssertEqual(panels.previewIDs, [shot.sessionID])
        app.prefs.comparison.enabled = false
        XCTAssertNil(try menu().item(withTitle: "截图对照"))
        first.performActionForItem(at: first.index(of: item))
        XCTAssertEqual(actions, [.compare], "A stale menu cannot override the preference.")
        app.prefs.comparison.enabled = true
        XCTAssertNotNil(try menu().item(withTitle: "截图对照"))
        XCTAssertTrue(panels.beginEditing(shot))
        XCTAssertNil(panels.screenshotMenu(for: shot.sessionID))
        first.performActionForItem(at: first.index(of: item))
        panels.endEditing(shot)
        panels.suspendForCapture()
        XCTAssertNil(panels.screenshotMenu(for: shot.sessionID))
        panels.finishCapture()
        XCTAssertNotNil(try menu().item(withTitle: "截图对照"))
        panels.closeAllPreviews()
        first.performActionForItem(at: first.index(of: item))
        XCTAssertEqual(actions, [.compare])
    }

    func testExcludedCaptureExplainsRestrictionAndDoesNotInvokeComparison() throws {
        _ = NSApplication.shared
        let panels = ImagePanels(availableScreens: { [] })
        defer { panels.closeAllPreviews() }
        let protected = ShotReference(id: nil, excluded: true)
        panels.preview(DesignFixture.note(), on: nil, outcome: .init(copyStatus: nil), seconds: 0,
                       reference: protected, record: nil, drag: { NSItemProvider() }) { _ in
            XCTFail("A restricted menu must not read the original.")
            return false
        }
        panels.comparisonEnabled = true
        let menu = try XCTUnwrap(panels.screenshotMenu(for: protected.sessionID))
        let item = try XCTUnwrap(menu.items.first { $0.title.hasPrefix("截图对照") })
        XCTAssertTrue(item.title.contains("已排除"))
        XCTAssertFalse(item.isEnabled)
        XCTAssertTrue(item.keyEquivalent.isEmpty)
        menu.performActionForItem(at: menu.index(of: item))
        XCTAssertEqual(panels.previewIDs, [protected.sessionID])
    }

    func testContextCommandOpensComparisonWithNoHistoryWithoutConsumingPreview() async throws {
        _ = NSApplication.shared
        try XCTSkipUnless(NSScreen.screens.isEmpty, "仅在离屏环境中打开测试窗口。")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let name = "KitPetch.EmptyMenu." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: folder)
        }
        var prefs = Preferences()
        prefs.completeOnboarding(history: false)
        prefs.autoCopy = false
        prefs.comparison.enabled = true
        prefs.save(defaults)
        let service = ComparisonService(directory: folder.appendingPathComponent("Comparison"))
        let history = HistoryStore(directory: folder.appendingPathComponent("History"), days: 1)
        let app = AppController(defaults: defaults, store: history, comparisons: service)
        defer { app.comparisonWindow?.close(); app.panels.closeAllPreviews() }
        service.configure(app.prefs)
        app.receive(DesignFixture.note(), on: nil, restriction: nil, source: "test")
        let id = try XCTUnwrap(app.panels.previewIDs.first)
        let menu = try XCTUnwrap(app.panels.screenshotMenu(for: id))
        let item = try XCTUnwrap(menu.item(withTitle: "截图对照"))
        menu.performActionForItem(at: menu.index(of: item))
        XCTAssertNotNil(app.comparisonWindow)
        let session = try XCTUnwrap(service.session)
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while service.busy || session.searching {
            guard ContinuousClock.now < deadline else { return XCTFail("Comparison did not settle") }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(session.status, "没有历史截图")
        XCTAssertEqual(app.panels.previewIDs, [id])
        XCTAssertTrue(history.records.isEmpty)
    }
}

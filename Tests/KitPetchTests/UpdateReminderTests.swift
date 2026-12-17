import AppKit
import Combine
import XCTest
@testable import KitPetch

final class UpdateReminderTests: XCTestCase {
    @MainActor func testConfirmedUpdateSurvivesRestartUntilInstalled() async throws {
        let name = "KitPetch.Test.PendingUpdate." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let updates = AppUpdates(defaults: defaults, installedBuild: 20)
        var visible = [Bool]()
        let observation = updates.$offer.map { $0 != nil }.removeDuplicates().sink { visible.append($0) }
        defer { observation.cancel() }
        updates.found(build: "20", version: "1.0")
        updates.found(build: "malformed", version: "")
        XCTAssertFalse(updates.reminder)
        updates.found(build: "21", version: "1.1")
        updates.found(build: "21", version: "1.1")
        XCTAssertEqual(visible, [false, true])
        let restored = AppUpdates(defaults: defaults, installedBuild: 20)
        XCTAssertEqual(restored.offer?.version, "1.1")
        XCTAssertEqual(restored.offer?.build, 21)
        XCTAssertTrue(restored.reminder)
        XCTAssertFalse(AppUpdates(defaults: defaults, installedBuild: 21).reminder)
        XCTAssertFalse(AppUpdates(defaults: defaults, installedBuild: 20).reminder)
    }

    @MainActor func testMenuAndSettingsShareTheSamePendingBuildAndSkipIsScoped() async throws {
        _ = NSApplication.shared
        let name = "KitPetch.Test.UpdateMenu." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var preferences = Preferences()
        preferences.completeOnboarding(history: false)
        preferences.save(defaults)
        let app = AppController(defaults: defaults, updates: AppUpdates(defaults: defaults, installedBuild: 122))
        let menu = NSMenu()
        app.menuNeedsUpdate(menu)
        XCTAssertNil(menu.item(withTitle: "发现新版本…"))
        app.updates.found(build: "123", version: "1.2.3")
        app.updates.found(build: "124", version: "1.2.4")
        app.updates.skipped(build: "123")
        app.menuNeedsUpdate(menu)
        XCTAssertEqual(app.updates.offer?.version, "1.2.4")
        XCTAssertNotNil(menu.item(withTitle: "发现新版本…"))
        app.updates.skipped(build: "124")
        app.menuNeedsUpdate(menu)
        XCTAssertFalse(app.updates.reminder)
        XCTAssertNil(menu.item(withTitle: "发现新版本…"))
        XCTAssertFalse(AppUpdates(defaults: defaults, installedBuild: 122).reminder)
    }
}

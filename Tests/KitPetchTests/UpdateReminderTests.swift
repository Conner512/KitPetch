import AppKit
import Combine
import XCTest
@testable import KitPetch

final class UpdateReminderTests: XCTestCase {
    private func updateTitle(_ number: String) -> String {
        RecordingStrings.text("update", table: "Menu", number)
    }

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
        XCTAssertNotNil(menu.item(withTitle: updateTitle("1.2.4")))
        XCTAssertNil(menu.item(withTitle: menuText("check")))
        app.updates.skipped(build: "124")
        app.menuNeedsUpdate(menu)
        XCTAssertFalse(app.updates.reminder)
        XCTAssertNil(menu.item(withTitle: "发现新版本…"))
        XCTAssertFalse(AppUpdates(defaults: defaults, installedBuild: 122).reminder)
    }

    @MainActor func testBetaMenuKeepsOneUpdateRowThroughTrackingAndRelaunch() async throws {
        _ = NSApplication.shared
        let name = "KitPetch.Test.BetaUpdateMenu." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var preferences = Preferences()
        preferences.completeOnboarding(history: false)
        preferences.save(defaults)
        func launch(_ build: Int) -> AppController {
            AppController(defaults: defaults, updates: AppUpdates(defaults: defaults, installedBuild: build))
        }
        let app = launch(56)
        app.updates.setBetaEnabled(true)
        let menu = NSMenu()
        app.menuNeedsUpdate(menu)
        let baseline = menu.items.map(\.title)
        let index = try XCTUnwrap(baseline.firstIndex(of: menuText("check")))
        XCTAssertEqual(index - 1, baseline.firstIndex(of: menuText("settings")))
        XCTAssertEqual(index + 1, baseline.firstIndex(of: menuText("quit")))
        XCTAssertNil(baseline.firstIndex(of: MenuCommand.help.title))
        let action = try XCTUnwrap(menu.item(at: index)?.action)

        func check(_ controller: AppController, _ title: String, build: Int?) throws {
            controller.menuNeedsUpdate(menu)
            var expected = baseline
            expected[index] = title
            XCTAssertEqual(menu.items.map(\.title), expected)
            XCTAssertEqual(menu.items.filter { $0.action == action }.count, 1)
            XCTAssertNil(menu.item(withTitle: "发现新版本…"))
            let row = try XCTUnwrap(menu.item(at: index))
            XCTAssertEqual(row.action, action)
            XCTAssertTrue(row.target === controller)
            if let build {
                let snapshot = try XCTUnwrap(row.representedObject as? AppUpdates.MenuUpdate)
                XCTAssertEqual(snapshot.channel, .beta)
                XCTAssertEqual(snapshot.offer.build, build)
            } else {
                XCTAssertNil(row.representedObject)
            }
        }

        try check(app, menuText("check"), build: nil)
        app.updates.found(build: "57", version: "v0.7.5-beta.1")
        try check(app, updateTitle("0.7.5-beta.1"), build: 57)
        let original = try XCTUnwrap(menu.item(at: index))
        app.menuWillOpen(menu)
        app.updates.found(build: "58", version: "0.7.5-beta.2")
        try check(app, updateTitle("0.7.5-beta.1"), build: 57)
        XCTAssertTrue(menu.item(at: index) === original)
        app.menuDidClose(menu)
        try check(app, updateTitle("0.7.5-beta.2"), build: 58)

        // A restart, or installing only the earlier build, must keep the newer offer.
        try check(launch(56), updateTitle("0.7.5-beta.2"), build: 58)
        try check(launch(57), updateTitle("0.7.5-beta.2"), build: 58)
        try check(launch(58), menuText("check"), build: nil)
        XCTAssertNil(defaults.data(forKey: UpdateChannel.beta.offerKey))
    }

    @MainActor func testMenuDownloadRequiresTheExactOfferAndNeverAcceptsARelaunch() async {
        let update = AppUpdates.MenuUpdate(channel: .beta, offer: .init(build: 57, version: "0.7.5"))
        XCTAssertTrue(update.matches(build: "57", version: "0.7.5", channel: "beta", stage: .notDownloaded))
        XCTAssertTrue(update.matches(build: "57", version: "0.7.5", channel: "beta", stage: .downloaded))
        XCTAssertFalse(update.matches(build: "57", version: "0.7.5", channel: "beta", stage: .installing))
        XCTAssertFalse(update.matches(build: "58", version: "0.7.5", channel: "beta", stage: .notDownloaded))
        XCTAssertFalse(update.matches(build: "57", version: "0.7.6", channel: "beta", stage: .notDownloaded))
        XCTAssertFalse(update.matches(build: "57", version: "0.7.5", channel: nil, stage: .notDownloaded))
    }

    @MainActor func testBetaMenuVersionHasOnePrefixAndFallsBackToBuild() async {
        XCTAssertEqual(RecordingStrings.text("update", table: "Menu", language: "zh-Hans", "1.2.3"), "更新到 v1.2.3…")
        XCTAssertEqual(RecordingStrings.text("update", table: "Menu", language: "en", "1.2.3"), "Update to v1.2.3…")
        for (version, title) in [
            ("1.2.3", updateTitle("1.2.3")),
            (" V1.2.3 Beta 2\n", updateTitle("1.2.3 Beta 2")),
            ("v1.2.3", updateTitle("1.2.3")),
            ("", updateTitle("57"))
        ] {
            let update = AppUpdates.MenuUpdate(channel: .beta, offer: .init(build: 57, version: version))
            XCTAssertEqual(update.title, title)
        }
    }
}

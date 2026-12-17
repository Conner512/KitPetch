import AppKit
import XCTest
@testable import KitPetch

@MainActor
private final class TrackingMenu: NSMenu {
    var dismissals = 0
    override func cancelTracking() { dismissals += 1 }
}

final class StatusMenuTests: XCTestCase {
    @MainActor func testRecordingCommandFollowsCurrentStateAndHasNoShortcut() async throws {
        _ = NSApplication.shared
        let suite = "KitPetch.StatusMenu.Tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let menu = NSMenu()
        for (history, paused, title) in [(true, false, "暂停记录"), (true, true, "恢复记录"),
                                         (false, false, "开启历史记录")] {
            var prefs = Preferences()
            prefs.completeOnboarding(history: history)
            prefs.paused = paused
            prefs.save(defaults)
            let controller = AppController(defaults: defaults)
            controller.menuNeedsUpdate(menu)
            let commands = menu.items.filter { $0.action == #selector(AppController.toggleHistory) }
            XCTAssertEqual(commands.map(\.title), [title])
            XCTAssertEqual(commands.first?.keyEquivalent, "")
            XCTAssertNotNil(commands.first?.image)
            menu.update()
            XCTAssertEqual(menu.item(withTitle: "关闭全部贴图")?.isEnabled, false)
            XCTAssertTrue(commands.first?.isEnabled == true)
        }
    }

    @MainActor func testLosingActivationOnlyCancelsTheOpenMenuOnce() async {
        _ = NSApplication.shared
        let controller = AppController()
        let menu = TrackingMenu(title: "Fixture")
        let lostFocus = Notification(name: NSApplication.didResignActiveNotification)
        controller.menuNeedsUpdate(menu)
        let firstItem = menu.items.first
        controller.menuWillOpen(menu)
        controller.menuNeedsUpdate(menu)
        XCTAssertTrue(firstItem === menu.items.first)
        controller.applicationDidResignActive(lostFocus)
        controller.applicationDidResignActive(lostFocus)
        XCTAssertEqual(menu.dismissals, 1)
        controller.menuDidClose(menu)

        controller.menuWillOpen(menu)
        controller.menuDidClose(menu)
        controller.applicationDidResignActive(lostFocus)
        XCTAssertEqual(menu.dismissals, 1)
    }

    @MainActor func testSpaceChangeCancelsOnlyCurrentMenu() async {
        _ = NSApplication.shared
        let controller = AppController()
        let first = TrackingMenu(title: "First")
        let second = TrackingMenu(title: "Second")
        controller.menuWillOpen(first)
        controller.menuDidClose(first)
        controller.menuWillOpen(second)
        let center = NSWorkspace.shared.notificationCenter
        center.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        controller.menuDidClose(second)
        XCTAssertEqual(first.dismissals, 0)
        XCTAssertEqual(second.dismissals, 1)
    }
}

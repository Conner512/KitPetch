import AppKit
import XCTest
@testable import KitPetch

@MainActor
private final class TrackingMenu: NSMenu {
    var dismissals = 0
    override func cancelTracking() { dismissals += 1 }
}

final class StatusMenuTests: XCTestCase {
    @MainActor func testMenuKeepsNativeCommandsWithRoomierRowsOnTallScreens() async throws {
        _ = NSApplication.shared
        func menu(height: CGFloat) -> NSMenu {
            let result = NSMenu()
            result.showsStateColumn = false
            result.autoenablesItems = false
            for i in 0..<17 {
                if [1, 9, 13, 16].contains(i) { result.addItem(.separator()) }
                let command = result.addItem(withTitle: "截图工具栏", action: nil, keyEquivalent: "s")
                command.image = NSImage(systemSymbolName: "viewfinder", accessibilityDescription: nil)
                command.keyEquivalentModifierMask = [.option, .shift]
            }
            StatusMenuLayout.apply(to: result, availableHeight: height, fullMenu: true)
            return result
        }
        let regular = menu(height: 820)
        let small = menu(height: 544)
        let short = menu(height: 480)
        XCTAssertGreaterThanOrEqual(regular.font.pointSize, 16)
        XCTAssertGreaterThanOrEqual(small.font.pointSize, 15)
        XCTAssertEqual(regular.minimumWidth, 300)
        XCTAssertGreaterThanOrEqual(regular.size.width, 300)
        XCTAssertGreaterThan(regular.size.height, small.size.height)
        XCTAssertLessThanOrEqual(small.size.height, 544)
        XCTAssertLessThanOrEqual(short.size.height, 480)
        XCTAssertGreaterThanOrEqual(short.font.pointSize, 14)
        for item in regular.items where !item.isSeparatorItem {
            XCTAssertNil(item.view)
            XCTAssertEqual(item.image?.size, CGSize(width: 26, height: 26))
            XCTAssertTrue(item.image?.isTemplate == true)
            XCTAssertEqual(item.keyEquivalent, "s")
            XCTAssertEqual(item.keyEquivalentModifierMask, [.option, .shift])
        }
        let height = regular.size.height
        regular.removeItem(at: regular.numberOfItems - 1)
        XCTAssertGreaterThanOrEqual(height - regular.size.height, 30)
    }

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
            XCTAssertEqual(menu.minimumWidth, 300)
            XCTAssertGreaterThanOrEqual(menu.font.pointSize, 14)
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

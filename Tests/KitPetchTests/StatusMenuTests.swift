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
                if [1, 7, 9, 13, 16].contains(i) { result.addItem(.separator()) }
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
        for menu in [regular, small, short] {
            XCTAssertEqual(menu.font, NSFont.systemFont(ofSize: 14, weight: .regular))
        }
        XCTAssertEqual(regular.minimumWidth, 280)
        XCTAssertEqual(regular.size.width, 280)
        XCTAssertGreaterThan(regular.size.height, small.size.height)
        XCTAssertLessThanOrEqual(small.size.height, 544)
        XCTAssertLessThanOrEqual(short.size.height, 480)
        for item in regular.items where !item.isSeparatorItem {
            XCTAssertNil(item.view)
            XCTAssertEqual(item.image?.size, CGSize(width: 20, height: 24))
            XCTAssertTrue(item.image?.isTemplate == true)
            XCTAssertEqual(item.keyEquivalent, "s")
            XCTAssertEqual(item.keyEquivalentModifierMask, [.option, .shift])
        }
        let height = regular.size.height
        regular.removeItem(at: regular.numberOfItems - 1)
        XCTAssertEqual(height - regular.size.height, 30)
    }

    @MainActor func testDefaultLayoutKeepsCaptureTogetherAndUsesOneUpdateRow() async throws {
        _ = NSApplication.shared
        let suite = "KitPetch.StatusMenu.Groups." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var prefs = Preferences()
        prefs.completeOnboarding(history: true)
        prefs.fileTray = true
        prefs.save(defaults)
        let updates = AppUpdates(defaults: defaults, installedBuild: 1)
        updates.found(build: "2", version: "1.1")
        let controller = AppController(defaults: defaults, updates: updates)
        let menu = NSMenu()
        controller.menuNeedsUpdate(menu)
        let groups = menu.items.split(whereSeparator: \.isSeparatorItem).map { $0.map(\.title) }
        XCTAssertEqual(groups, [
            [MenuCommand.area, .window, .screen, .allInOne, .screenText, .video, .videoWindow, .videoScreen].map(\.title),
            [MenuCommand.history, .pauseHistory].map(\.title),
            [MenuCommand.collapsePins, .restorePins].map(\.title),
            [menuText("settings"), try XCTUnwrap(updates.menuUpdate?.title), menuText("quit")]
        ])
        XCTAssertEqual(menu.items.filter(\.isSeparatorItem).count, 3)
        for command in [MenuCommand.scroll, .restorePreview, .presentation, .shelf] {
            XCTAssertNil(menu.item(withTitle: command.title))
            controller.prefs.menu.show(command, true)
        }
        controller.menuNeedsUpdate(menu)
        XCTAssertNotNil(menu.item(withTitle: menuText("files")))
        let recovery = try XCTUnwrap(menu.item(withTitle: MenuCommand.restorePreview.title))
        XCTAssertEqual(recovery.representedObject as? String, ShortcutAction.restorePreview.rawValue)
        XCTAssertEqual(recovery.keyEquivalent, "")
        XCTAssertNil(recovery.toolTip)
        XCTAssertNotNil(recovery.action)
        let check = try XCTUnwrap(menu.item(withTitle: try XCTUnwrap(updates.menuUpdate?.title)))
        XCTAssertTrue(check.target === controller)
        XCTAssertEqual(check.action, NSSelectorFromString("showUpdate:"))
        XCTAssertEqual(check.representedObject as? AppUpdates.MenuUpdate, updates.menuUpdate)
        menu.performActionForItem(at: menu.index(of: check))
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertNil(controller.settings)
        for tool in [MenuCommand.scroll, .video] {
            let item = try XCTUnwrap(menu.item(withTitle: tool.title))
            XCTAssertEqual(item.representedObject as? String, tool.rawValue)
            XCTAssertEqual(item.keyEquivalent, tool == .scroll ? "l" : "r")
            XCTAssertEqual(item.keyEquivalentModifierMask, [.option, .shift])
            XCTAssertNotNil(item.action)
        }
    }

    @MainActor func testPinCommandsFollowVisibleAndCollapsedWindowsIndependently() async throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var prefs = Preferences()
        prefs.completeOnboarding(history: false)
        prefs.assistant.enabled = false
        prefs.save(defaults)
        let panels = ImagePanels(availableScreens: { [] })
        defer { panels.closePins() }
        let app = AppController(defaults: defaults, panels: panels)
        let menu = NSMenu()
        func check(_ collapse: Bool, _ restore: Bool) throws {
            app.menuNeedsUpdate(menu)
            for (action, available) in [(MenuCommand.collapsePins, collapse), (.restorePins, restore)] {
                let item = try XCTUnwrap(menu.item(withTitle: action.title))
                XCTAssertEqual(item.isEnabled, available)
                XCTAssertEqual(item.representedObject as? String, action.rawValue)
                XCTAssertEqual(item.keyEquivalent, "")
                XCTAssertNotNil(item.image)
                XCTAssertNotNil(item.action)
            }
        }
        try check(false, false)
        let first = panels.pin(DesignFixture.note(), id: nil)
        panels.pin(DesignFixture.schedule(), id: nil)
        try check(true, false)
        panels.collapsePin(first)
        try check(true, true)
        app.handle(.collapsePins)
        try check(false, true)
        XCTAssertNil(menu.item(withTitle: "已收起的贴图"))
        XCTAssertEqual(panels.collapsedPins.count, 2)
        app.handle(.restorePins)
        try check(true, false)
        XCTAssertNil(menu.item(withTitle: "已收起的贴图"))
    }

    @MainActor func testRecordingCommandFollowsCurrentStateAndHasNoShortcut() async throws {
        _ = NSApplication.shared
        let suite = "KitPetch.StatusMenu.Tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let menu = NSMenu()
        for (history, paused, title) in [(true, false, menuText("pauseHistory")), (true, true, menuText("paused")),
                                         (false, false, menuText("enableHistory"))] {
            var prefs = Preferences()
            prefs.completeOnboarding(history: history)
            prefs.paused = paused
            prefs.save(defaults)
            let controller = AppController(defaults: defaults)
            controller.menuNeedsUpdate(menu)
            XCTAssertEqual(menu.minimumWidth, 280)
            XCTAssertEqual(menu.font.pointSize, 14)
            let command = try XCTUnwrap(menu.item(withTitle: title))
            XCTAssertEqual(command.keyEquivalent, "")
            XCTAssertNotNil(command.image)
            if history {
                let options = try XCTUnwrap(command.submenu)
                XCTAssertEqual(options.item(withTitle: menuText("resume")) != nil, paused)
                XCTAssertNotNil(options.item(withTitle: menuText("fifteen")))
                XCTAssertNotNil(options.item(withTitle: menuText("indefinite")))
            } else {
                XCTAssertNil(command.submenu)
                XCTAssertNotNil(command.action)
            }
            menu.update()
            XCTAssertNil(menu.item(withTitle: MenuCommand.closePins.title))
            controller.prefs.menu.show(.closePins, true)
            controller.menuNeedsUpdate(menu)
            XCTAssertEqual(menu.item(withTitle: MenuCommand.closePins.title)?.isEnabled, false)
            XCTAssertTrue(command.isEnabled)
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

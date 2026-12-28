import AppKit
import SwiftUI
import XCTest
@testable import KitPetch

@MainActor
final class MenuPreferencesTests: XCTestCase {
    private func suite() throws -> UserDefaults {
        let name = "KitPetch.MenuPreferences." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return defaults
    }

    private func onboardedController() throws -> AppController {
        let defaults = try suite()
        var prefs = Preferences()
        prefs.completeOnboarding(history: true)
        prefs.assistant.enabled = false
        prefs.save(defaults)
        return AppController(defaults: defaults, panels: ImagePanels(availableScreens: { [] }))
    }

    func testFirstUpgradeReorderAndResetPreserveUnrelatedSettings() throws {
        _ = NSApplication.shared
        let defaults = try suite()
        var original = Preferences()
        original.completeOnboarding(history: false)
        original.assistant.pages = [[.restorePins, .area]]
        original.autoCopy = false
        original.excluded = ["test.private"]
        original.save(defaults)
        let data = try XCTUnwrap(defaults.data(forKey: "preferences.v1"))
        let legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(legacy["storedMenu"])
        let app = AppController(defaults: defaults)
        XCTAssertEqual(app.prefs.menu, MenuPreferences())
        XCTAssertTrue(app.prefs.menu.isNew(.presentation))
        XCTAssertFalse(app.prefs.menu.visible.contains(.presentation))
        let chord = KeyChord(keyCode: 18, flags: [.command, .control])
        app.keys.assign(chord, to: .area)
        app.prefs.menu.move(.screen, to: .area)
        app.prefs.menu.show(.area, false)
        app.prefs.menu.show(.scroll, true)
        let edited = app.prefs.menu
        app.prefs.menu.move(.history, to: .window)
        XCTAssertEqual(app.prefs.menu, edited)
        XCTAssertTrue(Preferences.load(defaults).menu.isNew(.presentation))
        app.prefs.menu.markViewed(.presentation)
        let reopened = AppController(defaults: defaults)
        XCTAssertEqual(reopened.prefs.menu.commands(in: .capture).prefix(3), [.screen, .area, .window])
        XCTAssertEqual(reopened.prefs.menu.visible, edited.visible)
        XCTAssertFalse(reopened.prefs.menu.isNew(.presentation))
        XCTAssertEqual(reopened.keys.label(.area), chord.label)
        XCTAssertEqual(reopened.prefs.assistant, original.assistant)
        XCTAssertTrue(reopened.prefs.assistant.pages[0].contains(.area))
        reopened.prefs.menu.resetLayout()
        var expected = MenuPreferences()
        expected.markViewed(.presentation)
        original.menu = expected
        XCTAssertEqual(Preferences.load(defaults), original)
        XCTAssertEqual(reopened.keys.label(.area), chord.label)
    }

    func testNewCommandsAppendHiddenWithIndependentReadStateAndUnknownIDsAreIgnored() throws {
        let previous = [
            "order": ["restorePins", "history", "window", "future", "window", "area", "collapsePins"],
            "visible": ["window", "history", "future"],
            "viewed": ["window", "history", "area", "collapsePins", "restorePins"]
        ]
        var next = try JSONDecoder().decode(MenuPreferences.self, from: JSONSerialization.data(withJSONObject: previous))
        XCTAssertEqual(next.visible, [.window, .history])
        XCTAssertEqual(next.commands(in: .capture).prefix(2), [.window, .area])
        XCTAssertEqual(next.commands(in: .pins), [.restorePins, .collapsePins, .closePins])
        XCTAssertFalse(next.isNew(.area))
        XCTAssertTrue(next.isNew(.presentation))
        XCTAssertTrue(next.isNew(.scroll))
        next.markViewed(.presentation)
        XCTAssertEqual(next.visible, [.window, .history])
        next.resetLayout()
        let saved = try JSONDecoder().decode(MenuPreferences.self, from: JSONEncoder().encode(next))
        XCTAssertTrue(saved.isNew(.scroll))
        XCTAssertFalse(saved.isNew(.presentation))
        XCTAssertFalse(saved.visible.contains(.presentation))
        XCTAssertEqual(saved.visible, MenuPreferences().visible)
        XCTAssertEqual(MenuGroup.allCases.flatMap { saved.commands(in: $0) }, MenuCommand.allCases)
        var prefs = Preferences()
        prefs.completeOnboarding(history: false)
        prefs.excluded = ["test.private"]
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(prefs)) as? [String: Any])
        payload["storedMenu"] = "invalid"
        let decoded = try JSONDecoder().decode(Preferences.self, from: JSONSerialization.data(withJSONObject: payload))
        XCTAssertEqual(decoded.menu, MenuPreferences())
        XCTAssertEqual(decoded.excluded, prefs.excluded)
        XCTAssertFalse(decoded.history)
    }

    func testHidingEntireGroupsLeavesOnlyFixedCommandsAndNoSeparators() throws {
        _ = NSApplication.shared
        let app = try onboardedController()
        let menu = NSMenu()
        func titles() -> [String] {
            app.menuNeedsUpdate(menu)
            return menu.items.map { $0.isSeparatorItem ? "|" : $0.title }
        }
        let fixed = ["settings", "check", "quit"].map(menuText)
        for command in MenuCommand.allCases { app.prefs.menu.show(command, false) }
        XCTAssertEqual(titles(), fixed)
        app.prefs.menu.show(.presentation, true)
        app.prefs.menu.show(.screen, true)
        app.prefs.menu.show(.restorePins, true)
        app.prefs.menu.move(.presentation, to: .area)
        let expected = [MenuCommand.presentation.title, MenuCommand.screen.title, "|", MenuCommand.restorePins.title, "|"]
        XCTAssertEqual(titles(), expected + fixed)
        app.prefs.menu.show(.shelf, true)
        app.prefs.fileTray = false
        app.prefs.musicControls = false
        XCTAssertEqual(titles(), expected + fixed)
        app.prefs.musicControls = true
        XCTAssertEqual(titles(), expected + [menuText("playback"), "|"] + fixed)
        app.menuWillOpen(menu)
        app.prefs.menu.show(.screen, false)
        XCTAssertEqual(titles(), expected + [menuText("playback"), "|"] + fixed)
        app.menuDidClose(menu)
        XCTAssertFalse(titles().contains(MenuCommand.screen.title))
        XCTAssertEqual(menu.items.filter { $0.title == menuText("check") }.count, 1)
    }

    func testLocalizedCommandsAndEveryOptionalMenuAction() throws {
        _ = NSApplication.shared
        let app = try onboardedController()
        let menu = NSMenu()
        for command in MenuCommand.allCases { app.prefs.menu.show(command, true) }
        app.menuNeedsUpdate(menu)
        for command in MenuCommand.allCases {
            let table = command == .presentation ? "Recording" : "Menu"
            let zh = RecordingStrings.text(command.rawValue, table: table, language: "zh-Hans")
            let en = RecordingStrings.text(command.rawValue, table: table, language: "en")
            XCTAssertNotEqual(zh, command.rawValue)
            XCTAssertNotEqual(en, command.rawValue)
            XCTAssertNotEqual(zh, en)
            if let shortcut = command.shortcut, ![.video, .presentation].contains(command) {
                XCTAssertEqual(zh, shortcut.title)
            }
            let title = command == .shelf ? menuText("files") : command.title
            let item = try XCTUnwrap(menu.item(withTitle: title), title)
            XCTAssertNotNil(item.image)
            XCTAssertTrue(item.action != nil || item.submenu != nil)
            XCTAssertTrue(item.target === app)
            if command.shortcut != nil {
                XCTAssertEqual(item.representedObject as? String, command.rawValue)
                XCTAssertEqual(item.action, NSSelectorFromString("menuShortcut:"))
            }
        }
        XCTAssertEqual(menu.items.filter(\.isSeparatorItem).count, 4)
        XCTAssertEqual(RecordingStrings.text("allInOne", table: "Menu", language: "zh-Hans"), "截图工具栏")
        XCTAssertEqual(RecordingStrings.text("video", table: "Menu", language: "zh-Hans"), "区域录制")
        XCTAssertEqual(RecordingStrings.text("videoWindow", table: "Menu", language: "zh-Hans"), "窗口录制")
        XCTAssertEqual(RecordingStrings.text("videoScreen", table: "Menu", language: "zh-Hans"), "全屏录制")
    }

    func testRecordingPresetsSelectOnlyTheCurrentDisplayAndRequireStart() throws {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 1200, height: 800)
        for target in [MenuRecordingTarget.region, .window, .screen] {
            for current in [false, true] {
                let view = RegionSelectionView(size: bounds.size, visible: bounds, scale: 2,
                                               state: CaptureProgress(tool: .video, video: .mp4))
                var selections = [CGRect]()
                view.onConfirm = { area, action in
                    XCTAssertEqual(action, .startRecording)
                    selections.append(area)
                }
                view.prepareRecording(target, currentDisplay: current)
                let full = target == .screen && current
                XCTAssertEqual(view.hasSelection, full)
                view.pressReturn()
                XCTAssertTrue(selections.isEmpty)
                view.confirmSelection()
                XCTAssertEqual(selections, full ? [bounds] : [])
            }
        }
    }

    func testSettingsDragCheckboxAndUnreadBadgeEditTheActualMenu() async throws {
        _ = NSApplication.shared
        try XCTSkipUnless(NSScreen.screens.isEmpty, "Use the offscreen settings window.")
        let app = try onboardedController()
        app.section = .menuBar
        let host = NSHostingView(rootView: SettingsView(controller: app).environment(\.controlActiveState, .key))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: SettingsStyle.defaultSize.width, height: 1280),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        host.sizingOptions = []
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))

        func grip(_ command: MenuCommand) throws -> CGPoint {
            func find(_ view: NSView) -> NSView? {
                if view.identifier?.rawValue == "menu.reorder." + command.rawValue { return view }
                return view.subviews.lazy.compactMap(find).first
            }
            let view = try XCTUnwrap(find(host))
            let point = view.convert(.init(x: view.bounds.midX, y: view.bounds.midY), to: nil)
            XCTAssertTrue(host.hitTest(point) === view)
            return point
        }
        func mouse(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        func click(_ point: CGPoint) async throws {
            window.sendEvent(try mouse(.leftMouseDown, at: point))
            window.sendEvent(try mouse(.leftMouseUp, at: point))
            try await Task.sleep(for: .milliseconds(60))
        }
        func drag(_ source: MenuCommand, to destination: MenuCommand) async throws {
            let start = try grip(source), end = try grip(destination)
            let handle = try XCTUnwrap(host.hitTest(start))
            handle.mouseDown(with: try mouse(.leftMouseDown, at: start))
            handle.mouseDragged(with: try mouse(.leftMouseDragged, at: end))
            handle.mouseUp(with: try mouse(.leftMouseUp, at: end))
            try await Task.sleep(for: .milliseconds(60))
        }
        try await drag(.area, to: .screen)
        let menu = NSMenu()
        app.menuNeedsUpdate(menu)
        XCTAssertEqual(menu.items.prefix(3).map(\.title), [MenuCommand.window, .screen, .area].map(\.title))
        let reordered = app.prefs.menu
        try await drag(.area, to: .history)
        XCTAssertEqual(app.prefs.menu, reordered)
        let row = try grip(.presentation)
        let label = (MenuCommand.presentation.title as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: 15, weight: .medium)
        ])
        try await click(CGPoint(x: 122 + label.width, y: row.y))
        XCTAssertFalse(app.prefs.menu.isNew(.presentation))
        XCTAssertFalse(app.prefs.menu.visible.contains(.presentation))
        try await click(CGPoint(x: 54, y: row.y))
        XCTAssertTrue(app.prefs.menu.visible.contains(.presentation))
        app.menuNeedsUpdate(menu)
        XCTAssertNotNil(menu.item(withTitle: MenuCommand.presentation.title))
        XCTAssertEqual(app.prefs.menu, Preferences.load(app.defaults).menu)

        // The settings recovery action works even with all three other
        // routes (menu item, Assistant, key binding) unavailable.
        app.prefs.menu.show(.restorePins, false)
        defer { app.panels.closePins() }
        for _ in 0..<2 { app.panels.collapsePin(app.panels.pin(DesignFixture.note(), id: nil)) }
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(app.panels.collapsedPins.count, 2)
        XCTAssertFalse(app.keys.isAssigned(.restorePins))
        XCTAssertFalse(app.prefs.assistant.enabled)
        let bottom = try grip(.closePins)
        try await click(.init(x: 100, y: bottom.y - 50))
        XCTAssertFalse(app.panels.hasCollapsedPins)
        XCTAssertTrue(app.panels.hasVisiblePins)
        XCTAssertFalse(app.prefs.menu.visible.contains(.restorePins))
    }

    func testDesktopStatusMenuTracksEditsAndRecoversPins() async throws {
        _ = NSApplication.shared
        try XCTSkipIf(NSScreen.screens.isEmpty, "Requires a desktop for the native status item.")
        let app = AppController(defaults: try suite())
        app.prefs.completeOnboarding(history: false)
        app.prefs.assistant.enabled = false
        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        app.installStatusItem(status)
        defer {
            app.panels.closePins()
            NSStatusBar.system.removeStatusItem(status)
        }
        let menu = try XCTUnwrap(status.menu)
        let button = try XCTUnwrap(status.button)
        func openMenu() {
            let cancel: @MainActor @Sendable () -> Void = { menu.cancelTracking() }
            let timer = Timer(timeInterval: 0.15, repeats: false) { _ in
                MainActor.assumeIsolated { cancel() }
            }
            RunLoop.main.add(timer, forMode: .eventTracking)
            defer { timer.invalidate() }
            menu.popUp(positioning: nil, at: .zero, in: button)
        }
        openMenu()
        XCTAssertEqual(menu.items.first?.title, MenuCommand.area.title)
        let count = menu.numberOfItems
        for _ in 0..<2 { _ = app.panels.pin(DesignFixture.note(), id: nil) }
        openMenu()
        let collapse = try XCTUnwrap(menu.item(withTitle: MenuCommand.collapsePins.title))
        XCTAssertTrue(collapse.isEnabled)
        menu.performActionForItem(at: menu.index(of: collapse))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(app.panels.collapsedPins.count, 2)
        openMenu()
        XCTAssertEqual(menu.numberOfItems, count)
        XCTAssertNil(menu.item(withTitle: "已收起的贴图"))
        app.prefs.menu.show(.restorePins, false)
        app.prefs.menu.move(.screen, to: .area)
        openMenu()
        XCTAssertEqual(menu.items.first?.title, MenuCommand.screen.title)
        XCTAssertNil(menu.item(withTitle: MenuCommand.restorePins.title))
        XCTAssertEqual(app.panels.collapsedPins.count, 2)
        app.prefs.menu.show(.restorePins, true)
        openMenu()
        let restore = try XCTUnwrap(menu.item(withTitle: MenuCommand.restorePins.title))
        XCTAssertTrue(restore.isEnabled)
        menu.performActionForItem(at: menu.index(of: restore))
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertFalse(app.panels.hasCollapsedPins)
        XCTAssertTrue(app.panels.hasVisiblePins)
    }
}

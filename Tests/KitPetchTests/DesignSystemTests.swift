import AppKit
import XCTest
@testable import KitPetch

final class DesignSystemTests: XCTestCase {
    func testSearchMatchesTitlesSynonymsAndMultipleTerms() {
        XCTAssertEqual(SettingsSection.results(for: "   "), SettingsSection.allCases)
        XCTAssertEqual(SettingsSection.results(for: "开机"), [.general])
        XCTAssertEqual(SettingsSection.results(for: "悬浮 位置"), [.screenshot])
        XCTAssertEqual(SettingsSection.results(for: "  历史   存储 "), [.clipboard])
        XCTAssertEqual(SettingsSection.results(for: "排除应用"), [.privacy])
        XCTAssertEqual(SettingsSection.results(for: "版本 更新"), [.updates])
        XCTAssertEqual(SettingsSection.results(for: "截图保存规则"), [.screenshot])
        for query in ["pro", "Free", "买断", "权益", "许可与更新"] {
            XCTAssertTrue(SettingsSection.results(for: query).isEmpty)
        }
        XCTAssertEqual(SettingsSection.results(for: "纯文本"), [.clipboard, .hotkeys])
        XCTAssertTrue(SettingsSection.results(for: "没有这个项目").isEmpty)
    }

    @MainActor func testBrandAndMenuIcons() async throws {
        _ = NSApplication.shared
        XCTAssertTrue(KitPetchBrand.artwork.isValid)
        let active = KitPetchBrand.statusIcon(paused: false)
        let paused = KitPetchBrand.statusIcon(paused: true)
        for mark in [active, paused] {
            XCTAssertTrue(mark.isTemplate)
            XCTAssertEqual(mark.size, .init(width: 18, height: 18))
            XCTAssertNotNil(mark.tiffRepresentation)
        }
        XCTAssertNotEqual(active.tiffRepresentation, paused.tiffRepresentation)
        for section in SettingsSection.allCases where section != .clipboard {
            XCTAssertNotNil(NSImage(systemSymbolName: section.icon, accessibilityDescription: nil))
        }
        for tool in EditorTool.allCases {
            XCTAssertNotNil(NSImage(systemSymbolName: tool.symbol, accessibilityDescription: nil))
        }
    }

    @MainActor func testMenuActionsReflectCurrentBindings() async throws {
        _ = NSApplication.shared
        let name = "KitPetchTests.Design." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var prefs = Preferences()
        prefs.completeOnboarding(history: true)
        prefs.save(defaults)
        let controller = AppController(defaults: defaults)
        let menu = NSMenu()
        controller.menuNeedsUpdate(menu)
        XCTAssertTrue(menu.items.contains { $0.title == menuText("check") })
        XCTAssertFalse(menu.items.contains { $0.title.contains("许可") })
        for command in [MenuCommand.area, .window, .screen, .history, .allInOne, .screenText] {
            let action = try XCTUnwrap(command.shortcut)
            let item = try XCTUnwrap(menu.items.first { $0.representedObject as? String == action.rawValue })
            XCTAssertEqual(item.title, command.title)
            XCTAssertEqual(item.keyEquivalent, String(controller.keys.label(action).suffix(1)).lowercased())
            XCTAssertEqual(item.keyEquivalentModifierMask, [.option, .shift])
            XCTAssertFalse(item.allowsAutomaticKeyEquivalentLocalization)
        }
        controller.keys.assign(KeyChord(keyCode: 18, flags: [.control, .command, .option]), to: .area)
        controller.menuNeedsUpdate(menu)
        let area = try XCTUnwrap(menu.item(withTitle: MenuCommand.area.title))
        XCTAssertEqual(area.keyEquivalent, "1")
        XCTAssertEqual(area.keyEquivalentModifierMask, [.control, .command, .option])
        XCTAssertEqual(menu.item(withTitle: menuText("settings"))?.keyEquivalent, ",")
        XCTAssertEqual(menu.item(withTitle: menuText("quit"))?.keyEquivalent, "q")
        // Capture, clipboard, pins and the fixed commands are separate.
        XCTAssertEqual(menu.items.filter(\.isSeparatorItem).count, 3)
        controller.keys.assign(KeyChord(keyCode: 2, flags: [.control, .option]), to: .collapsePins)
        controller.keys.assign(KeyChord(keyCode: 32, flags: [.control, .option]), to: .restorePins)
        controller.menuNeedsUpdate(menu)
        for (action, key) in [(MenuCommand.collapsePins, "d"), (.restorePins, "u")] {
            let item = try XCTUnwrap(menu.item(withTitle: action.title))
            XCTAssertEqual(item.keyEquivalent, key)
            XCTAssertEqual(item.keyEquivalentModifierMask, [.control, .option])
        }
        for item in menu.items where !item.isSeparatorItem {
            XCTAssertNotNil(item.image, item.title)
            XCTAssertNil(item.view, item.title)
            #if compiler(>=6.4)
            if #available(macOS 27, *) { XCTAssertEqual(item.preferredImageVisibility, .visible) }
            #endif
        }
    }
}

import AppKit
import XCTest
@testable import KitPetch

final class AssistantPreferencesTests: XCTestCase {
    func testFirstRunAndShortcutLibrary() {
        let settings = Preferences().assistant
        XCTAssertTrue(settings.enabled)
        XCTAssertTrue(settings.remember)
        XCTAssertEqual(settings.scale, 1)
        XCTAssertEqual(settings.dotAppearance, .system)
        XCTAssertEqual(settings.pages, [[.area, .window, .palette, .clipboard]])
        XCTAssertEqual(settings.pages[0].map(\.title), ["区域截图", "窗口截图", "截图菜单", "呼出剪贴板"])
        XCTAssertEqual(settings.pages[0].compactMap(\.shortcut), [.area, .window, .allInOne, .history])
        XCTAssertEqual(Set(AssistantAction.allCases.compactMap(\.shortcut)), Set(ShortcutAction.allCases))
        XCTAssertNil(AssistantAction.more.shortcut)
        for term in ["显示助手", "圆点颜色", "助手 深色", "浅色", "跟随系统", "悬浮球", "扇形菜单", "再次展开时", "编辑 下一层", "回到首页"] {
            XCTAssertTrue(SettingsSection.results(for: term).contains(.assistant), term)
        }
    }

    func testDotAppearanceHasIndependentPersistenceAndSafeFallback() throws {
        let suite = "AssistantPreferences.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var prefs = Preferences()
        prefs.appearance = .dark
        prefs.assistant = AssistantPreferences(enabled: false, remember: false, pages: [[.area]], scale: 0.8)
        let original = prefs.assistant
        for mode in Appearance.allCases {
            prefs.assistant.dotAppearance = mode
            prefs.save(defaults)
            let saved = Preferences.load(defaults)
            XCTAssertEqual(saved.assistant, prefs.assistant)
            XCTAssertEqual(saved.appearance, .dark)
        }
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        for value in [nil, "future", 42] as [Any?] {
            json["dotAppearance"] = value
            let data = try JSONSerialization.data(withJSONObject: json)
            XCTAssertEqual(try JSONDecoder().decode(AssistantPreferences.self, from: data), original)
        }
    }

    @MainActor func testAllActionsProvideSymbols() {
        for action in AssistantAction.allCases {
            XCTAssertNotNil(NSImage(systemSymbolName: action.icon, accessibilityDescription: nil), action.title)
        }
    }

    func testEditingPreservesOneToSixUniqueSlotsPerPage() {
        var menu = AssistantPreferences()
        for _ in 0..<5 { menu.remove(at: 0, in: 0) }
        XCTAssertEqual(menu.pages, [[.clipboard]])
        menu.add(.clipboard, at: 0)
        XCTAssertEqual(menu.pages, [[.clipboard]])
        menu.replace(at: 0, in: 0, with: .area)
        for action in [AssistantAction.window, .palette, .recording, .text, .plain, .more] {
            menu.add(action, at: 0)
        }
        XCTAssertEqual(menu.pages, [[.area, .window, .palette, .recording, .text, .plain]])
        menu.move(from: 4, to: 1, in: 0)
        menu.replace(at: 0, in: 0, with: .window)
        menu.remove(at: 6, in: 0)
        menu.add(.area, at: 1)
        XCTAssertEqual(menu.pages, [[.area, .text, .window, .palette, .recording, .plain]])
    }

    func testMoreLinksArbitraryDepthAndRemovingItDropsOnlyDescendants() {
        var menu = AssistantPreferences()
        for level in 0..<8 {
            menu.add(.more, at: level)
            XCTAssertEqual(menu.pages.count, level + 2)
            menu.move(from: 4, to: 0, in: level)
            XCTAssertEqual(menu.pages[level].first, .more)
        }
        menu.replace(at: 0, in: 8, with: .plain)
        XCTAssertEqual(menu.openingLevel(last: 8), 8)
        menu.remember = false
        XCTAssertEqual(menu.openingLevel(last: 8), 0)
        menu.remember = true
        menu.replace(at: 0, in: 3, with: .restore)
        XCTAssertEqual(menu.pages.count, 4)
        XCTAssertEqual(menu.pages[3].first, .restore)
        XCTAssertEqual(menu.openingLevel(last: 8), 0)
        XCTAssertEqual(menu.openingLevel(last: 3), 3)
        menu.remove(at: 0, in: 0)
        XCTAssertEqual(menu.pages, [AssistantPreferences.home])
        for last in [-1, 0, 3] { XCTAssertEqual(menu.openingLevel(last: last), 0) }
    }

    func testDisabledAssistantRetainsAllPagesAndReopenRuleAcrossLaunches() throws {
        let suite = "AssistantPreferences.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var prefs = Preferences()
        prefs.completeOnboarding(history: false)
        prefs.previewSeconds = 234
        prefs.save(defaults)
        XCTAssertEqual(Preferences.load(defaults).assistant, AssistantPreferences())
        prefs.assistant.remember = false
        prefs.assistant.scale = 1.31
        prefs.assistant.add(.more, at: 0)
        prefs.assistant.add(.restore, at: 1)
        prefs.assistant.enabled = false
        prefs.save(defaults)
        let saved = Preferences.load(defaults)
        XCTAssertEqual(saved, prefs)
        XCTAssertFalse(saved.assistant.enabled)
        XCTAssertFalse(saved.assistant.remember)
        XCTAssertEqual(saved.assistant.scale, 1.31)
        XCTAssertEqual(saved.assistant.pages[1].last, .restore)
    }

    func testScaleValidatesAllWritesAndDecodesBetaTwoMenus() throws {
        var menu = AssistantPreferences(scale: 2)
        XCTAssertEqual(menu.scale, 1.5)
        menu.scale = 0
        XCTAssertEqual(menu.scale, 1 / 1.5)
        menu.scale = .nan
        XCTAssertEqual(menu.scale, 1)
        for scale in [1 / 1.5, 0.92, 1, 1.5] {
            menu.scale = scale
            let encoded = try JSONEncoder().encode(menu)
            XCTAssertEqual(try JSONDecoder().decode(AssistantPreferences.self, from: encoded).scale, scale)
        }

        let old: [String: Any] = ["enabled": false, "remember": false, "pages": [["more"], ["area"]]]
        for (value, expected) in [(nil, 1.0), ("bad", 1.0), (-2, 1 / 1.5), (7, 1.5)] as [(Any?, Double)] {
            var payload = old
            payload["scale"] = value
            let data = try JSONSerialization.data(withJSONObject: payload)
            let decoded = try JSONDecoder().decode(AssistantPreferences.self, from: data)
            XCTAssertEqual(decoded, AssistantPreferences(enabled: false, remember: false,
                                                         pages: [[.more], [.area]], scale: expected))
        }
    }

    func testUnknownAndInvalidAssistantDataLeavesOtherPreferencesAlone() throws {
        var prefs = Preferences()
        prefs.completeOnboarding(history: false)
        prefs.previewSeconds = 234
        let data = try JSONEncoder().encode(prefs)
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(payload["storedAssistant"])
        func decode(_ value: Any) throws -> AssistantPreferences {
            payload["storedAssistant"] = value
            let settings = try JSONDecoder().decode(Preferences.self, from: JSONSerialization.data(withJSONObject: payload))
            XCTAssertTrue(settings.onboarded)
            XCTAssertFalse(settings.history)
            XCTAssertEqual(settings.previewSeconds, 234)
            return settings.assistant
        }
        XCTAssertEqual(try decode(42), AssistantPreferences())
        XCTAssertEqual(try decode(["pages": [[]] as [[String]]]), AssistantPreferences())
        let future = try decode(["enabled": false, "pages": [
            ["area", "future", "area", "more"],
            ["plain", "area", "screen", "scroll", "palette", "window", "clipboard"],
            ["text"]
        ]] as [String: Any])
        XCTAssertFalse(future.enabled)
        XCTAssertEqual(future.pages, [[.area, .more], [.plain, .area, .screen, .scroll, .palette, .window]])
        let dangling = try decode(["pages": [["more"]]])
        XCTAssertEqual(dangling.pages.count, 2)
        XCTAssertFalse(dangling.pages[1].isEmpty)
    }
}

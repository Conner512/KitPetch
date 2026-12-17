import AppKit
import XCTest
@testable import KitPetch

@MainActor
private final class TestHotKeys: HotKeyRegistry {
    var reserved = Set<KeyChord>()
    var installed: [ShortcutAction: KeyChord] = [:]
    var fire: ((ShortcutAction) -> Void)?
    var escape: (() -> Void)?
    func setEscape(_ action: (() -> Void)?) -> Bool {
        escape = action
        return action != nil
    }

    func install(_ chords: [ShortcutAction: KeyChord],
                 action: @escaping (ShortcutAction) -> Void) -> Set<ShortcutAction> {
        installed = chords.filter { !reserved.contains($0.value) }
        fire = action
        return Set(chords.keys).subtracting(installed.keys)
    }

    func stop() {
        installed = [:]
        fire = nil
    }
}

final class HotKeysTests: XCTestCase {
    @MainActor
    func testScreenTextUpgradeKeepsExistingBindingsAndEscapeIsTemporary() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var saved = Dictionary(uniqueKeysWithValues: ShortcutAction.allCases.dropLast().map { ($0, $0.standard) })
        XCTAssertEqual(ShortcutAction.screenText.standard.label, "⌥⇧T")
        saved[.window] = ShortcutAction.screenText.standard
        defaults.set(try JSONEncoder().encode(saved), forKey: "KitPetch.shortcuts.v1")
        let mock = TestHotKeys()
        let keys = HotKeys(defaults: defaults, registry: mock)
        keys.start()
        XCTAssertEqual(mock.installed, saved)
        XCTAssertEqual(keys.failures, [.screenText])
        keys.assign(ShortcutAction.window.standard, to: .window)
        XCTAssertEqual(mock.installed[.screenText], ShortcutAction.screenText.standard)
        var cancellations = 0
        XCTAssertNil(mock.escape)
        XCTAssertTrue(keys.setScreenTextCancel { cancellations += 1 })
        mock.escape?()
        keys.setScreenTextCancel(nil)
        mock.escape?()
        XCTAssertEqual(cancellations, 1)
        keys.stop()
    }

    @MainActor
    func testConflictRollbackPersistenceAndRestore() throws {
        let suite = "KitPetch.Shortcuts.Tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let mock = TestHotKeys()
        let keys = HotKeys(defaults: defaults, registry: mock)
        keys.start()
        XCTAssertEqual(mock.installed.count, 7)
        XCTAssertEqual(keys.label(.history), "⌥⇧V")
        XCTAssertEqual(keys.label(.plainText), "⌘⇧V")
        XCTAssertEqual(mock.installed[.plainText], KeyChord(keyCode: 9, flags: [.command, .shift]))
        let newKey = KeyChord(keyCode: 9, flags: [.command, .option, .capsLock])
        keys.assign(newKey, to: .history)
        XCTAssertEqual(keys.label(.history), "⌥⌘V")
        XCTAssertEqual(HotKeys(defaults: defaults, registry: mock).label(.history), "⌥⌘V")

        let reserved = KeyChord(keyCode: 18, flags: [.control, .shift])
        mock.reserved.insert(reserved)
        keys.assign(reserved, to: .history)
        XCTAssertNotNil(keys.feedback)
        XCTAssertEqual(mock.installed[.history], newKey)
        XCTAssertEqual(HotKeys(defaults: defaults, registry: mock).label(.history), "⌥⌘V")
        keys.assign(ShortcutAction.area.standard, to: .history)
        XCTAssertNotNil(keys.feedback)
        XCTAssertEqual(mock.installed[.history], newKey)
        keys.reset()
        XCTAssertEqual(mock.installed[.history], ShortcutAction.history.standard)
        XCTAssertEqual(HotKeys(defaults: defaults, registry: mock).label(.history), "⌥⇧V")
        keys.stop()
        XCTAssertTrue(mock.installed.isEmpty)
    }

    @MainActor
    func testStartupConflictDoesNotDisableOtherActions() throws {
        let suite = "KitPetch.Shortcuts.Tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let mock = TestHotKeys()
        mock.reserved.insert(ShortcutAction.window.standard)
        let keys = HotKeys(defaults: defaults, registry: mock)
        var pressed: [ShortcutAction] = []
        keys.onAction = { pressed.append($0) }
        keys.start()
        XCTAssertNotNil(keys.issue)
        XCTAssertEqual(keys.failures, [.window])
        XCTAssertEqual(mock.installed.count, 6)
        let item = NSMenuItem(title: ShortcutAction.window.title, action: nil, keyEquivalent: "w")
        keys.configureMenuShortcut(item, for: .window)
        XCTAssertTrue(item.isEnabled)
        XCTAssertEqual(item.keyEquivalent, "")
        XCTAssertNotNil(item.toolTip)
        if #available(macOS 14.4, *) { XCTAssertEqual(item.subtitle, "快捷键未启用") }
        XCTAssertEqual(mock.installed.count, 6)
        mock.fire?(.area)
        mock.fire?(.plainText)
        XCTAssertEqual(pressed, [.area, .plainText])
        keys.assign(KeyChord(keyCode: 30, flags: [.option, .command]), to: .window)
        XCTAssertNotNil(keys.feedback) // Non-alphanumeric ANSI key.
        keys.assign(KeyChord(keyCode: 10, flags: [.option]), to: .window)
        XCTAssertNotNil(keys.feedback)
        keys.assign(KeyChord(keyCode: 1, flags: [.option, .command]), to: .window)
        XCTAssertNil(keys.issue)
        XCTAssertEqual(mock.installed.count, 7)
        keys.configureMenuShortcut(item, for: .window)
        XCTAssertEqual(item.keyEquivalent, "s")
        XCTAssertEqual(item.keyEquivalentModifierMask, [.option, .command])
        XCTAssertNil(item.toolTip)
        if #available(macOS 14.4, *) { XCTAssertNil(item.subtitle) }
        keys.stop()
    }

    @MainActor
    func testFourActionProfileKeepsCustomBindingsAndAddsPlainText() throws {
        let suite = "KitPetch.Shortcuts.Tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let previous: [ShortcutAction: KeyChord] = [
            .area: .init(keyCode: 0, flags: [.control, .command]),
            .window: .init(keyCode: 1, flags: [.control, .command]),
            .screen: .init(keyCode: 2, flags: [.control, .command]),
            .history: .init(keyCode: 3, flags: [.control, .command])
        ]
        defaults.set(try JSONEncoder().encode(previous), forKey: "KitPetch.shortcuts.v1")
        let mock = TestHotKeys()
        let keys = HotKeys(defaults: defaults, registry: mock)
        keys.start()
        var expected = previous
        expected[.plainText] = ShortcutAction.plainText.standard
        expected[.allInOne] = ShortcutAction.allInOne.standard
        expected[.screenText] = ShortcutAction.screenText.standard
        XCTAssertEqual(mock.installed, expected)
        XCTAssertNil(keys.issue)
        let alternate = KeyChord(keyCode: 9, flags: [.control, .shift])
        keys.assign(alternate, to: .plainText)
        expected[.plainText] = alternate
        XCTAssertEqual(mock.installed, expected)
        keys.stop()
        let restored = HotKeys(defaults: defaults, registry: mock)
        restored.start()
        XCTAssertEqual(mock.installed, expected)

        mock.reserved.insert(ShortcutAction.plainText.standard)
        restored.reset()
        XCTAssertNotNil(restored.feedback)
        XCTAssertEqual(mock.installed, expected)
        XCTAssertEqual(HotKeys(defaults: defaults, registry: mock).label(.plainText), alternate.label)
        mock.reserved.removeAll()
        restored.reset()
        XCTAssertNil(restored.feedback)
        for action in ShortcutAction.allCases { XCTAssertEqual(mock.installed[action], action.standard) }
        restored.stop()
    }

    @MainActor
    func testLegacyConflictPreservesOwnerUntilUserReassigns() throws {
        let suite = "KitPetch.Shortcuts.Tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let previous: [ShortcutAction: KeyChord] = [
            .area: ShortcutAction.area.standard, .window: ShortcutAction.window.standard,
            .screen: ShortcutAction.screen.standard, .history: ShortcutAction.plainText.standard
        ]
        defaults.set(try JSONEncoder().encode(previous), forKey: "KitPetch.shortcuts.v1")
        let mock = TestHotKeys()
        let keys = HotKeys(defaults: defaults, registry: mock)
        keys.start()
        XCTAssertEqual(mock.installed, previous.merging([.allInOne: ShortcutAction.allInOne.standard, .screenText: ShortcutAction.screenText.standard]) { old, _ in old })
        XCTAssertEqual(keys.failures, [.plainText])
        XCTAssertTrue(keys.issue?.contains(ShortcutAction.history.title) == true)
        XCTAssertEqual(keys.label(.plainText), "未设置")
        keys.assign(ShortcutAction.plainText.standard, to: .plainText)
        XCTAssertNotNil(keys.feedback)
        XCTAssertEqual(mock.installed, previous.merging([.allInOne: ShortcutAction.allInOne.standard, .screenText: ShortcutAction.screenText.standard]) { old, _ in old })
        let reserved = KeyChord(keyCode: 9, flags: [.control, .shift])
        mock.reserved.insert(reserved)
        keys.assign(reserved, to: .plainText)
        XCTAssertNotNil(keys.feedback)
        XCTAssertEqual(mock.installed, previous.merging([.allInOne: ShortcutAction.allInOne.standard, .screenText: ShortcutAction.screenText.standard]) { old, _ in old })
        XCTAssertEqual(keys.failures, [.plainText])
        keys.assign(ShortcutAction.history.standard, to: .history)
        XCTAssertEqual(mock.installed[.history], ShortcutAction.history.standard)
        XCTAssertEqual(mock.installed[.plainText], ShortcutAction.plainText.standard)
        XCTAssertNil(keys.issue)
        keys.stop()
    }

    @MainActor
    func testFiveActionProfileAlreadyUsingPaletteChord() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var saved = Dictionary(uniqueKeysWithValues: ShortcutAction.allCases.dropLast(2).map { ($0, $0.standard) })
        saved[.window] = ShortcutAction.allInOne.standard
        defaults.set(try JSONEncoder().encode(saved), forKey: "KitPetch.shortcuts.v1")
        let mock = TestHotKeys()
        let keys = HotKeys(defaults: defaults, registry: mock)
        keys.start()
        XCTAssertEqual(mock.installed, saved.merging([.screenText: ShortcutAction.screenText.standard]) { old, _ in old })
        XCTAssertEqual(keys.label(.window), "⌥⇧S")
        XCTAssertEqual(keys.failures, [.allInOne])
        XCTAssertTrue(keys.issue?.contains("窗口截图") == true)
        keys.assign(ShortcutAction.window.standard, to: .window)
        XCTAssertEqual(mock.installed[.allInOne], ShortcutAction.allInOne.standard)
        XCTAssertNil(keys.issue)
        keys.stop()
    }
}

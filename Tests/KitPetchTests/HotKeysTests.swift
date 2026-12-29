import AppKit
import Carbon.HIToolbox
import XCTest
@testable import KitPetch

@MainActor
final class TestHotKeys: HotKeyRegistry {
    private(set) var installCount = 0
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
        installCount += 1
        installed = chords.filter { !reserved.contains($0.value) }
        fire = action
        return Set(chords.keys).subtracting(installed.keys)
    }

    func suspendBindings() {
        installed = [:]
        fire = nil
    }

    func stop() {
        suspendBindings()
        escape = nil
    }
}

final class HotKeysTests: XCTestCase {
    @MainActor func testResetOneChecksConflictsAndWakeRestoresOnlyCurrentBindings() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let registry = TestHotKeys()
        let keys = HotKeys(defaults: defaults, registry: registry)
        keys.start()
        defer { keys.stop() }
        let original = try XCTUnwrap(registry.installed[.area])
        let other = KeyChord(keyCode: 35, flags: [.control, .option, .shift])
        keys.assign(other, to: .area)
        keys.assign(original, to: .presentation)
        keys.reset(.area)
        XCTAssertNotNil(keys.feedback)
        XCTAssertEqual(registry.installed[.area], other)
        XCTAssertEqual(registry.installed[.presentation], original)
        keys.reset(.presentation)
        registry.reserved.insert(original)
        keys.reset(.area)
        XCTAssertNotNil(keys.feedback)
        XCTAssertEqual(registry.installed[.area], other)
        registry.reserved.removeAll()
        keys.assign(KeyChord(keyCode: 7, flags: [.control, .option, .shift]), to: .history)
        let history = try XCTUnwrap(registry.installed[.history])
        keys.reset(.area)
        XCTAssertNil(keys.feedback)
        XCTAssertFalse(keys.canReset(.area))
        XCTAssertEqual(registry.installed[.area], original)
        XCTAssertEqual(registry.installed[.history], history)
        let installed = registry.installed
        for i in 0..<100 {
            keys.setScreenTextCancel {}
            registry.stop()
            keys.refreshAfterWake(active: i.isMultiple(of: 2))
            if i.isMultiple(of: 2) { XCTAssertTrue(registry.installed.isEmpty) }
            keys.appActivationChanged(false)
            XCTAssertEqual(registry.installed, installed)
            XCTAssertNotNil(registry.escape)
        }
        XCTAssertEqual(HotKeys(defaults: defaults, registry: TestHotKeys()).label(.history), history.label)
    }

    @MainActor
    func testPresentationOptionalShortcutRejectsConflictAndCanBeRebound() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let registry = TestHotKeys()
        let keys = HotKeys(defaults: defaults, registry: registry)
        keys.start()
        let before = registry.installed
        XCTAssertNil(before[.presentation])
        XCTAssertEqual(AssistantAction.presentation.shortcut, .presentation)
        XCTAssertEqual(AssistantPreferences.home, [.area, .window, .palette, .clipboard])
        keys.assign(try XCTUnwrap(before[.area]), to: .presentation)
        XCTAssertEqual(registry.installed, before)
        let chord = KeyChord(keyCode: 35, flags: [.control, .option, .shift])
        keys.assign(chord, to: .presentation)
        XCTAssertEqual(registry.installed[.presentation], chord)
        keys.stop()
        let restored = HotKeys(defaults: defaults, registry: registry)
        var received = [ShortcutAction]()
        restored.onAction = { received.append($0) }
        restored.start()
        defer { restored.stop() }
        XCTAssertEqual(registry.installed[.presentation], chord)
        registry.fire?(.presentation)
        XCTAssertEqual(received, [.presentation])
        restored.clearOptionalShortcut(.presentation)
        XCTAssertEqual(registry.installed, before)

        guard let screen = NSScreen.screens.first, screen.visibleFrame.width >= 600 else { return }
        var session: PresentationSession?
        session = PresentationSession(screen: screen, keys: restored) { _ in session?.close() }
        try XCTUnwrap(registry.escape)()
        XCTAssertTrue(session?.closed == true)
        XCTAssertNil(registry.escape)
        XCTAssertEqual(registry.installed, before)
        session = nil
    }

    @MainActor
    func testPinShortcutsStartEmptyAndSaveClearAndResetIndependently() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let registry = TestHotKeys()
        let keys = HotKeys(defaults: defaults, registry: registry)
        keys.start()
        let initial = registry.installed
        for action in ShortcutAction.pinCommands {
            XCTAssertNil(action.standard)
            XCTAssertFalse(keys.isAssigned(action))
            XCTAssertEqual(keys.label(action), "未设置")
            XCTAssertNil(initial[action])
            XCTAssertTrue(SettingsSection.results(for: action.title).contains(.hotkeys))
        }
        let down = KeyChord(keyCode: 2, flags: [.control, .option])
        let up = KeyChord(keyCode: 32, flags: [.control, .option])
        keys.assign(down, to: .collapsePins)
        keys.assign(down, to: .restorePins)
        XCTAssertFalse(keys.isAssigned(.restorePins))
        keys.assign(up, to: .restorePins)
        keys.stop()
        let reloaded = HotKeys(defaults: defaults, registry: registry)
        var commands = [ShortcutAction]()
        reloaded.onAction = { commands.append($0) }
        reloaded.start()
        defer { reloaded.stop() }
        XCTAssertEqual(registry.installed[.collapsePins], down)
        XCTAssertEqual(registry.installed[.restorePins], up)
        registry.fire?(.collapsePins)
        registry.fire?(.restorePins)
        XCTAssertEqual(commands, [.collapsePins, .restorePins])
        reloaded.clearOptionalShortcut(.collapsePins)
        XCTAssertNil(registry.installed[.collapsePins])
        XCTAssertEqual(registry.installed[.restorePins], up)
        reloaded.reset()
        XCTAssertEqual(registry.installed, initial)
    }

    @MainActor
    func testRestorePreviewShortcutIsOptInPersistsAndCanBeCleared() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let registry = TestHotKeys()
        let keys = HotKeys(defaults: defaults, registry: registry)
        keys.start()
        let before = registry.installed
        XCTAssertNil(before[.restorePreview])
        XCTAssertFalse(before.values.contains(KeyChord(keyCode: 15, flags: [.command])))
        XCTAssertNil(keys.issue)
        let item = NSMenuItem(title: "恢复预览", action: nil, keyEquivalent: "r")
        keys.configureMenuShortcut(item, for: .restorePreview)
        XCTAssertEqual(item.keyEquivalent, "")
        XCTAssertNil(item.toolTip)
        if #available(macOS 14.4, *) { XCTAssertNil(item.subtitle) }
        let chord = KeyChord(keyCode: 15, flags: [.control, .option])
        keys.assign(chord, to: .restorePreview)
        XCTAssertEqual(registry.installed[.restorePreview], chord)
        keys.stop()
        let restored = HotKeys(defaults: defaults, registry: registry)
        var commands = [ShortcutAction]()
        restored.onAction = { commands.append($0) }
        restored.start()
        defer { restored.stop() }
        registry.fire?(.restorePreview)
        XCTAssertEqual(commands, [.restorePreview])
        restored.configureMenuShortcut(item, for: .restorePreview)
        XCTAssertEqual(item.keyEquivalent, "r")
        XCTAssertEqual(item.keyEquivalentModifierMask, [.control, .option])
        restored.clearOptionalShortcut(.restorePreview)
        XCTAssertEqual(registry.installed, before)
        XCTAssertFalse(HotKeys(defaults: defaults, registry: registry).isAssigned(.restorePreview))
        restored.assign(chord, to: .restorePreview)
        restored.reset()
        XCTAssertEqual(registry.installed, before)
        XCTAssertNil(restored.issue)
    }

    @MainActor
    func testScreenTextUpgradeKeepsExistingBindingsAndEscapeIsTemporary() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let existing: [ShortcutAction] = [.area, .window, .screen, .history, .plainText, .allInOne]
        var saved = try Dictionary(uniqueKeysWithValues: existing.map { ($0, try XCTUnwrap($0.standard)) })
        XCTAssertEqual(ShortcutAction.screenText.standard?.label, "⌥⇧T")
        saved[.window] = ShortcutAction.screenText.standard
        defaults.set(try JSONEncoder().encode(saved), forKey: "KitPetch.shortcuts.v1")
        let mock = TestHotKeys()
        let keys = HotKeys(defaults: defaults, registry: mock)
        keys.start()
        var expected = saved
        expected[.video] = ShortcutAction.video.standard
        expected[.scroll] = ShortcutAction.scroll.standard
        XCTAssertEqual(mock.installed, expected)
        XCTAssertEqual(keys.failures, [.screenText])
        keys.assign(try XCTUnwrap(ShortcutAction.window.standard), to: .window)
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
    func testSevenActionProfileKeepsExistingOwnersOfRecordingAndScrollKeys() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let existing: [ShortcutAction] = [.area, .window, .screen, .history, .plainText, .allInOne, .screenText]
        var saved = try Dictionary(uniqueKeysWithValues: existing.map { ($0, try XCTUnwrap($0.standard)) })
        saved[.window] = ShortcutAction.video.standard
        saved[.history] = ShortcutAction.scroll.standard
        defaults.set(try JSONEncoder().encode(saved), forKey: "KitPetch.shortcuts.v1")
        let mock = TestHotKeys()
        let keys = HotKeys(defaults: defaults, registry: mock)
        keys.start()
        XCTAssertEqual(mock.installed, saved)
        XCTAssertEqual(keys.failures, [.video, .scroll])
        XCTAssertEqual(keys.label(.video), "未设置")
        XCTAssertEqual(keys.label(.scroll), "未设置")

        keys.assign(try XCTUnwrap(ShortcutAction.window.standard), to: .window)
        XCTAssertEqual(keys.label(.video), "⌥⇧R")
        XCTAssertEqual(keys.failures, [.scroll])
        keys.assign(try XCTUnwrap(ShortcutAction.history.standard), to: .history)
        XCTAssertEqual(keys.label(.scroll), "⌥⇧L")
        XCTAssertTrue(keys.failures.isEmpty)

        let video = KeyChord(keyCode: 12, flags: [.command, .control])
        let scroll = KeyChord(keyCode: 14, flags: [.command, .control])
        keys.assign(video, to: .video)
        keys.assign(scroll, to: .scroll)
        keys.stop()
        let restored = HotKeys(defaults: defaults, registry: mock)
        restored.start()
        XCTAssertEqual(mock.installed[.video], video)
        XCTAssertEqual(mock.installed[.scroll], scroll)
        restored.stop()
    }

    @MainActor
    func testConflictRollbackPersistenceAndRestore() throws {
        let suite = "KitPetch.Shortcuts.Tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let mock = TestHotKeys()
        let keys = HotKeys(defaults: defaults, registry: mock)
        keys.start()
        XCTAssertEqual(mock.installed.count, ShortcutAction.allCases.compactMap(\.standard).count)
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
        keys.assign(try XCTUnwrap(ShortcutAction.area.standard), to: .history)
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
        mock.reserved.insert(try XCTUnwrap(ShortcutAction.window.standard))
        let keys = HotKeys(defaults: defaults, registry: mock)
        var pressed: [ShortcutAction] = []
        keys.onAction = { pressed.append($0) }
        keys.start()
        XCTAssertNotNil(keys.issue)
        XCTAssertEqual(keys.failures, [.window])
        XCTAssertEqual(mock.installed.count, ShortcutAction.allCases.compactMap(\.standard).count - 1)
        let item = NSMenuItem(title: ShortcutAction.window.title, action: nil, keyEquivalent: "w")
        keys.configureMenuShortcut(item, for: .window)
        XCTAssertTrue(item.isEnabled)
        XCTAssertEqual(item.keyEquivalent, "")
        XCTAssertNotNil(item.toolTip)
        if #available(macOS 14.4, *) { XCTAssertEqual(item.subtitle, "快捷键未启用") }
        XCTAssertEqual(mock.installed.count, ShortcutAction.allCases.compactMap(\.standard).count - 1)
        mock.fire?(.area)
        mock.fire?(.plainText)
        XCTAssertEqual(pressed, [.area, .plainText])
        keys.assign(KeyChord(keyCode: 30, flags: [.option, .command]), to: .window)
        XCTAssertNotNil(keys.feedback) // Non-alphanumeric ANSI key.
        keys.assign(KeyChord(keyCode: 10, flags: [.option]), to: .window)
        XCTAssertNotNil(keys.feedback)
        keys.assign(KeyChord(keyCode: 1, flags: [.option, .command]), to: .window)
        XCTAssertNil(keys.issue)
        XCTAssertEqual(mock.installed.count, ShortcutAction.allCases.compactMap(\.standard).count)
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
        expected[.video] = ShortcutAction.video.standard
        expected[.scroll] = ShortcutAction.scroll.standard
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

        mock.reserved.insert(try XCTUnwrap(ShortcutAction.plainText.standard))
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
            .area: try XCTUnwrap(ShortcutAction.area.standard), .window: try XCTUnwrap(ShortcutAction.window.standard),
            .screen: try XCTUnwrap(ShortcutAction.screen.standard), .history: try XCTUnwrap(ShortcutAction.plainText.standard)
        ]
        defaults.set(try JSONEncoder().encode(previous), forKey: "KitPetch.shortcuts.v1")
        let mock = TestHotKeys()
        let keys = HotKeys(defaults: defaults, registry: mock)
        keys.start()
        var expected = previous
        for action in [ShortcutAction.allInOne, .screenText, .scroll, .video] { expected[action] = action.standard }
        XCTAssertEqual(mock.installed, expected)
        XCTAssertEqual(keys.failures, [.plainText])
        XCTAssertTrue(keys.issue?.contains(ShortcutAction.history.title) == true)
        XCTAssertEqual(keys.label(.plainText), "未设置")
        keys.assign(try XCTUnwrap(ShortcutAction.plainText.standard), to: .plainText)
        XCTAssertNotNil(keys.feedback)
        XCTAssertEqual(mock.installed, expected)
        let reserved = KeyChord(keyCode: 9, flags: [.control, .shift])
        mock.reserved.insert(reserved)
        keys.assign(reserved, to: .plainText)
        XCTAssertNotNil(keys.feedback)
        XCTAssertEqual(mock.installed, expected)
        XCTAssertEqual(keys.failures, [.plainText])
        keys.assign(try XCTUnwrap(ShortcutAction.history.standard), to: .history)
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
        let existing: [ShortcutAction] = [.area, .window, .screen, .history, .plainText]
        var saved = try Dictionary(uniqueKeysWithValues: existing.map { ($0, try XCTUnwrap($0.standard)) })
        saved[.window] = ShortcutAction.allInOne.standard
        defaults.set(try JSONEncoder().encode(saved), forKey: "KitPetch.shortcuts.v1")
        let mock = TestHotKeys()
        let keys = HotKeys(defaults: defaults, registry: mock)
        keys.start()
        var expected = saved
        for action in [ShortcutAction.screenText, .scroll, .video] { expected[action] = action.standard }
        XCTAssertEqual(mock.installed, expected)
        XCTAssertEqual(keys.label(.window), "⌥⇧S")
        XCTAssertEqual(keys.failures, [.allInOne])
        XCTAssertTrue(keys.issue?.contains("窗口截图") == true)
        keys.assign(try XCTUnwrap(ShortcutAction.window.standard), to: .window)
        XCTAssertEqual(mock.installed[.allInOne], ShortcutAction.allInOne.standard)
        XCTAssertNil(keys.issue)
        keys.stop()
    }
}

@MainActor
private final class ShortcutTrackingMenu: NSMenu {
    var cancellations = 0
    override func cancelTrackingWithoutAnimation() { cancellations += 1 }
}

@MainActor
final class ForegroundShortcutTests: XCTestCase {
    private func event(_ chord: KeyChord, in window: NSWindow? = nil, repeatKey: Bool = false) throws -> NSEvent {
        // Use deliberately unrelated characters, as when the input source changes.
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: chord.menuModifiers,
                                      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window?.windowNumber ?? 0,
                                      context: nil, characters: "文", charactersIgnoringModifiers: "文",
                                      isARepeat: repeatKey, keyCode: UInt16(chord.code)))
    }

    func testAreaCountdownHandlesLocalEscapeOnlyDuringSelectionAndUnregisters() async throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let registry = TestHotKeys()
        let keys = HotKeys(defaults: defaults, registry: registry)
        keys.start()
        keys.appActivationChanged(true)
        defer { keys.stop() }
        let plain = KeyChord(keyCode: UInt16(kVK_Escape), flags: [])
        let escape = try event(plain)
        let timer = AreaCountdown()
        defer { timer.finish() }
        var aborts = 0
        XCTAssertFalse(keys.consumeLocal(escape))
        do {
            try await timer.wait(.ten, bind: { keys.setScreenTextCancel($0) }, abort: { aborts += 1 },
                                 update: { _ in }, sleep: { _ in
                XCTAssertFalse(keys.consumeLocal(try self.event(KeyChord(keyCode: UInt16(kVK_Escape), flags: [.option]))))
                XCTAssertFalse(keys.consumeLocal(try self.event(KeyChord(keyCode: 0, flags: []))))
                XCTAssertTrue(keys.consumeLocal(try self.event(plain, repeatKey: true)))
                XCTAssertEqual(aborts, 0)
                XCTAssertTrue(keys.consumeLocal(escape))
            })
            XCTFail("Local Escape must cancel the pending capture")
        } catch is CancellationError {}
        XCTAssertEqual(timer.phase, .finished)
        XCTAssertEqual(aborts, 1)
        XCTAssertNil(registry.escape)
        XCTAssertFalse(keys.consumeLocal(escape))
        XCTAssertThrowsError(try timer.beginCapture())
    }

    func testTenSecondEscapeRejectsLateFinalWakeAndDuplicateCallback() async throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let registry = TestHotKeys()
        let keys = HotKeys(defaults: defaults, registry: registry)
        keys.start()
        keys.appActivationChanged(true)
        defer { keys.stop() }
        let escape = try event(KeyChord(keyCode: UInt16(kVK_Escape), flags: []))
        let timer = AreaCountdown()
        defer { timer.finish() }
        var aborts = 0, remaining = 0
        var queuedEscape: (() -> Void)?
        let realtime = ProcessInfo.processInfo.environment["KITPETCH_DELAY_REALTIME"] == "1"
        let start = ContinuousClock.now
        do {
            try await timer.wait(.ten, bind: { keys.setScreenTextCancel($0) }, abort: { aborts += 1 },
                                 update: { remaining = $0 }, sleep: { deadline in
                if remaining == 1 {
                    queuedEscape = try XCTUnwrap(registry.escape)
                    XCTAssertTrue(keys.consumeLocal(escape))
                    XCTAssertNil(registry.escape)
                }
                // Let the final wake arrive even though Esc already fired.
                // Opt in to wall-clock time without slowing down normal CI.
                if realtime { try await Task.sleep(until: deadline + .milliseconds(20), clock: .continuous) }
                else { await Task.yield() }
            })
            XCTFail("Cancelled countdown reached screenshot handoff")
        } catch is CancellationError {}
        if realtime { XCTAssertGreaterThan(ContinuousClock.now - start, .seconds(10)) }
        try XCTUnwrap(queuedEscape)()
        XCTAssertEqual(timer.phase, .finished)
        XCTAssertEqual(aborts, 1)
        XCTAssertFalse(keys.consumeLocal(escape))
        XCTAssertThrowsError(try timer.beginCapture())
    }

    func testLongTextAndPasteDoNotAccumulateScrollModifiers() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = HotKeys(defaults: defaults, registry: TestHotKeys())
        var calls: [ShortcutAction] = []
        keys.onAction = { calls.append($0) }
        keys.start()
        defer { keys.stop() }
        keys.appActivationChanged(true)

        // Feed AppKit events directly. No system keystrokes, pasteboard access
        // or assumptions about the modifiers emitted by an input tool.
        func key(_ code: Int, _ flags: NSEvent.ModifierFlags, _ text: String) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                          timestamp: 0, windowNumber: 0, context: nil, characters: text,
                                          charactersIgnoringModifiers: text.lowercased(), isARepeat: false,
                                          keyCode: UInt16(code)))
        }
        for row in 1...31 {
            let sequence = [
                try key(kVK_ANSI_L, [.shift], "L"), try key(kVK_ANSI_L, [], "l"),
                try key(kVK_ANSI_L, [.option], "¬"), try key(kVK_ANSI_L, [.shift], "L"),
                try key(0, [], "第\(row)行 Line label"), try key(kVK_Return, [], "\r")
            ]
            for stroke in sequence { XCTAssertFalse(keys.consumeLocal(stroke)) }
        }
        XCTAssertFalse(keys.consumeLocal(try key(kVK_ANSI_V, [.command], "v")))
        XCTAssertFalse(keys.consumeLocal(try key(kVK_ANSI_L, [.option, .shift, .command], "L")))
        XCTAssertFalse(keys.consumeLocal(try key(kVK_ANSI_K, [.option, .shift], "L")))
        XCTAssertTrue(calls.isEmpty)

        let chord = try XCTUnwrap(ShortcutAction.scroll.standard)
        XCTAssertEqual(chord, KeyChord(keyCode: UInt16(kVK_ANSI_L), flags: [.option, .shift]))
        XCTAssertTrue(keys.consumeLocal(try event(chord)))
        XCTAssertTrue(keys.consumeLocal(try event(chord, repeatKey: true)))
        XCTAssertFalse(keys.consumeLocal(try key(kVK_ANSI_L, [.shift], "L")))
        XCTAssertEqual(calls, [.scroll])
    }

    func testScrollRebindingMovesRegistrationAcrossFocusAndMenuChanges() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let registry = TestHotKeys()
        let keys = HotKeys(defaults: defaults, registry: registry)
        var calls: [ShortcutAction] = []
        keys.onAction = { calls.append($0) }
        keys.start()
        defer { keys.stop() }
        let original = try XCTUnwrap(ShortcutAction.scroll.standard)
        let custom = KeyChord(keyCode: UInt16(kVK_ANSI_L), flags: [.control, .command])
        XCTAssertEqual(registry.installed[.scroll], original)
        let background = try XCTUnwrap(registry.fire)
        keys.appActivationChanged(true)
        keys.assign(custom, to: .scroll)
        keys.menuTrackingChanged(true)
        keys.appActivationChanged(false)
        XCTAssertTrue(registry.installed.isEmpty)
        background(.scroll) // A late global delivery during menu tracking is ignored.
        XCTAssertFalse(keys.consumeLocal(try event(original)))
        XCTAssertTrue(keys.consumeLocal(try event(custom)))
        XCTAssertEqual(calls, [.scroll])
        keys.menuTrackingChanged(false)
        XCTAssertEqual(registry.installed[.scroll], custom)
        XCTAssertFalse(registry.installed.values.contains(original))
        registry.fire?(.scroll)
        XCTAssertEqual(calls, [.scroll, .scroll])
    }

    func testAppKitDispatchBeforeFrontWindowConsumesTheCommand() async throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let registry = TestHotKeys()
        registry.reserved.insert(try XCTUnwrap(ShortcutAction.screen.standard))
        let keys = HotKeys(defaults: defaults, registry: registry)
        keys.start()
        defer { keys.stop() }
        keys.appActivationChanged(true)
        XCTAssertTrue(registry.installed.isEmpty)
        let custom = KeyChord(keyCode: 7, flags: [.shift, .option])
        keys.assign(custom, to: .area)
        var calls: [ShortcutAction] = []
        keys.onAction = { calls.append($0) }
        XCTAssertFalse(keys.consumeLocal(try event(XCTUnwrap(ShortcutAction.area.standard))))
        XCTAssertFalse(keys.consumeLocal(try event(XCTUnwrap(ShortcutAction.screen.standard))))
        XCTAssertFalse(keys.consumeLocal(try event(KeyChord(keyCode: 7, flags: [.command]))))
        for view: NSView in [NSSearchField(), NSTextView(), NSView()] {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                                  styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            window.makeFirstResponder(view)
            calls.removeAll()
            NSApp.sendEvent(try event(custom, in: window))
            NSApp.sendEvent(try event(custom, in: window, repeatKey: true))
            NSApp.sendEvent(try event(XCTUnwrap(ShortcutAction.video.standard), in: window))
            NSApp.sendEvent(try event(custom, in: window))
            XCTAssertEqual(calls, [.area, .video, .area])
            window.close()
        }
        let menu = ShortcutTrackingMenu(title: "KitPetch")
        keys.statusMenu(menu, tracking: true)
        keys.appActivationChanged(false)
        XCTAssertTrue(registry.installed.isEmpty)
        keys.statusMenu(menu, tracking: false)
        XCTAssertEqual(registry.installed[.area], custom)
        XCTAssertNil(registry.installed[.screen])
        keys.appActivationChanged(true)
        keys.statusMenu(menu, tracking: true)
        keys.statusMenu(menu, tracking: false)
        XCTAssertTrue(registry.installed.isEmpty)
        keys.appActivationChanged(false)
        XCTAssertEqual(registry.installed[.area], custom)
        keys.stop()
        XCTAssertFalse(keys.consumeLocal(try event(custom)))
    }

    func testMenuDispatchAndReinstallAfterDismissal() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let registry = TestHotKeys()
        let keys = HotKeys(defaults: defaults, registry: registry)
        keys.start()
        defer { keys.stop() }
        let menu = ShortcutTrackingMenu(title: "KitPetch")
        let center = NotificationCenter.default
        var calls: [ShortcutAction] = []
        keys.onAction = { calls.append($0) }
        var cancelled = 0
        XCTAssertTrue(keys.setScreenTextCancel { cancelled += 1 })
        for action in ShortcutAction.allCases where action.standard != nil {
            calls.removeAll()
            keys.statusMenu(menu, tracking: true)
            center.post(name: NSMenu.didBeginTrackingNotification, object: menu)
            XCTAssertTrue(registry.installed.isEmpty)
            let count = menu.cancellations
            XCTAssertFalse(keys.consumeLocal(try event(KeyChord(keyCode: 125, flags: []))))
            XCTAssertEqual(menu.cancellations, count)
            NSApp.postEvent(try event(XCTUnwrap(action.standard)), atStart: true)
            CFRunLoopRunInMode(CFRunLoopMode(RunLoop.Mode.eventTracking.rawValue as CFString), 0.01, false)
            XCTAssertEqual(calls, [action])
            XCTAssertEqual(menu.cancellations, count + 1)
            center.post(name: NSMenu.didEndTrackingNotification, object: menu)
            keys.statusMenu(menu, tracking: false)
            XCTAssertEqual(registry.installed.count, ShortcutAction.allCases.compactMap(\.standard).count)
            registry.fire?(action)
            XCTAssertEqual(calls, [action, action])
        }
        registry.escape?()
        XCTAssertEqual(cancelled, 1)
        keys.statusMenu(menu, tracking: true)
        keys.stop()
        center.post(name: NSMenu.didEndTrackingNotification, object: menu)
        XCTAssertTrue(registry.installed.isEmpty)
    }

    func testCaptureStateDoesNotDropShortcutsOrInterruptVideoForStill() async {
        for action in ShortcutAction.allCases {
            XCTAssertEqual(ShortcutRoute.resolve(action, stillActive: false, session: nil), .invoke)
            if action == .restorePreview || action == .collapsePins || action == .restorePins {
                XCTAssertEqual(ShortcutRoute.resolve(action, stillActive: true, session: nil), .wait)
                for tool in [CaptureTool.scroll, .video] {
                    for phase in [CapturePhase.selecting, .starting, .running, .paused, .saving] {
                        XCTAssertEqual(ShortcutRoute.resolve(action, stillActive: false, session: (tool, phase)), .wait)
                    }
                }
                continue
            }
            if action == .plainText {
                XCTAssertEqual(ShortcutRoute.resolve(action, stillActive: true, session: nil), .invoke)
                XCTAssertEqual(ShortcutRoute.resolve(action, stillActive: false, session: (.video, .saving)), .invoke)
                continue
            }
            XCTAssertEqual(ShortcutRoute.resolve(action, stillActive: true, session: nil), .replaceStill)
            for tool in [CaptureTool.scroll, .video] {
                XCTAssertEqual(ShortcutRoute.resolve(action, stillActive: false, session: (tool, .selecting)), .replaceSelection)
                for phase in [CapturePhase.starting, .saving] {
                    XCTAssertEqual(ShortcutRoute.resolve(action, stillActive: false, session: (tool, phase)), .wait)
                }
            }
        }
        for phase in [CapturePhase.running, .paused] {
            for action in [ShortcutAction.area, .window, .screen, .screenText] {
                XCTAssertEqual(ShortcutRoute.resolve(action, stillActive: false, session: (.video, phase)), .invoke)
                XCTAssertEqual(ShortcutRoute.resolve(action, stillActive: true, session: (.video, phase)), .replaceStill)
            }
            XCTAssertEqual(ShortcutRoute.resolve(.allInOne, stillActive: false, session: (.video, phase)), .finish)
            XCTAssertEqual(ShortcutRoute.resolve(.video, stillActive: false, session: (.video, phase)), .finish)
            XCTAssertEqual(ShortcutRoute.resolve(.video, stillActive: false, session: (.scroll, phase)), .finishAndSwitch)
        }
    }

    func testOverlappingCapturesKeepPreviewsSuspendedUntilBothComplete() async {
        _ = NSApplication.shared
        let app = AppController()
        for stillFirst in [true, false] {
            let session = AdvancedCapture(owner: app, tool: .video)
            app.advancedCapture = session
            app.isCapturing = true
            app.beginStillCapture()
            if stillFirst { app.finishStillCapture() } else { session.requestEnd() }
            XCTAssertTrue(app.isCapturing)
            if stillFirst { session.requestEnd() } else { app.finishStillCapture() }
            XCTAssertFalse(app.isCapturing)
        }
        let panel = PickerPanel(displayFrame: NSRect(x: 0, y: 0, width: 60, height: 60), screen: nil)
        XCTAssertTrue(panel.worksWhenModal)
        panel.close()
    }
}

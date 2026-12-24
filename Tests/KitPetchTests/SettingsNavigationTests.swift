import AppKit
import SwiftUI
import XCTest
@testable import KitPetch

final class SettingsNavigationTests: XCTestCase {
    func testVisibleHeadingsAndRenamedControlsAreSearchable() {
        for section in SettingsSection.allCases {
            XCTAssertTrue(SettingsSection.results(for: section.title).contains(section))
        }
        XCTAssertEqual(SettingsSection.results(for: "截图与录制"), [.screenshot])
        XCTAssertEqual(SettingsSection.results(for: "悬浮预览 出现位置"), [.screenshot])
        XCTAssertEqual(SettingsSection.results(for: "本机存储 上限"), [.clipboard])
        XCTAssertEqual(SettingsSection.results(for: "截图工具栏"), [.general, .hotkeys])
        XCTAssertEqual(SettingsSection.results(for: "All-in-One"), [.general, .hotkeys])
        XCTAssertEqual(SettingsSection.results(for: "菜单栏").first, .menuBar)
        XCTAssertEqual(SettingsSection.results(for: "菜单栏 排序"), [.menuBar])
        XCTAssertEqual(SettingsSection.results(for: "Menu Bar"), [.menuBar])
        for term in ["灵动岛", "文件托盘", "apple music", "音乐控制", "主屏顶部", "屏幕顶部", "刘海", "复制文件名",
                     "播放来源", "播放控制", "系统播放", "跟随系统 播放", "仅 Apple Music", "Now Playing", "自动化", "随机播放", "声音输出"] {
            XCTAssertEqual(SettingsSection.results(for: term), [.island], term)
        }
    }

    func testPlaybackSourceMigrationPreservesDisabledControlsAndUnrelatedPreferences() throws {
        let suite = "Settings.PlaybackSource." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(Preferences.load(defaults).playbackSource, .system)
        var legacy = Preferences()
        legacy.musicControls = false
        legacy.fileTray = true
        legacy.previewSeconds = 125
        legacy.save(defaults)
        let data = try XCTUnwrap(defaults.data(forKey: "preferences.v1"))
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(payload["storedPlaybackSource"])
        for value in [nil, "futurePlayer"] as [String?] {
            payload["storedPlaybackSource"] = value
            defaults.set(try JSONSerialization.data(withJSONObject: payload), forKey: "preferences.v1")
            let loaded = Preferences.load(defaults)
            XCTAssertEqual(loaded.playbackSource, .system)
            XCTAssertFalse(loaded.musicControls)
            XCTAssertTrue(loaded.fileTray)
            XCTAssertEqual(loaded.previewSeconds, 125)
        }
        for source in PlaybackSource.allCases {
            legacy.playbackSource = source
            legacy.save(defaults)
            XCTAssertEqual(Preferences.load(defaults), legacy)
        }
    }

    @MainActor func testSettingsIconsAvailableForEverySection() async {
        for tab in SettingsSection.allCases {
            XCTAssertNotNil(NSImage(systemSymbolName: tab.icon, accessibilityDescription: nil), tab.title)
        }
    }

    @MainActor func testIslandSwitchesPersistIndependentlyInMinimumWindow() async throws {
        _ = NSApplication.shared
        try XCTSkipUnless(NSScreen.screens.isEmpty, "仅验证离屏窗口。")
        let suite = "Settings.Island." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppController(defaults: defaults)
        app.section = .island
        let host = NSHostingView(rootView: SettingsView(controller: app).environment(\.controlActiveState, .key))
        let window = NSWindow(contentRect: .init(origin: .zero, size: SettingsStyle.minimumSize),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        host.sizingOptions = []
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))

        // Address only this test window. AppController never starts the tray or the player.
        func click(fromTop y: CGFloat, fromRight x: CGFloat = 67) async throws {
            host.layoutSubtreeIfNeeded()
            let location = CGPoint(x: host.bounds.width - x, y: host.bounds.height - y)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(60))
        }

        let tray: CGFloat = 244, music: CGFloat = 305
        func selectSource(_ source: PlaybackSource) async throws {
            // Some macOS versions host the segmented picker in AppKit.
            // Use its own action to avoid entering a modal mouse-tracking loop.
            func segments(_ parent: NSView) -> NSSegmentedControl? {
                if let picker = parent as? NSSegmentedControl { return picker }
                for child in parent.subviews {
                    if let picker = segments(child) { return picker }
                }
                return nil
            }
            if let picker = segments(host) {
                let frame = picker.convert(picker.bounds, to: host)
                XCTAssertTrue(host.bounds.contains(frame))
                XCTAssertEqual(picker.isEnabled, app.prefs.musicControls)
                guard picker.isEnabled else { return }
                picker.selectedSegment = try XCTUnwrap(PlaybackSource.allCases.firstIndex(of: source))
                XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
                try await Task.sleep(for: .milliseconds(60))
            } else {
                try await click(fromTop: 364, fromRight: source == .system ? 223 : 105)
            }
        }
        XCTAssertEqual(app.prefs.playbackSource, .system)
        try await selectSource(.appleMusic)
        XCTAssertEqual(Preferences.load(defaults).playbackSource, .appleMusic)
        try await click(fromTop: tray)
        XCTAssertFalse(app.prefs.fileTray)
        XCTAssertTrue(app.prefs.musicControls)
        try await click(fromTop: music)
        XCTAssertFalse(app.prefs.fileTray)
        XCTAssertFalse(app.prefs.musicControls)
        try await selectSource(.system)
        try await click(fromTop: tray)
        let saved = Preferences.load(defaults)
        XCTAssertTrue(saved.fileTray)
        XCTAssertFalse(saved.musicControls)
        XCTAssertEqual(saved.playbackSource, .appleMusic)
        try await click(fromTop: music)
        XCTAssertEqual(app.prefs.playbackSource, .appleMusic)
        try await selectSource(.system)
        XCTAssertEqual(Preferences.load(defaults).playbackSource, .system)
        XCTAssertTrue(app.prefs.musicControls && app.prefs.fileTray)
    }
}

extension SettingsNavigationTests {
    @MainActor func testNativeSettingsToolbarOwnsNavigationAndSearch() throws {
        _ = NSApplication.shared
        let suite = "Settings.Window." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppController(defaults: defaults)
        let window = NSWindow(contentRect: .init(origin: .zero, size: SettingsStyle.minimumSize),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        SettingsTitlebar().install(on: window, controller: app)
        window.setContentSize(SettingsStyle.minimumSize)
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        let toolbar = try XCTUnwrap(window.toolbar)
        XCTAssertEqual(window.toolbarStyle, .preference)
        XCTAssertEqual(window.titleVisibility, .visible)
        XCTAssertFalse(window.styleMask.contains(.fullSizeContentView))
        XCTAssertFalse(toolbar.allowsUserCustomization)
        XCTAssertEqual(toolbar.displayMode, .iconAndLabel)
        let items = toolbar.items.filter { $0.itemIdentifier != .space }
        XCTAssertEqual(items.map(\.label), SettingsSection.allCases.map(\.title))
        XCTAssertEqual(Set(items.map(\.itemIdentifier)).count, SettingsSection.allCases.count)
        XCTAssertEqual(toolbar.visibleItems?.filter { $0.itemIdentifier != .space }.count, SettingsSection.allCases.count)
        XCTAssertEqual(window.title, "通用")
        let accessory = try XCTUnwrap(window.titlebarAccessoryViewControllers.compactMap { $0 as? SettingsTitlebar }.first)
        let search = try XCTUnwrap(accessory.view.subviews.compactMap { $0 as? NSSearchField }.first)
        let frameView = try XCTUnwrap(window.contentView?.superview)
        let systemButtons = try [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].map {
            try XCTUnwrap(window.standardWindowButton($0))
        }
        var previous: NSRect?
        for button in systemButtons {
            let frame = button.convert(button.bounds, to: frameView)
            XCTAssertFalse(frame.intersects(try XCTUnwrap(window.contentView).frame))
            XCTAssertFalse(frame.intersects(search.convert(search.bounds, to: frameView)))
            if let previous { XCTAssertGreaterThan(frame.minX, previous.maxX) }
            previous = frame
        }
        app.section = .hotkeys
        XCTAssertEqual(toolbar.selectedItemIdentifier, SettingsSection.hotkeys.toolbarID)
        XCTAssertEqual(window.title, "快捷键")
        search.stringValue = "存储"
        accessory.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        XCTAssertEqual(app.settingsSearch, "存储")
        search.stringValue = ""
        accessory.searchFieldDidEndSearching(search)
        XCTAssertEqual(app.settingsSearch, "")
        app.settingsSearch = "录制"
        XCTAssertEqual(search.stringValue, "录制")
        let tab = items[1]
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(tab.action), to: tab.target, from: tab))
        XCTAssertEqual(window.title, "截图与录制")
        XCTAssertEqual(app.section, .screenshot)
        XCTAssertEqual(search.stringValue, "")
        let island = items[3]
        XCTAssertEqual(island.itemIdentifier, SettingsSection.island.toolbarID)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(island.action), to: island.target, from: island))
        XCTAssertEqual(app.section, .island)
        XCTAssertEqual(window.title, "灵动岛")
        XCTAssertEqual(toolbar.selectedItemIdentifier, island.itemIdentifier)
        let assistant = try XCTUnwrap(items.first { $0.itemIdentifier == SettingsSection.assistant.toolbarID })
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(assistant.action), to: assistant.target, from: assistant))
        XCTAssertEqual(app.section, .assistant)
        XCTAssertEqual(window.title, "助手")
        XCTAssertEqual(toolbar.selectedItemIdentifier, assistant.itemIdentifier)
        let menuBar = try XCTUnwrap(items.first { $0.itemIdentifier == SettingsSection.menuBar.toolbarID })
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(menuBar.action), to: menuBar.target, from: menuBar))
        XCTAssertEqual(app.section, .menuBar)
        XCTAssertEqual(window.title, menuText("menuBar"))
        XCTAssertEqual(toolbar.selectedItemIdentifier, menuBar.itemIdentifier)
        app.section = .general
        app.settingsSearch = "文件托盘"
        XCTAssertTrue(accessory.control(search, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(app.section, .island)
        XCTAssertEqual(search.stringValue, "")
        XCTAssertEqual(toolbar.selectedItemIdentifier, island.itemIdentifier)
        app.showingSettingsHelp = true
        XCTAssertTrue(items.allSatisfy { !$0.isEnabled })
        XCTAssertFalse(search.isEnabled)
        app.showingSettingsHelp = false
        XCTAssertTrue(search.isEnabled)
        XCTAssertTrue(items.allSatisfy(\.isEnabled))
        for rect in [NSRect(x: -1024, y: 10, width: 1024, height: 648), NSRect(x: 0, y: 0, width: 1400, height: 900)] {
            XCTAssertTrue(rect.contains(SettingsStyle.frame(content: SettingsStyle.defaultSize, in: rect, window: window)))
        }
    }
}

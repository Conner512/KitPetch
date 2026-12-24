import AppKit
import XCTest
import SwiftUI
@testable import KitPetch

/// Optional offscreen inspection for development. No screen capture, no open
/// application windows, and no access to actual clipboard/history content.
final class LayoutTests: XCTestCase {
    @MainActor func testOffscreenViews() async throws {
        guard let dir = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] else {
            throw XCTSkip("Set KITPETCH_LAYOUT_DIR to export the synthetic UI snapshots.")
        }
        let root = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let standard = SettingsStyle.defaultSize
        let app = NSApplication.shared
        app.applicationIconImage = KitPetchBrand.artwork
        app.appearance = NSAppearance(named: .aqua)
        func render<V: View>(_ view: V, _ name: String, _ w: CGFloat, _ h: CGFloat) async throws {
            let host = NSHostingView(rootView: view.environment(\.controlActiveState, .key))
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: w, height: h),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            if name.hasPrefix("Editor") { window.integrateContentWithTitlebar() }
            host.sizingOptions = []
            window.contentView = host
            let pane = view as? SettingsView
            if let pane {
                SettingsTitlebar().install(on: window, controller: pane.controller)
            }
            window.setContentSize(.init(width: w, height: h))
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
            host.layoutSubtreeIfNeeded()
            // A content-only snapshot cannot verify native titlebar controls.
            let surface = pane == nil ? host : try XCTUnwrap(host.superview)
            surface.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(surface.bitmapImageRepForCachingDisplay(in: surface.bounds))
            surface.cacheDisplay(in: surface.bounds, to: bitmap)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(data.count, 5000)
            try data.write(to: root.appendingPathComponent(name + ".png"))
            window.close()
        }
        try await render(WelcomeView(start: { _, _ in }), "Welcome", WelcomeView.preferredSize.width, WelcomeView.preferredSize.height)
        let database = root.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: database) }
        let time = Date()
        var copyTime = time.addingTimeInterval(-30 * 60)
        let store = HistoryStore(directory: database, days: Preferences.defaultRetentionDays, now: { copyTime })
        let name = "KitPetchTests.Layout." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var fixture = Preferences()
        fixture.completeOnboarding(history: true)
        fixture.save(defaults)
        let controller = AppController(defaults: defaults, store: store,
                                       updates: AppUpdates(defaults: defaults, installedBuild: 50))
        for tab in [SettingsSection.screenshot, .hotkeys, .updates, .general, .clipboard, .island, .menuBar] {
            controller.section = tab
            try await render(SettingsView(controller: controller, readClipboardNote: { _ in nil }), tab.rawValue, standard.width, standard.height)
        }
        controller.section = .updates
        controller.updates.setAutomatic(false)
        controller.updates.setBetaEnabled(true)
        XCTAssertTrue(controller.updates.betaEnabled)
        XCTAssertFalse(controller.updates.automatic)
        try await render(SettingsView(controller: controller), "UpdateBetaManual", SettingsStyle.minimumSize.width,
                         SettingsStyle.minimumSize.height)
        controller.updates.setAutomatic(true)
        controller.updates.setSchedule(UpdateSchedule(frequency: .weekly, minuteOfDay: 18 * 60 + 30, weekday: 5))
        try await render(SettingsView(controller: controller), "UpdateWeekly", SettingsStyle.minimumSize.width,
                         SettingsStyle.minimumSize.height)
        controller.updates.found(build: "51", version: "0.7.4 Beta 3")
        try await render(SettingsView(controller: controller), "UpdatePending", SettingsStyle.minimumSize.width,
                         SettingsStyle.minimumSize.height)
        controller.updates.skipped(build: "51")
        controller.updates.setBetaEnabled(false)
        controller.section = .island
        try await render(SettingsView(controller: controller), "IslandMinimum", SettingsStyle.minimumSize.width, SettingsStyle.minimumSize.height)
        controller.prefs.playbackSource = .appleMusic
        try await render(SettingsView(controller: controller), "IslandAppleMusic", SettingsStyle.minimumSize.width, SettingsStyle.minimumSize.height)
        controller.prefs.playbackSource = .system
        controller.section = .general
        let generalPage = SettingsView(controller: controller, readClipboardNote: { _ in nil })
        controller.settingsSearch = "屏幕"
        try await render(generalPage, "SettingsSearch", standard.width, standard.height)
        controller.settingsSearch = ""
        controller.showingSettingsHelp = true
        try await render(generalPage, "SettingsHelp", standard.width, standard.height)
        try await render(generalPage, "HelpMinimum", SettingsStyle.minimumSize.width, SettingsStyle.minimumSize.height)
        controller.showingSettingsHelp = false
        try await render(SettingsHelp(keys: controller.keys, dismiss: {}, tips: true), "HelpTips", 755, 460)
        let feedback = VStack(spacing: 12) {
            FeedbackBar(text: "已复制截图", warning: false, reveal: nil)
            FeedbackBar(text: "已复制，请按 ⌘V 粘贴", warning: true, reveal: nil)
            FeedbackBar(text: "录制已保存", warning: false, reveal: {})
        }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity).background(KP.canvas)
        try await render(feedback, "Feedback", 500, 260)
        try await render(StorageLimitEditor(current: 512, finish: { _ in }).background(KP.background), "StorageLimit", 324, 178)
        controller.section = .privacy
        let granted = PermissionStatus(screen: true, accessibility: true, postEvents: true)
        let privacy = SettingsView(controller: controller, readPermissions: { granted }, readClipboardNote: { _ in nil })
        try await render(privacy, "Privacy", standard.width, standard.height)
        #if compiler(>=6.1)
        if #available(macOS 15.4, *) {
            let restricted = SettingsView(controller: controller, readPermissions: { granted },
                                           readClipboardNote: { _ in NSPasteboard.kitPetchAccessNote(for: .ask) })
            try await render(restricted, "PrivacyAsk", standard.width, standard.height)
        }
        #endif
        let savedIDs = controller.prefs.excluded
        // Build the empty list with separate preferences so the test never
        // starts the pasteboard monitor on the primary controller.
        let emptyDefaults = try XCTUnwrap(UserDefaults(suiteName: name + ".empty"))
        defer { emptyDefaults.removePersistentDomain(forName: name + ".empty") }
        var emptyPrefs = fixture
        emptyPrefs.excluded = []
        emptyPrefs.history = false
        emptyPrefs.save(emptyDefaults)
        let emptyController = AppController(defaults: emptyDefaults, store: store)
        emptyController.section = .privacy
        try await render(SettingsView(controller: emptyController, readPermissions: { granted },
                                      readClipboardNote: { _ in XCTFail("History disabled"); return nil }),
                         "PrivacyEmpty", standard.width, standard.height)
        XCTAssertEqual(controller.prefs.excluded, savedIDs)
        try await render(SettingsView(controller: controller, showPermissionHelp: true,
                                      readPermissions: { PermissionStatus() }, readClipboardNote: { _ in nil }),
                         "Recovery", 755, 855)
        try await render(privacy, "PrivacyMinimum", SettingsStyle.minimumSize.width, SettingsStyle.minimumSize.height)
        let sample = DesignFixture.note()
        let schedule = DesignFixture.schedule()
        let settingsPNG = try XCTUnwrap(schedule.outputPNG())
        let disabled = HistoryPanelView(store: store, targetName: nil, paused: false, enabled: false,
                                        perform: { _, _ in })
        try await render(disabled, "HistoryOff", 820, HistoryPanelView.idealHeight)
        let thumbnail = CapturePreviewLayout.size
        let card = CaptureCard(image: sample, copyStatus: .disabled,
                               hovered: true, action: { _ in }, dismiss: {})
        try await render(card, "CopiedWithHistoryOff", thumbnail.width, thumbnail.height)
        let preview = CaptureCard(image: sample, copyStatus: .recorded, action: { _ in }, dismiss: {})
        try await render(preview, "CapturePreview", thumbnail.width, thumbnail.height)
        try await render(CaptureCard(image: sample, copyStatus: .recorded, hovered: true, stackCount: 3,
                                     canCompare: true, showCodes: {}, action: { _ in }, dismiss: {}),
                         "PreviewCode", thumbnail.width, thumbnail.height)
        let hover = CaptureCard(image: sample, copyStatus: .recorded, hovered: true, action: { _ in }, dismiss: {})
        try await render(hover, "CaptureHover", thumbnail.width, thumbnail.height)
        try await render(CaptureCard(image: sample, copyStatus: nil, copyFailed: true, hovered: true,
                                     action: { _ in }, dismiss: {}), "CaptureFailed", thumbnail.width, thumbnail.height)
        try await render(CaptureCard(image: sample, copyStatus: nil, hovered: true,
                                     action: { _ in }, dismiss: {}), "CapturePending", thumbnail.width, thumbnail.height)
        store.add(.text("上周的交付备忘"), source: "来源未知")
        copyTime = time.addingTimeInterval(-20 * 60)
        store.add(.text("交付资料\n\n配置备份、测试记录、使用说明"), source: "文本编辑")
        copyTime = time.addingTimeInterval(-10 * 60)
        store.add(.text("https://example.com/docs"), source: "Safari")
        copyTime = time.addingTimeInterval(-5 * 60)
        store.add(.image(try XCTUnwrap(sample.outputPNG())), source: "预览")
        copyTime = time.addingTimeInterval(-2 * 60)
        store.add(.text("会议时间\n\n周一上午 10:00\n会议室 A"), source: "备忘录")
        let textHistory = HistoryPanelView(store: store, targetName: "备忘录", paused: false, enabled: true,
                                           plainTextKey: controller.keys.label(.plainText), perform: { _, _ in })
        try await render(textHistory, "HistoryText", 1024, HistoryPanelView.idealHeight)
        let copyHistory = HistoryPanelView(store: store, targetName: nil, paused: false, enabled: true,
                                           destination: .clipboard, perform: { _, _ in })
        try await render(copyHistory, "HistoryCopy", 820, HistoryPanelView.idealHeight)
        copyTime = time
        store.add(.image(settingsPNG), source: "KitPetch")
        let view = HistoryPanelView(store: store, targetName: "备忘录", paused: false, enabled: true,
                                    perform: { _, _ in })
        try await render(view, "History", 900, HistoryPanelView.idealHeight)
        try await render(view, "HistoryCompact", 560, HistoryPanelView.idealHeight)
        try await render(view, "HistoryShortDock", 250, HistoryPanelView.idealHeight)
        try await render(view, "HistoryMinimum", 220, HistoryPanelView.idealHeight)
        controller.section = .clipboard
        let clipboardPage = SettingsView(controller: controller, readClipboardNote: { _ in nil })
        try await render(clipboardPage, "Clipboard", standard.width, standard.height)
        controller.prefs.pasteDestination = .clipboard
        controller.changeRetention(days: 0)
        try await render(clipboardPage, "ClipboardCompact", SettingsStyle.minimumSize.width, SettingsStyle.minimumSize.height)
        XCTAssertTrue(controller.changeStorageLimit(mb: 2048))
        try await render(clipboardPage, "ClipboardCustom", standard.width, standard.height)
        controller.section = .privacy
        // Render the same edited pixels in the editor and in the returned
        // floating card. The synthetic note contains no private clipboard data.
        var example = EditorDocument(image: sample)
        example.put(.init(kind: .blur, a: .init(x: 62, y: 217), b: .init(x: 221, y: 264), ink: .blue, weight: 13))
        example.put(.init(kind: .rect, a: .init(x: 53, y: 136), b: .init(x: 220, y: 193), ink: .blue, weight: 5))
        example.put(.init(kind: .arrow, a: .init(x: 435, y: 165), b: .init(x: 244, y: 165), ink: .blue, weight: 6))
        example.put(.init(kind: .number(1), a: .init(x: 470, y: 165), b: .zero, ink: .blue, weight: 48))
        let edited = try XCTUnwrap(example.flattened())
        try await render(EditorProof(original: sample, edited: edited), "MaskAndPreview", 926, 414)
        let after = CaptureCard(image: edited, copyStatus: .recorded, action: { _ in }, dismiss: {})
        try await render(after, "CaptureEdited", thumbnail.width, thumbnail.height)
        let annotated = ImageEditorView(image: try XCTUnwrap(NSImage(data: try XCTUnwrap(edited.outputPNG()))),
                                        output: { _, _ in false }, cancel: {}, copyOnly: { _ in true })
        try await render(annotated.ignoresSafeArea(.container, edges: .top), "EditorResult", 1060, 650)
        let editor = ImageEditorView(image: try XCTUnwrap(NSImage(data: settingsPNG)),
                                     output: { _, _ in false }, cancel: {}, copyOnly: { _ in true })
        try await render(editor.ignoresSafeArea(.container, edges: .top), "Editor", 1060, 720)
        try await render(editor.ignoresSafeArea(.container, edges: .top), "EditorCompact", 760, 440)
        let fileDB = root.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: fileDB) }
        var stamp = time.addingTimeInterval(-9 * 60)
        let references = HistoryStore(directory: fileDB, days: 30, now: { stamp })
        // Synthetic paths only. Rendering must be independent of whether a
        // destination volume or a particular document is presently accessible.
        let base = URL(fileURLWithPath: "/项目资料/交付文档", isDirectory: true)
        let group = ["项目说明.pdf", "交付清单.xlsx", "拓扑图.png", "配置备份.zip"].map {
            base.appendingPathComponent($0, isDirectory: false)
        }
        for files in [[group[3]], [group[1]], [base], [group[0]], group] {
            XCTAssertNotNil(references.add(.files(files), source: "Finder"))
            stamp = stamp.addingTimeInterval(120)
        }
        let fileHistory = HistoryPanelView(store: references, targetName: "访达", paused: false,
                                           enabled: true, filter: .file, perform: { _, _ in })
        try await render(fileHistory, "HistoryFiles", 948, HistoryPanelView.idealHeight)
        try await render(fileHistory, "HistoryFilesCompact", 220, HistoryPanelView.idealHeight)
        try await render(FileSelectionPreview(urls: group, reveal: { _ in }), "FileSelection", 548, 305)
        app.appearance = NSAppearance(named: .darkAqua)
        try await render(fileHistory, "HistoryFilesDark", 948, HistoryPanelView.idealHeight)
        try await render(hover, "CaptureDark", thumbnail.width, thumbnail.height)
        try await render(WelcomeView(start: { _, _ in }), "WelcomeDark", WelcomeView.preferredSize.width, WelcomeView.preferredSize.height)
        controller.section = .general
        try await render(generalPage, "GeneralDark", standard.width, standard.height)
        controller.section = .menuBar
        try await render(SettingsView(controller: controller), "MenuBarDark", SettingsStyle.minimumSize.width, standard.height)
        controller.section = .island
        try await render(SettingsView(controller: controller), "IslandDark", standard.width, standard.height)
        controller.section = .privacy
        try await render(privacy, "PrivacyDark", standard.width, standard.height)
        controller.section = .clipboard
        try await render(clipboardPage, "ClipboardDark", standard.width, standard.height)
        controller.section = .screenshot
        try await render(SettingsView(controller: controller), "Dark", standard.width, standard.height)
        try await render(view, "HistoryDark", 900, HistoryPanelView.idealHeight)
        app.appearance = NSAppearance(named: .accessibilityHighContrastAqua)
        controller.section = .clipboard
        try await render(clipboardPage, "ClipboardContrast", standard.width, standard.height)
        try await render(view, "HistoryContrast", 1440, HistoryPanelView.idealHeight)
        try await render(preview, "CaptureContrast", thumbnail.width, thumbnail.height)
        app.appearance = NSAppearance(named: .aqua)
    }
}

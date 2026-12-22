import AppKit
import XCTest
@testable import KitPetch

final class AssistantDesktopTests: XCTestCase {
    private let primary = CGRect(x: 0, y: 32, width: 1440, height: 840)
    private let secondary = CGRect(x: -1920, y: -200, width: 1920, height: 1060)

    func testOneLauncherFollowsDisplayAcrossRearrangeAndDisconnect() throws {
        let screens = [("primary", primary), ("left", secondary)]
        XCTAssertNil(AssistantPosition.resolve(nil, displays: []))
        let (name, _, initial) = try XCTUnwrap(AssistantPosition.resolve(nil, displays: screens))
        XCTAssertEqual(name, "primary")
        XCTAssertEqual(initial.dockedEdge, .right)
        XCTAssertLessThan(initial.center.y, primary.midY)
        for point in [secondary.center, CGPoint(x: secondary.minX, y: secondary.midY)] {
            let drop = FanPlacement(drop: point, in: secondary)
            let saved = AssistantPosition(display: "left", placement: drop, frame: secondary)
            let decoded = try JSONDecoder().decode(AssistantPosition.self, from: JSONEncoder().encode(saved))
            let moved = secondary.offsetBy(dx: 3360, dy: 200)
            let (id, _, placed) = try XCTUnwrap(AssistantPosition.resolve(decoded, displays: [
                ("primary", primary), ("left", moved)
            ]))
            XCTAssertEqual(id, "left")
            XCTAssertEqual(placed.center, drop.center + CGPoint(x: 3360, y: 200))
            let (fallback, _, restored) = try XCTUnwrap(AssistantPosition.resolve(decoded, displays: [screens[0]]))
            XCTAssertEqual(fallback, "primary")
            XCTAssertTrue(primary.contains(restored.center))
            XCTAssertEqual(restored.dockedEdge, drop.dockedEdge)
        }
    }

    func testTrayIsSeparateFromEveryHoverTargetIncludingCorners() {
        for f in [primary, secondary, CGRect(x: 0, y: 0, width: 1024, height: 520)] {
            for x in [f.minX, f.midX, f.maxX] {
                for y in [f.minY, f.midY, f.maxY] {
                    let p = FanPlacement(drop: CGPoint(x: x, y: y), in: f)
                    let menu = p.layout.bounds.offsetBy(dx: p.center.x, dy: p.center.y)
                    let size = CGSize(width: 330, height: 82)
                    let tray = AssistantPosition.tray(size: size, beside: menu, in: f)
                    XCTAssertTrue(f.contains(tray))
                    XCTAssertEqual(tray.size, size)
                    XCTAssertFalse(menu.intersects(tray))
                }
            }
        }
    }

    @MainActor func testLauncherCaptureExclusionAndNestedFinish() async throws {
        _ = NSApplication.shared
        let suite = "KitPetch.AssistantTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppController(defaults: defaults, panels: ImagePanels(availableScreens: { [] }))
        app.startAssistant()
        let desktop = try XCTUnwrap(app.assistant)
        defer { desktop.hide() }
        app.startAssistant()
        XCTAssertTrue(app.assistant === desktop)
        desktop.reposition(on: [("test", primary)])
        let center = try XCTUnwrap(desktop.anchor)
        desktop.open()
        XCTAssertNotNil(desktop.fan)
        XCTAssertEqual(desktop.anchor, center)
        app.beginStillCapture()
        XCTAssertNil(desktop.fan)
        XCTAssertNil(desktop.anchor)
        XCTAssertFalse(desktop.shouldShow)
        var visibility = app.captureVisibility
        XCTAssertEqual(visibility.assistantWindows, desktop.windowIDs)
        visibility.assistantWindows.insert(42)
        XCTAssertThrowsError(try visibility.checkWindow(42))
        XCTAssertNoThrow(try visibility.checkWindow(43))
        app.finishStillCapture()
        XCTAssertTrue(desktop.shouldShow)
        XCTAssertNil(desktop.fan)

        app.isCapturing = true
        app.panels.suspendForCapture()
        let recording = AdvancedCapture(owner: app, tool: .video)
        app.advancedCapture = recording
        app.beginStillCapture()
        app.finishStillCapture()
        XCTAssertFalse(desktop.shouldShow)
        app.prefs.assistant.enabled = false
        app.prefs.assistant.enabled = true
        XCTAssertFalse(desktop.shouldShow)
        recording.requestEnd()
        XCTAssertTrue(desktop.shouldShow)
        XCTAssertNil(desktop.fan)
        app.prefs.assistant.enabled = false
        app.beginStillCapture()
        app.finishStillCapture()
        XCTAssertFalse(desktop.shouldShow)
        XCTAssertNil(desktop.anchor)
    }

    @MainActor func testRealFanHandoffAndRememberedLevelAfterRemovalAndRecreation() async throws {
        _ = NSApplication.shared
        let suite = "KitPetch.AssistantTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let desktop = AssistantDesktop(defaults: defaults, panels: ImagePanels(availableScreens: { [] }))
        defer { desktop.hide() }
        var prefs = AssistantPreferences(pages: [[.more], [.area, .window, .palette, .clipboard]])
        desktop.configure(prefs, capturing: false)
        desktop.reposition(on: [("test", primary)])
        var invoked = [ShortcutAction]()
        desktop.onShortcut = { [weak desktop] command in
            XCTAssertNil(desktop?.fan)
            XCTAssertNil(desktop?.anchor)
            invoked.append(command)
        }
        func settle() { desktop.fan?.tick(ProcessInfo.processInfo.systemUptime + 1) }
        desktop.open()
        settle()
        desktop.fan?.activate(0)
        settle()
        XCTAssertEqual(desktop.fan?.level, 1)
        desktop.fan?.dismiss()
        settle()
        XCTAssertTrue(invoked.isEmpty)
        let shortcuts: [ShortcutAction] = [.area, .window, .allInOne, .history]
        for (index, shortcut) in shortcuts.enumerated() {
            desktop.open()
            settle()
            XCTAssertEqual(desktop.fan?.level, 1)
            desktop.fan?.activate(index)
            XCTAssertEqual(invoked.count, index)
            settle()
            XCTAssertEqual(invoked.last, shortcut)
            XCTAssertNotNil(desktop.anchor)
        }
        XCTAssertEqual(invoked, shortcuts)
        prefs.remember = false
        desktop.configure(prefs, capturing: false)
        XCTAssertEqual(desktop.openingLevel, 0)
        prefs.remember = true
        prefs.pages = [[.screen]]
        desktop.configure(prefs, capturing: false)
        prefs.add(.more, at: 0)
        desktop.configure(prefs, capturing: false)
        XCTAssertEqual(desktop.openingLevel, 0)
    }

    @MainActor func testDisabledLauncherStillHasIndividualRestoreOnStatusMenu() async throws {
        _ = NSApplication.shared
        let suite = "KitPetch.AssistantTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var prefs = Preferences()
        prefs.completeOnboarding(history: false)
        prefs.assistant.enabled = false
        prefs.save(defaults)
        let panels = ImagePanels(availableScreens: { [] })
        let app = AppController(defaults: defaults, panels: panels)
        app.startAssistant()
        defer { panels.closePins() }
        XCTAssertNil(app.assistant?.anchor)
        let menu = NSMenu()
        app.menuNeedsUpdate(menu)
        XCTAssertNil(menu.item(withTitle: "已收起的贴图"))
        for _ in 0..<2 { panels.collapsePin(panels.pin(DesignFixture.note(), id: nil)) }
        app.menuNeedsUpdate(menu)
        let submenu = try XCTUnwrap(menu.item(withTitle: "已收起的贴图")?.submenu)
        XCTAssertEqual(submenu.items.count, 2)
        submenu.performActionForItem(at: 1)
        app.menuNeedsUpdate(menu)
        XCTAssertEqual(menu.item(withTitle: "已收起的贴图")?.submenu?.items.count, 1)
        panels.closePins()
        app.menuNeedsUpdate(menu)
        XCTAssertNil(menu.item(withTitle: "已收起的贴图"))
    }
}

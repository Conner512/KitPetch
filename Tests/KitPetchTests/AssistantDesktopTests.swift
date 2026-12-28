import AppKit
import SwiftUI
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

    @MainActor func testUnavailableDisplayTemporarilyFallsBackWithoutLosingSavedDrop() throws {
        _ = NSApplication.shared
        let suite = "KitPetch.AssistantTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let desktop = AssistantDesktop(defaults: defaults, panels: ImagePanels(availableScreens: { [] }))
        defer { desktop.hide() }
        desktop.configure(AssistantPreferences(scale: 0.8), capturing: false)
        let placement = FanPlacement(drop: CGPoint(x: -480, y: 701), in: secondary, scale: 0.8)
        let saved = AssistantPosition(display: "left", placement: placement, frame: secondary)
        let data = try JSONEncoder().encode(saved)
        defaults.set(data, forKey: AssistantPosition.key)
        desktop.reposition(on: [("primary", primary), ("left", secondary)])
        XCTAssertEqual(desktop.anchor, placement.center)

        // A screen may remain in the list without a usable frame. Do not
        // hide the launcher or replace the user's saved external display.
        desktop.reposition(on: [("primary", primary), ("left", .zero)])
        XCTAssertEqual(desktop.anchor, CGPoint(x: 1080, y: 746))
        XCTAssertEqual(defaults.data(forKey: AssistantPosition.key), data)
        desktop.reposition(on: [])
        XCTAssertNil(desktop.anchor)
        desktop.reposition(on: [("primary", primary)])
        XCTAssertEqual(desktop.anchor, CGPoint(x: 1080, y: 746))
        XCTAssertEqual(defaults.data(forKey: AssistantPosition.key), data)

        // Restore on the same monitor at a new logical resolution and origin.
        let moved = CGRect(x: 1440, y: 24, width: 2560, height: 1360)
        desktop.reposition(on: [("primary", primary), ("left", moved)])
        XCTAssertEqual(desktop.anchor, CGPoint(x: 3360, y: 1180))
        XCTAssertEqual(defaults.data(forKey: AssistantPosition.key), data)
        let fallback = AssistantPosition.resolve(nil, displays: [("empty", .zero), ("primary", primary)])
        XCTAssertEqual(fallback?.0, "primary")
        XCTAssertNil(AssistantPosition.resolve(saved, displays: [("empty", .zero), ("left", .zero)]))
    }

    @MainActor func testScaledLauncherAcrossSettingsCaptureAndSpaceNotifications() throws {
        _ = NSApplication.shared
        let suite = "KitPetch.AssistantTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppController(defaults: defaults, panels: ImagePanels(availableScreens: { [] }))
        app.prefs.assistant.scale = 0.8
        app.startAssistant()
        let desktop = try XCTUnwrap(app.assistant)
        defer { desktop.hide() }
        let screens = [("primary", primary), ("left", secondary)]
        let notifications = NSWorkspace.shared.notificationCenter
        desktop.reposition(on: screens)
        let anchor = try XCTUnwrap(desktop.anchor)
        XCTAssertEqual(anchor.x, primary.maxX - 24)
        desktop.open()
        let menu = try XCTUnwrap(desktop.fan)
        XCTAssertEqual(menu.scale, 0.8)
        XCTAssertTrue(menu.window?.collectionBehavior.contains([.canJoinAllSpaces, .fullScreenAuxiliary]) == true)
        notifications.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        XCTAssertNil(desktop.fan)
        XCTAssertEqual(desktop.anchor, anchor)

        app.prefs.assistant.enabled = false
        desktop.reposition(on: screens)
        XCTAssertNil(desktop.anchor)
        app.prefs.assistant.enabled = true
        desktop.reposition(on: screens)
        XCTAssertEqual(desktop.anchor, anchor)
        desktop.open()
        app.beginStillCapture()
        notifications.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        app.prefs.assistant.scale = 1.5
        desktop.reposition(on: screens)
        XCTAssertNil(desktop.fan)
        XCTAssertNil(desktop.anchor)
        app.finishStillCapture()
        desktop.reposition(on: screens)
        XCTAssertEqual(desktop.anchor?.x, primary.maxX - 45)
        app.prefs.assistant.scale = 0.8
        desktop.reposition(on: screens)
        XCTAssertEqual(desktop.anchor, anchor)
        XCTAssertEqual(app.panels.assistantAnchor?(), anchor)
    }

    @MainActor func testDotAppearanceIsIndependentOfMenuAndApp() async throws {
        _ = NSApplication.shared
        let suite = "KitPetch.AssistantTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let previous = NSApp.appearance
        defer {
            NSApp.appearance = previous
            defaults.removePersistentDomain(forName: suite)
        }
        // Simulate a light system with a dark KitPetch without changing macOS.
        NSApp.appearance = Appearance.dark.value
        defaults.set("Light", forKey: "AppleInterfaceStyle")
        let notifications = NotificationCenter()
        let desk = AssistantDesktop(defaults: defaults, panels: ImagePanels(availableScreens: { [] }),
                                    themeNotifications: notifications)
        defer { desk.hide() }
        var prefs = AssistantPreferences(scale: 0.8)
        desk.configure(prefs, capturing: false)
        desk.reposition(on: [("primary", primary)])
        let dot = try XCTUnwrap(NSApp.windows.first { $0.isVisible && $0.title == "KitPetch 助手圆点" })
        let frame = dot.frame
        func check(_ name: NSAppearance.Name) {
            XCTAssertEqual(dot.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), name)
            let layers = dot.contentView?.subviews ?? []
            XCTAssertTrue(layers.contains { $0 is NativeLiquid })
            XCTAssertTrue(layers.allSatisfy { $0.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == name })
            XCTAssertEqual(dot.frame, frame)
            XCTAssertEqual(NSApp.appearance?.name, .darkAqua)
        }
        check(.aqua)
        prefs.dotAppearance = .dark
        desk.configure(prefs, capturing: false)
        check(.darkAqua)
        desk.open()
        let fan = try XCTUnwrap(desk.fan)
        prefs.dotAppearance = .light
        desk.configure(prefs, capturing: false)
        XCTAssertTrue(desk.fan === fan)
        XCTAssertEqual(fan.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), .darkAqua)
        fan.dismiss()
        fan.tick(ProcessInfo.processInfo.systemUptime + 1)
        XCTAssertTrue(dot.isVisible)
        check(.aqua)
        defaults.set("Dark", forKey: "AppleInterfaceStyle")
        func notifyChange() async {
            notifications.post(name: .init("AppleInterfaceThemeChangedNotification"), object: nil)
            // Drain the scheduled delivery on the same run loop as the observer.
            await withCheckedContinuation { continuation in
                RunLoop.main.perform { continuation.resume() }
            }
        }
        await notifyChange()
        check(.aqua)
        prefs.dotAppearance = .system
        desk.configure(prefs, capturing: false)
        check(.darkAqua)
        defaults.set("Light", forKey: "AppleInterfaceStyle")
        await notifyChange()
        check(.aqua)
        desk.configure(prefs, capturing: true)
        prefs.dotAppearance = .dark
        desk.configure(prefs, capturing: true)
        XCTAssertNil(desk.anchor)
        XCTAssertFalse(dot.isVisible)
        desk.configure(prefs, capturing: false)
        desk.reposition(on: [("primary", primary)])
        XCTAssertTrue(dot.isVisible)
        check(.darkAqua)
    }

    @MainActor func testWindowServerHitsScaledDotAndRestoresPinAfterReversal() async throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.screens.first(where: { !$0.visibleFrame.isEmpty }) else {
            throw XCTSkip("需要连接显示器的桌面会话。")
        }
        let suite = "KitPetch.AssistantTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let panels = ImagePanels(availableScreens: { [screen] })
        let desktop = AssistantDesktop(defaults: defaults, panels: panels)
        defer { desktop.hide(); panels.closePins() }
        desktop.configure(AssistantPreferences(scale: 0.8), capturing: false)
        let dot = try XCTUnwrap(NSApp.windows.first { $0.isVisible && $0.title == "KitPetch 助手圆点" })
        try XCTSkipUnless(dot.windowNumber > 0, "需要 WindowServer 窗口编号。")
        let center = try XCTUnwrap(desktop.anchor)
        dot.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(dot.frame.width, 42)
        XCTAssertTrue(dot.isOnActiveSpace)
        XCTAssertEqual(NSWindow.windowNumber(at: center, belowWindowWithWindowNumber: 0), dot.windowNumber)

        // Supply the menu position without installing an item in the user's menu bar.
        let menu = CGPoint(x: screen.visibleFrame.midX, y: screen.visibleFrame.maxY)
        panels.statusItemAnchor = { menu }
        let existing = Set(NSApp.windows)
        let token = panels.pin(DesignFixture.note(), id: nil)
        let pin = try XCTUnwrap(NSApp.windows.first { !existing.contains($0) && $0.isVisible && $0 is NSPanel })
        let original = pin.frame
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        func flight() -> AssistantPinFlight? {
            NSApp.windows.compactMap { $0 as? AssistantPinFlight }.first(where: \.isVisible)
        }
        func waitFor(_ condition: () -> Bool) async throws {
            for _ in 0..<100 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(condition())
        }
        for enabled in [true, false] {
            if !enabled { desktop.configure(AssistantPreferences(enabled: false), capturing: false) }
            panels.collapsePin(token)
            XCTAssertFalse(pin.isVisible)
            let target = enabled ? center : menu
            var progress: CGFloat = 1
            if !reduced {
                let outbound = try XCTUnwrap(flight())
                XCTAssertEqual(outbound.destination, target)
                XCTAssertEqual(outbound.targetsMenu, !enabled)
                // Interrupt a real display-link frame en route to the dot.
                // Let the menu flight finish before restoring from the icon.
                try await waitFor { enabled ? outbound.progress > 0.25 : !outbound.isVisible }
                progress = outbound.progress
                if enabled { XCTAssertLessThan(progress, 0.99) }
            }
            panels.restoreAllPins()
            if !reduced {
                let inbound = try XCTUnwrap(flight())
                XCTAssertTrue(inbound.restoring)
                XCTAssertEqual(inbound.destination, target)
                XCTAssertEqual(inbound.progress, progress, accuracy: 0.001)
                try await waitFor { flight() == nil }
            }
            XCTAssertNil(flight())
            XCTAssertEqual(pin.frame, original)
            XCTAssertTrue(pin.isVisible && !pin.ignoresMouseEvents)
            XCTAssertEqual(pin.alphaValue, 1)
        }
    }

    func testScaleChangesKeepDockingAndConstrainMenuAndThumbnails() throws {
        let small = CGRect(x: 0, y: 0, width: 1024, height: 520)
        for f in [primary, secondary, small] {
            for x in [f.minX, f.midX, f.maxX] {
                for y in [f.minY, f.midY, f.maxY] {
                    let p = FanPlacement(drop: CGPoint(x: x, y: y), in: f, scale: 1.5)
                    let saved = AssistantPosition(display: "test", placement: p, frame: f)
                    for scale: CGFloat in [2.0 / 3, 1, 1.5] {
                        let (_, _, current) = try XCTUnwrap(AssistantPosition.resolve(
                            saved, displays: [("test", f)], scale: scale))
                        XCTAssertEqual(p.dockedEdge, current.dockedEdge)
                        XCTAssertTrue(f.contains(current.menuBounds))
                        let size = CGSize(width: 322 * scale, height: 82 * scale)
                        let tray = AssistantPosition.tray(size: size, beside: current.menuBounds, in: f, scale: scale)
                        XCTAssertFalse(tray.isEmpty)
                        XCTAssertTrue(f.contains(tray))
                        XCTAssertFalse(current.menuBounds.intersects(tray))
                        XCTAssertEqual(tray.width / tray.height, 322.0 / 82, accuracy: 0.001)
                        if let edge = current.dockedEdge {
                            let boundary = current.center - edge.normal * (FanPlacement.inset * scale)
                            XCTAssertTrue([f.minX, f.maxX].contains(boundary.x) || [f.minY, f.maxY].contains(boundary.y))
                        } else {
                            XCTAssertEqual(current.center, f.center)
                        }
                    }
                }
            }
        }
    }

    func testVerySmallDisplayLimitsScaleWithoutChangingTheSavedPreference() throws {
        let small = CGRect(x: 0, y: 0, width: 1024, height: 400)
        let prefs = AssistantPreferences(scale: 1.5)
        let (_, _, compact) = try XCTUnwrap(AssistantPosition.resolve(
            nil, displays: [("display", small)], scale: prefs.scale))
        XCTAssertEqual(compact.dockedEdge, .right)
        XCTAssertLessThan(compact.scale, prefs.scale)
        XCTAssertTrue(small.contains(compact.menuBounds))
        let saved = AssistantPosition(display: "display", placement: compact, frame: small)
        let (_, _, large) = try XCTUnwrap(AssistantPosition.resolve(
            saved, displays: [("display", primary)], scale: prefs.scale))
        XCTAssertEqual(large.scale, 1.5)
        XCTAssertEqual(large.dockedEdge, .right)
        XCTAssertTrue(primary.contains(large.menuBounds))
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

    @MainActor func testPinCommandsKeepFullCustomMenuAndFlyToLauncherAfterClosing() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var prefs = Preferences()
        prefs.completeOnboarding(history: false)
        let pages: [[AssistantAction]] = [[.area, .window, .palette, .clipboard, .screen, .more],
                                         [.collapsePins, .restorePins]]
        prefs.assistant.pages = pages
        prefs.save(defaults)
        let panels = ImagePanels(availableScreens: { [] })
        let app = AppController(defaults: defaults, panels: panels)
        app.startAssistant()
        let desktop = try XCTUnwrap(app.assistant)
        defer { desktop.hide(); panels.closePins() }
        desktop.reposition(on: [("main", primary)])
        let anchor = try XCTUnwrap(desktop.anchor)
        var statusLookups = 0
        panels.statusItemAnchor = { statusLookups += 1; return nil }
        let first = panels.pin(DesignFixture.note(), id: nil)
        panels.pin(DesignFixture.note(), id: nil)
        func settle() { desktop.fan?.tick(ProcessInfo.processInfo.systemUptime + 1) }
        func strip() throws -> AssistantPinStrip {
            let view = panels.pinStrip(onCommand: { desktop.fan?.selectPinCommand($0) }, onRestore: {})
            return try XCTUnwrap((view as? NSHostingView<AssistantPinStrip>)?.rootView)
        }
        desktop.open()
        settle()
        XCTAssertEqual(desktop.fan?.pages, pages)
        XCTAssertEqual(try strip().size.height, 42)
        panels.collapsePin(first)
        let mixed = try strip()
        XCTAssertNotNil(mixed.restoreAll)
        try XCTUnwrap(mixed.collapseAll)()
        settle()
        XCTAssertEqual(statusLookups, 0)
        XCTAssertFalse(panels.hasVisiblePins)
        XCTAssertEqual(desktop.anchor, anchor)
        XCTAssertEqual(panels.collapsedPinMenu().numberOfItems, 2)
        XCTAssertNil(try strip().collapseAll)
        // Complete the collapse so restore must resolve the anchor from the
        // closing assistant menu instead of reversing the previous flight.
        NSApp.windows.compactMap { $0 as? AssistantPinFlight }.forEach { $0.advance(to: 1) }
        desktop.open()
        settle()
        desktop.fan?.activate(5)
        settle()
        XCTAssertEqual(desktop.fan?.level, 1)
        desktop.fan?.pointerMoved(to: desktop.fan?.bounds.center ?? .zero)
        desktop.fan?.activate(1)
        settle()
        XCTAssertTrue(panels.hasVisiblePins)
        XCTAssertFalse(panels.hasCollapsedPins)
        XCTAssertEqual(app.prefs.assistant.pages, pages)
        XCTAssertEqual(statusLookups, 0)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let returns = NSApp.windows.compactMap { $0 as? AssistantPinFlight }.filter(\.isVisible)
            XCTAssertEqual(returns.count, 2)
            XCTAssertTrue(returns.allSatisfy { $0.restoring && $0.destination == anchor })
        }
    }

    @MainActor func testDisabledLauncherCanRecoverAllPinsWithoutPerPinMenuEntries() async throws {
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
        XCTAssertNil(menu.item(withTitle: "已收起的贴图"))
        let restore = try XCTUnwrap(menu.item(withTitle: MenuCommand.restorePins.title))
        XCTAssertTrue(restore.isEnabled)
        XCTAssertNil(restore.submenu)
        menu.performActionForItem(at: menu.index(of: restore))
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertFalse(panels.hasCollapsedPins)
        XCTAssertTrue(panels.hasVisiblePins)
        app.menuNeedsUpdate(menu)
        XCTAssertEqual(menu.item(withTitle: MenuCommand.restorePins.title)?.isEnabled, false)
        panels.closePins()
        app.menuNeedsUpdate(menu)
        XCTAssertNil(menu.item(withTitle: "已收起的贴图"))
    }
}

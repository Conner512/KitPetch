import AppKit
import XCTest
@testable import KitPetch

/// No activation, real clipboard access or event injection. Drive the two
/// mouse-down callbacks directly, with panels that never become key.
@MainActor
final class HistoryDismissalTests: XCTestCase {
    private func controller() throws -> AppController {
        _ = NSApplication.shared
        let suite = "KitPetch.HistoryDismissal." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return AppController(defaults: defaults, clipboard: ClipboardService(board: WorkflowBoard()))
    }

    private func hiddenPanel() -> NSPanel {
        let rect = CGRect(x: 110, y: 80, width: 440, height: 270)
        let panel = KeyPanel(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.contentView = NSView(frame: CGRect(origin: .zero, size: rect.size))
        return panel
    }

    private func afterClick() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    func testReopenDuringCaptureDoesNotShowSettingsEvenAfterCaptureFinishes() async throws {
        let app = try controller()
        app.prefs.onboarded = true
        XCTAssertTrue(app.canReopenWindow)
        XCTAssertFalse(app.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false))
        app.beginStillCapture()
        XCTAssertFalse(app.canReopenWindow)
        app.showSettings()
        XCTAssertFalse(app.applicationShouldHandleReopen(NSApp, hasVisibleWindows: true))
        app.finishStillCapture()
        try await Task.sleep(nanoseconds: 280_000_000)
        XCTAssertNil(app.settings)
        XCTAssertTrue(app.canReopenWindow)
        app.panel = hiddenPanel()
        XCTAssertFalse(app.canReopenWindow)
        app.closeHistory(animated: false)
        XCTAssertTrue(app.canReopenWindow)
    }

    func testFirstClickInAnotherAppOrLocalWindowClosesWithoutEverAcquiringFocus() async throws {
        let app = try controller()
        let other = hiddenPanel()
        for local in [false, true] {
            let panel = hiddenPanel()
            app.panel = panel
            app.historyTarget = "Test"
            let released = { [weak session = app.historyDismissal] in session == nil }
            XCTAssertFalse(released())
            XCTAssertFalse(panel.isKeyWindow)
            if local { app.historyDismissal?.localClick(in: other, at: CGPoint(x: 80, y: 90)) }
            else { app.historyDismissal?.outsideClick() }
            await afterClick()
            XCTAssertNil(app.panel)
            XCTAssertNil(app.historyTarget)
            XCTAssertNil(panel.contentView)
            XCTAssertTrue(released())
        }
    }

    func testInsideClickChildQuickLookMenuAndModalDoNotDismiss() async throws {
        let app = try controller()
        let panel = hiddenPanel()
        app.panel = panel
        let session = try XCTUnwrap(app.historyDismissal)
        let point = NSPoint(x: 40, y: 60)
        session.localClick(in: panel, at: point)
        session.localClick(in: nil, at: panel.convertPoint(toScreen: point))
        let child = hiddenPanel()
        panel.addChildWindow(child, ordered: .above)
        session.localClick(in: child, at: point)
        panel.removeChildWindow(child)
        app.quickLook = child
        session.localClick(in: child, at: point)
        session.resignedKey()
        await afterClick()
        XCTAssertTrue(app.panel === panel)
        app.quickLook = nil
        child.level = .popUpMenu
        let menu = NSMenu(title: "Synthetic")
        let center = NotificationCenter.default
        center.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        session.localClick(in: child, at: point)
        session.resignedKey()
        center.post(name: NSMenu.didEndTrackingNotification, object: menu)
        app.presentationDepth += 1
        session.outsideClick()
        session.deactivated()
        app.presentationDepth -= 1
        await afterClick()
        XCTAssertTrue(app.panel === panel)
        // A separate KitPetch toast can be at the same level as a menu.
        // After menu tracking ends it must count as an outside click.
        session.localClick(in: child, at: point)
        await afterClick()
        XCTAssertNil(app.panel)
    }

    func testClicksUseVisibleContentsDuringSlideAndNotFullViewport() async throws {
        let app = try controller()
        let panel = hiddenPanel()
        app.panel = panel
        app.historyMotion.present(panel, from: 0) {}
        let session = try XCTUnwrap(app.historyDismissal)
        let host = try XCTUnwrap(app.historyMotion.host(in: panel))
        // Make an intermediate frame deterministic even with Reduce Motion.
        host.setFrameOrigin(NSPoint(x: 0, y: -120))
        session.localClick(in: panel, at: NSPoint(x: 80, y: 40))
        await afterClick()
        XCTAssertTrue(app.panel === panel)
        host.setFrameOrigin(NSPoint(x: 0, y: -120))
        session.localClick(in: panel, at: NSPoint(x: 80, y: 230))
        await afterClick()
        XCTAssertNil(app.panel)
        XCTAssertNil(panel.contentView)
    }

    func testOldClickAndKeyLossCannotCloseRapidlyReopenedPanel() async throws {
        let app = try controller()
        let old = hiddenPanel()
        app.panel = old
        let session = try XCTUnwrap(app.historyDismissal)
        app.historyMotion.present(old, from: 0) {}
        session.outsideClick()
        app.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: old))
        app.closeHistory()
        let next = hiddenPanel()
        app.panel = next
        app.historyMotion.present(next, from: 0) {}
        session.outsideClick()
        session.deactivated()
        await afterClick()
        XCTAssertTrue(app.panel === next)
        XCTAssertNotNil(next.contentView)
        app.applicationDidResignActive(Notification(name: NSApplication.didResignActiveNotification))
        XCTAssertNil(app.panel)
    }
}

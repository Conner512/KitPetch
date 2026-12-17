import AppKit
import XCTest
@testable import KitPetch

/// Use real NSWindow notifications but don't order a window onto the desktop.
/// A headless WindowServer otherwise constrains origins to a zero-sized screen.
@MainActor private final class PlacementWindow: NSWindow {
    var fixture: CGRect?
    var shown = false
    var minimized = false

    override var isVisible: Bool { shown }
    override var isMiniaturized: Bool { minimized }
    override var screen: NSScreen? { nil }
    override var frame: NSRect { fixture ?? super.frame }
    override func setFrameOrigin(_ point: NSPoint) { fixture?.origin = point }

    static func make(_ frame: CGRect, visible: Bool = true) -> PlacementWindow {
        _ = NSApplication.shared
        let window = PlacementWindow(contentRect: .init(x: 0, y: 0, width: 32, height: 32),
                                     styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.fixture = frame
        window.shown = visible
        return window
    }

    func post(_ notification: Notification.Name) {
        NotificationCenter.default.post(name: notification, object: self)
    }
}

@MainActor
final class UpdateWindowPlacementTests: XCTestCase {
    func testCenterUsesSettingsDisplayAndClampsToVisibleFrame() {
        let screen = CGRect(x: -1920, y: -65, width: 1920, height: 1000)
        let size = CGSize(width: 510, height: 382)
        func origin(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            UpdateWindowPlacement.origin(size: size, over: CGRect(x: x, y: y, width: 736, height: 620), visible: screen)
        }
        XCTAssertEqual(origin(-1200, 57), CGPoint(x: -1087, y: 176))
        XCTAssertEqual(origin(-2200, -300), CGPoint(x: screen.minX, y: screen.minY))
        XCTAssertEqual(origin(-200, 815), CGPoint(x: -510, y: 553))
        let huge = UpdateWindowPlacement.origin(size: CGSize(width: 2500, height: 1200), over: screen, visible: screen)
        XCTAssertEqual(huge, CGPoint(x: screen.minX, y: screen.maxY - 1200))
    }

    func testLateLayoutAndSettingsMoveFollowUntilUserDrags() async {
        let settings = PlacementWindow.make(CGRect(x: 320, y: 140, width: 730, height: 632))
        let alert = PlacementWindow.make(CGRect(x: 0, y: 0, width: 400, height: 146), visible: false)
        defer { alert.close(); settings.close() }
        let placement = UpdateWindowPlacement { $0 === alert }
        placement.observe { settings }
        // Sparkle's nib sends multiple size changes before becoming visible.
        alert.post(NSWindow.didResizeNotification)
        alert.fixture?.size = CGSize(width: 466, height: 368)
        alert.post(NSWindow.didResizeNotification)
        alert.shown = true
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(alert.frame.origin, CGPoint(x: 452, y: 272))
        alert.fixture?.size.height = 420
        alert.post(NSWindow.didResizeNotification)
        XCTAssertEqual(alert.frame.origin, CGPoint(x: 452, y: 246))
        settings.fixture?.origin.x = -1380
        settings.post(NSWindow.didMoveNotification)
        XCTAssertEqual(alert.frame.origin, CGPoint(x: -1248, y: 246))
        alert.post(NSWindow.willMoveNotification)
        alert.fixture?.origin = CGPoint(x: -967, y: 435)
        alert.post(NSWindow.didBecomeKeyNotification)
        settings.post(NSWindow.didMoveNotification)
        XCTAssertEqual(alert.frame.origin, CGPoint(x: -967, y: 435))
        alert.post(NSWindow.willCloseNotification)
        alert.post(NSWindow.didBecomeKeyNotification)
        XCTAssertEqual(alert.frame.origin, CGPoint(x: -1248, y: 246))
        withExtendedLifetime(placement) {}
    }

    func testUnrelatedWindowsAndInactiveSettingsAreLeftAlone() {
        let anchor = PlacementWindow.make(CGRect(x: 120, y: 200, width: 644, height: 476), visible: false)
        let start = CGRect(x: 20, y: 30, width: 276, height: 181)
        let other = PlacementWindow.make(start)
        let alert = PlacementWindow.make(start)
        defer { anchor.close(); other.close(); alert.close() }
        let placement = UpdateWindowPlacement { $0 === alert }
        placement.observe { anchor }
        alert.post(NSWindow.didBecomeKeyNotification)
        XCTAssertEqual(alert.frame, start)
        anchor.shown = true
        anchor.minimized = true
        alert.post(NSWindow.didBecomeKeyNotification)
        XCTAssertEqual(alert.frame, start)
        anchor.minimized = false
        other.post(NSWindow.didBecomeKeyNotification)
        XCTAssertEqual(other.frame, start)
        alert.post(NSWindow.didBecomeKeyNotification)
        XCTAssertEqual(alert.frame.origin, CGPoint(x: 304, y: 348))
        withExtendedLifetime(placement) {}
    }
}

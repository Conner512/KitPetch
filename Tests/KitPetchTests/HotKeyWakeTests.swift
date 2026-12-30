import AppKit
import XCTest
@testable import KitPetch

/// Exercise the production subscription, but post only to this test's private
/// center and never register global shortcuts in the logged-in user's session.
@MainActor
final class HotKeyWakeTests: XCTestCase {
    func testRecoveryFromConflictAndRegistrationLossOnEachWorkspaceSignal() async throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let center = NotificationCenter()
        let registry = TestHotKeys()
        let keys = HotKeys(defaults: defaults, registry: registry)
        keys.start()
        defer { keys.stop() }
        let custom = KeyChord(keyCode: 7, flags: [.control, .option, .shift])
        keys.assign(custom, to: .history)
        let expected = registry.installed
        var calls: [ShortcutAction] = []
        keys.onAction = { calls.append($0) }
        var escapes = 0
        XCTAssertTrue(keys.setScreenTextCancel { escapes += 1 })

        var active = false
        var pending: XCTestExpectation?
        keys.observeWake(in: center, active: { active }) { pending?.fulfill() }
        let signals = [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
                       NSWorkspace.sessionDidBecomeActiveNotification]
        for signal in signals {
            registry.stop() // Simulate loss of both global registrations and temporary Escape.
            let installs = registry.installCount
            registry.reserved = signal == NSWorkspace.didWakeNotification ? [custom] : []
            let refresh = expectation(description: signal.rawValue)
            pending = refresh
            center.post(name: signal, object: nil)
            active = signal == NSWorkspace.sessionDidBecomeActiveNotification
            await fulfillment(of: [refresh], timeout: 3)
            pending = nil
            XCTAssertEqual(registry.installCount, installs + 1)
            try XCTUnwrap(registry.escape)()
            calls.removeAll()
            if !registry.reserved.isEmpty {
                XCTAssertEqual(keys.failures, [.history])
                XCTAssertNil(registry.installed[.history])
                registry.fire?(.history)
                registry.fire?(.area)
                XCTAssertEqual(calls, [.area])
                continue
            }
            XCTAssertNil(keys.issue)
            if active {
                XCTAssertTrue(registry.installed.isEmpty)
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                    modifierFlags: custom.menuModifiers, timestamp: 0, windowNumber: 0,
                    context: nil, characters: "x", charactersIgnoringModifiers: "x",
                    isARepeat: false, keyCode: UInt16(custom.code)))
                XCTAssertTrue(keys.consumeLocal(event))
                XCTAssertEqual(calls, [.history])
                calls.removeAll()
                keys.appActivationChanged(false)
            }
            XCTAssertEqual(registry.installed, expected)
            registry.fire?(.history)
            XCTAssertEqual(calls, [.history])
        }
        XCTAssertEqual(escapes, signals.count)
    }

    func testBurstCoalescesOnceAndPendingRefreshCannotSurviveRestart() async throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let registry = TestHotKeys()
        let center = NotificationCenter()
        let keys = HotKeys(defaults: defaults, registry: registry)
        keys.start()
        defer { keys.stop() }
        let refresh = expectation(description: "Single refresh after wake burst")
        refresh.assertForOverFulfill = true
        let stale = expectation(description: "No callbacks after observer replacement or stop")
        stale.isInverted = true
        keys.observeWake(in: center, active: { false }) { stale.fulfill() }
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        keys.observeWake(in: center, active: { false }) { refresh.fulfill() }
        let installs = registry.installCount
        let bursts = ProcessInfo.processInfo.environment["KITPETCH_LOAD"] == "1" ? 1_000 : 10
        for _ in 0..<bursts {
            center.post(name: NSWorkspace.didWakeNotification, object: nil)
            center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
            center.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        }
        XCTAssertEqual(registry.installCount, installs)
        await fulfillment(of: [refresh], timeout: 3)
        XCTAssertEqual(registry.installCount, installs + 1)

        keys.observeWake(in: center, active: { false }) { stale.fulfill() }
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        keys.stop()
        keys.start()
        center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        await fulfillment(of: [stale], timeout: 0.7)
        XCTAssertEqual(registry.installCount, installs + 2)
    }
}

import XCTest
@testable import KitPetch

/// Only simulated preflights and a fake runner. No system permission is queried or changed.
final class PermissionRecoveryTests: XCTestCase {
    func testDirectPasteRequiresBothChecksAndPreservesAWorkingAXGrant() {
        let full = PermissionStatus(screen: true, accessibility: true, postEvents: true)
        XCTAssertTrue(full.directPaste)
        XCTAssertFalse(PermissionRecovery.screen.needsReset(full))
        var partial = full
        partial.postEvents = false
        XCTAssertFalse(partial.directPaste)
        XCTAssertFalse(PermissionRecovery.accessibility.needsReset(partial))
        partial.accessibility = false
        partial.postEvents = true
        XCTAssertFalse(partial.directPaste)
        XCTAssertTrue(PermissionRecovery.accessibility.needsReset(partial))
    }

    @MainActor func testRecoveryOnlyRunsForSpecifiedServiceAndOnlyAfterConsent() async {
        XCTAssertEqual(PermissionRecovery.tool.path, "/usr/bin/tccutil")
        XCTAssertEqual(PermissionRecovery.screen.arguments, ["reset", "ScreenCapture", "com.conner.kitpetch"])
        XCTAssertEqual(PermissionRecovery.accessibility.arguments, ["reset", "Accessibility", "com.conner.kitpetch"])
        var actions: [PermissionRecovery] = []
        var confirmations = 0
        for service in PermissionRecovery.allCases {
            let result = await service.recover(bundleID: "com.conner.kitpetch", status: { PermissionStatus() },
                confirm: { confirmations += 1; return true },
                run: { actions.append($0); return $0 == .screen })
            XCTAssertEqual(result, service == .screen ? .reset : .failed)
        }
        XCTAssertEqual(confirmations, 2)
        XCTAssertEqual(actions, [.screen, .accessibility])
    }

    @MainActor func testIdentityMismatchCancelAndNewlyGrantedPermissionNeverRunReset() async {
        let screen = PermissionRecovery.screen
        var state = PermissionStatus()
        var confirmed = 0
        let blocked: (PermissionRecovery) async -> Bool = { _ in XCTFail("Unexpected reset"); return false }
        let foreign = await screen.recover(bundleID: "com.example.app", status: { state },
                                           confirm: { confirmed += 1; return true }, run: blocked)
        XCTAssertEqual(foreign, .failed)
        XCTAssertEqual(confirmed, 0)
        let cancelled = await screen.recover(bundleID: PermissionRecovery.appID, status: { state },
                                             confirm: { confirmed += 1; return false }, run: blocked)
        XCTAssertEqual(cancelled, .unchanged)
        let changed = await screen.recover(bundleID: PermissionRecovery.appID, status: { state },
                                           confirm: { confirmed += 1; state.screen = true; return true }, run: blocked)
        XCTAssertEqual(changed, .unchanged)
        let allowed = await screen.recover(bundleID: PermissionRecovery.appID, status: { state },
                                           confirm: { confirmed += 1; return true }, run: blocked)
        XCTAssertEqual(allowed, .unchanged)
        XCTAssertEqual(confirmed, 2)
    }
}

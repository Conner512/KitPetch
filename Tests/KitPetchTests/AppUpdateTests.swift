import AppKit
import XCTest
@testable import KitPetch

final class AppUpdateTests: XCTestCase {
    func testDailySignedChecksAreEnabledAndInstallationStaysInteractive() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Resources/Info.plist"))
        let info = try XCTUnwrap(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(info["SUFeedURL"] as? String, "https://raw.githubusercontent.com/Conner512/KitPetch/main/appcast.xml")
        let key = try XCTUnwrap(info["SUPublicEDKey"] as? String)
        XCTAssertEqual(Data(base64Encoded: key)?.count, 32)
        XCTAssertEqual(info["SUScheduledCheckInterval"] as? Int, 86400)
        for flag in ["SUEnableAutomaticChecks", "SUVerifyUpdateBeforeExtraction", "SURequireSignedFeed",
                     "SURequireFeedBundleIdentifier"] {
            XCTAssertEqual(info[flag] as? Bool, true, flag)
        }
        for flag in ["SUAllowsAutomaticUpdates", "SUAllowsPackageUpdates", "SUEnableSystemProfiling"] {
            XCTAssertEqual(info[flag] as? Bool, false, flag)
        }
        XCTAssertEqual(info["SUSignedFeedFailureExpirationInterval"] as? Int, 0)
        XCTAssertEqual(SettingsSection.results(for: "自动检查更新"), [.updates])
    }

    @MainActor func testBusyApplicationDoesNotRestartForUpdates() async throws {
        _ = NSApplication.shared
        let name = "KitPetchTests.Update." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let app = AppController(defaults: defaults)
        XCTAssertTrue(app.readyForUpdateRestart)
        app.editorDirty = true
        XCTAssertFalse(app.readyForUpdateRestart)
        app.editorDirty = false
        app.pendingStillExports = 1
        XCTAssertFalse(app.readyForUpdateRestart)
        app.pendingStillExports = 0
        app.pendingRecordingUpdates = 1
        XCTAssertFalse(app.readyForUpdateRestart)
        app.pendingRecordingUpdates = 0
        app.isCapturing = true
        XCTAssertFalse(app.readyForUpdateRestart)
        app.isCapturing = false
        XCTAssertTrue(app.readyForUpdateRestart)
    }

    @MainActor func testBadgeStaysAtUpperRightAndDoesNotInterceptClicks() async throws {
        _ = NSApplication.shared
        for paused in [false, true] {
            let button = NSButton(frame: NSRect(x: 0, y: 0, width: 28, height: 24))
            button.image = KitPetchBrand.statusIcon(paused: paused)
            button.isBordered = false
            let badge = UpdateBadge(frame: .zero)
            badge.attach(to: button)
            button.layoutSubtreeIfNeeded()
            XCTAssertTrue(button.bounds.contains(badge.frame))
            XCTAssertEqual(badge.frame.width, 7)
            XCTAssertGreaterThan(badge.frame.midX, button.bounds.midX)
            XCTAssertTrue(button.isFlipped ? badge.frame.midY < button.bounds.midY : badge.frame.midY > button.bounds.midY)
            XCTAssertNil(badge.hitTest(NSPoint(x: badge.frame.midX, y: badge.frame.midY)))
        }
    }
}

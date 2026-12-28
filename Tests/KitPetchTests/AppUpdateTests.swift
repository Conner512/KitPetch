import AppKit
import Sparkle
import XCTest
@testable import KitPetch

final class AppUpdateTests: XCTestCase {
    private func downloadError(_ underlying: Error? = nil, message: String = "Check failed") -> NSError {
        var info: [String: Any] = [NSLocalizedDescriptionKey: message]
        if let underlying { info[NSUnderlyingErrorKey] = underlying as NSError }
        return NSError(domain: SUSparkleErrorDomain, code: Int(SUError.downloadError.rawValue), userInfo: info)
    }

    func testFeedHTTPStatusAddsOnlyTheCodeToSparklesError() throws {
        let description = "A network error occurred while downloading https://example.invalid/appcast.xml?private=secret. "
            + HTTPURLResponse.localizedString(forStatusCode: 503) + " (503)"
        let download = downloadError(downloadError(message: description))
        let feed = downloadError(download)
        let failure = try XCTUnwrap(UpdateCheckFailure(feed))
        XCTAssertEqual(failure.code, "HTTP 503")
        XCTAssertTrue(failure.suggestion(language: "en").contains("returned HTTP 503"))
        XCTAssertTrue(failure.suggestion(language: "zh-Hans").contains("返回 HTTP 503"))
        let shown = UpdateCheckFailure.presentationError(feed) as NSError
        XCTAssertEqual(shown.domain, feed.domain)
        XCTAssertEqual(shown.code, feed.code)
        XCTAssertEqual(shown.localizedDescription, feed.localizedDescription)
        XCTAssertTrue(shown.userInfo[NSUnderlyingErrorKey] as? NSError === download)
        let suggestion = try XCTUnwrap(shown.localizedRecoverySuggestion)
        XCTAssertTrue(suggestion.contains("HTTP 503"))
        XCTAssertFalse(suggestion.contains("example.invalid"))
        XCTAssertFalse(suggestion.contains("secret"))
        XCTAssertNil(feed.localizedRecoverySuggestion)
        XCTAssertTrue(UpdateCheckFailure.presentationError(shown) as NSError === shown)
    }

    func testFeedTimeoutAndHostLookupAreDistinguished() throws {
        func failure(_ cause: URLError.Code) throws -> UpdateCheckFailure {
            try XCTUnwrap(UpdateCheckFailure(downloadError(downloadError(downloadError(URLError(cause))))))
        }
        let timeout = try failure(.timedOut)
        XCTAssertEqual(timeout.code, "NSURLError -1001")
        XCTAssertTrue(timeout.suggestion(language: "zh-Hans").contains("超时"))
        XCTAssertTrue(timeout.suggestion(language: "en").contains("timed out"))
        let host = try failure(.cannotFindHost)
        XCTAssertEqual(host.code, "NSURLError -1003")
        XCTAssertTrue(host.suggestion(language: "zh-Hans").contains("网络连接"))
        XCTAssertTrue(host.suggestion(language: "en").contains("network connection"))
    }

    func testNoReinterpretationOfCheckResultsInstallErrorsOrUnknownDownloads() {
        let timeout = downloadError(downloadError(URLError(.timedOut)))
        var unchanged = [timeout, downloadError(URLError(.networkConnectionLost)),
                         downloadError(downloadError(downloadError(URLError(.cancelled)))),
                         downloadError(downloadError(downloadError(URLError(.serverCertificateUntrusted)))),
                         downloadError(downloadError(downloadError(message: "Other error (503)"))),
                         NSError(domain: "Other", code: timeout.code, userInfo: [NSUnderlyingErrorKey: timeout])]
        for code: SUError in [.noUpdateError, .appcastParseError, .validationError, .signatureError, .installationCanceledError] {
            unchanged.append(NSError(domain: SUSparkleErrorDomain, code: Int(code.rawValue),
                                     userInfo: [NSUnderlyingErrorKey: timeout]))
        }
        for error in unchanged {
            XCTAssertNil(UpdateCheckFailure(error))
            XCTAssertTrue(UpdateCheckFailure.presentationError(error) as NSError === error)
        }
    }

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

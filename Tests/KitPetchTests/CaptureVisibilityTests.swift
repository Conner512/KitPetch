import AppKit
import XCTest
@testable import KitPetch

final class CaptureVisibilityTests: XCTestCase {
    private let primary = CGRect(x: 0, y: 0, width: 1800, height: 1000)
    private let external = CGRect(x: -1440, y: -250, width: 1440, height: 900)
    private let iconLevel = Int(CGWindowLevelForKey(.desktopIconWindow))

    func testDefaultAndLegacyPreferencesKeepDesktopUnchanged() throws {
        let suite = "KitPetch.Visibility." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var original = Preferences()
        original.showPreview = false
        original.videoFormat = .mov
        original.save(defaults)
        let data = try XCTUnwrap(defaults.data(forKey: "preferences.v1"))
        XCTAssertNil(try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])["storedDesktopIconsDuringCapture"])
        var upgraded = Preferences.load(defaults)
        XCTAssertTrue(upgraded.showDesktopIconsDuringCapture)
        for enabled in [false, true] {
            upgraded.showDesktopIconsDuringCapture = enabled
            upgraded.save(defaults)
            let next = Preferences.load(defaults)
            XCTAssertEqual(next, upgraded)
            XCTAssertFalse(next.showPreview)
            XCTAssertEqual(next.videoFormat, .mov)
        }
        XCTAssertEqual(SettingsSection.results(for: "拍摄时显示桌面图标"), [.screenshot])
    }

    private func row(_ id: Int, layer: Int, frame: CGRect, pid: Int = 77, alpha: Double = 1) -> [String: Any] {
        [kCGWindowNumber as String: NSNumber(value: id),
         kCGWindowOwnerPID as String: NSNumber(value: pid),
         kCGWindowLayer as String: NSNumber(value: layer),
         kCGWindowBounds as String: frame.dictionaryRepresentation,
         kCGWindowAlpha as String: NSNumber(value: alpha)]
    }

    func testSelectedDisplayOnlyAndNoFallbackIfIconSurfaceIsMissingOrReplaced() throws {
        let wallpapers = [row(11, layer: Int(CGWindowLevelForKey(.desktopWindow)), frame: external, pid: 123),
                          row(12, layer: 0, frame: external), // ordinary Finder window
                          row(13, layer: iconLevel, frame: primary),
                          row(14, layer: iconLevel, frame: external, alpha: 0)]
        let hidden = DesktopIconMask(display: external, excluded: [])
        XCTAssertNoThrow(try hidden.validate(rows: wallpapers, finder: [77]))
        let rows = wallpapers + [row(15, layer: iconLevel, frame: external),
                                 row(16, layer: iconLevel + 1, frame: external)]
        XCTAssertThrowsError(try hidden.validate(rows: rows, finder: [77]))
        let mask = DesktopIconMask(display: external, excluded: [15, 16])
        XCTAssertNoThrow(try mask.validate(rows: rows, finder: [77]))
        XCTAssertThrowsError(try mask.validate(rows: rows + [row(18, layer: iconLevel, frame: external)], finder: [77]))
        XCTAssertThrowsError(try mask.validate(rows: nil, finder: [77]))
        XCTAssertThrowsError(try mask.validate(rows: [], finder: [77]))
        XCTAssertThrowsError(try mask.validate(rows: [[:]], finder: [77]))
        XCTAssertFalse(DesktopIconMask.isIcon(layer: 0, finder: true))
        XCTAssertFalse(DesktopIconMask.isIcon(layer: Int(CGWindowLevelForKey(.desktopWindow)), finder: false))
    }

    func testPreviewIsExcludedForDisplayStillsAndStreamsWithEitherIconPreference() {
        // IDs: 1 preview, 2 open editor, 3 Finder icons, 4 Finder document,
        // 5 newly created HUD. These are window IDs, not application names.
        for show in [true, false] {
            let desktop = show ? nil : DesktopIconMask(display: primary, excluded: [3])
            let still = CaptureWindowExceptions(previews: [1], desktop: desktop, keptAppWindows: nil)
            XCTAssertTrue(still.contains(1, ownWindow: true))
            XCTAssertFalse(still.contains(2, ownWindow: true))
            XCTAssertEqual(still.contains(3, ownWindow: false), !show)
            XCTAssertFalse(still.contains(4, ownWindow: false))

            // The stream excludes KitPetch by process. An exception for
            // preview 1 would let it back in, even if it were still visible.
            let stream = CaptureWindowExceptions(previews: [1], desktop: desktop, keptAppWindows: [1, 2])
            XCTAssertFalse(stream.contains(1, ownWindow: true))
            XCTAssertFalse(stream.contains(1, ownWindow: false))
            XCTAssertTrue(stream.contains(2, ownWindow: true))
            XCTAssertEqual(stream.contains(3, ownWindow: false), !show)
            XCTAssertFalse(stream.contains(4, ownWindow: false))
            XCTAssertFalse(stream.contains(5, ownWindow: true))
        }
    }

    @MainActor func testNestedCaptureEndsOnlyOnceAndDoesNotReviveClosedPreview() throws {
        let suite = "KitPetch.Visibility." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let panels = ImagePanels(availableScreens: { [] })
        let app = AppController(defaults: defaults, panels: panels)
        func append() -> ShotReference {
            let ref = ShotReference(id: nil)
            panels.preview(DesignFixture.note(), on: nil, outcome: .init(copyStatus: .recorded),
                           seconds: 0, reference: ref, record: nil, drag: { nil }, action: { _ in false })
            return ref
        }
        let old = append()
        XCTAssertThrowsError(try app.captureVisibility.checkWindow(7))
        app.isCapturing = true
        panels.suspendForCapture()
        let session = AdvancedCapture(owner: app, tool: .video)
        app.advancedCapture = session
        XCTAssertNoThrow(try app.captureVisibility.checkWindow(7))
        app.beginStillCapture()
        panels.closePreview(matching: old)
        let recent = append()
        app.finishStillCapture()
        XCTAssertTrue(app.isCapturing)
        XCTAssertNoThrow(try app.captureVisibility.checkWindow(7))
        session.requestEnd()
        XCTAssertFalse(app.isCapturing)
        XCTAssertThrowsError(try app.captureVisibility.checkWindow(7))
        app.captureDidFinish()
        XCTAssertEqual(panels.previewIDs, [recent.sessionID])
        app.beginStillCapture()
        XCTAssertNoThrow(try app.captureVisibility.checkWindow(7))
        app.finishStillCapture()
        XCTAssertEqual(panels.previewIDs, [recent.sessionID])
    }
}

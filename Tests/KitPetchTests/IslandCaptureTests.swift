import AppKit
import XCTest
@testable import KitPetch

final class IslandCaptureTests: XCTestCase {
    func testCaptureVisibilityDefaultsToVisibleAndMigratesExistingPreferences() throws {
        let suite = "KitPetch.IslandCapture." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(Preferences.load(defaults).hideIslandDuringCapture)
        var previous = Preferences()
        previous.fileTray = false
        previous.playbackSource = .appleMusic
        previous.previewSeconds = 120
        previous.save(defaults)
        let data = try XCTUnwrap(defaults.data(forKey: "preferences.v1"))
        let legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(legacy["hideIslandWhenCapturing"])
        var upgraded = Preferences.load(defaults)
        XCTAssertFalse(upgraded.hideIslandDuringCapture)
        XCTAssertEqual(upgraded, previous)
        for hidden in [true, false] {
            upgraded.hideIslandDuringCapture = hidden
            upgraded.save(defaults)
            let restored = Preferences.load(defaults)
            XCTAssertEqual(restored.hideIslandDuringCapture, hidden)
            XCTAssertEqual(restored, upgraded)
        }
        for term in ["截图和录制时隐藏灵动岛", "录屏 隐藏", "GIF 灵动岛"] {
            XCTAssertTrue(SettingsSection.results(for: term).contains(.island))
        }
    }

    @MainActor func testCaptureVisibilityRestoresAfterCancelOrFinishAndHonorsChanges() throws {
        let suite = "KitPetch.IslandCapture.Controller." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // Leave application services off. No windows, recording or media control.
        let app = AppController(defaults: defaults)
        let shelf = app.shelf
        shelf.state.remember(.files)
        shelf.state.page = .music
        app.isCapturing = true
        XCTAssertEqual(shelf.captureMode, .passive)
        XCTAssertEqual(shelf.state.page, .folded)
        shelf.entered()
        shelf.beginDrop()
        XCTAssertFalse(shelf.state.dropping)
        app.prefs.hideIslandDuringCapture = true
        XCTAssertEqual(shelf.captureMode, .hidden)
        app.isCapturing = false
        XCTAssertEqual(shelf.captureMode, .normal)
        for tool in [CaptureTool.scroll, .gif, .video] {
            app.isCapturing = true
            app.advancedCapture = AdvancedCapture(owner: app, tool: tool)
            XCTAssertEqual(shelf.captureMode, .hidden)
            shelf.reposition()
            XCTAssertEqual(shelf.captureMode, .hidden)
            app.prefs.hideIslandDuringCapture = false
            XCTAssertEqual(shelf.captureMode, .passive)
            app.advancedCapture?.requestEnd()
            XCTAssertFalse(app.isCapturing)
            XCTAssertEqual(shelf.captureMode, .normal)
            XCTAssertEqual(shelf.state.preferredPage, .files)
            app.prefs.hideIslandDuringCapture = true
            XCTAssertEqual(shelf.captureMode, .normal)
        }
        shelf.beginDrop()
        XCTAssertTrue(shelf.state.dropping)
        shelf.endDrop()
        shelf.stop()
    }

    @MainActor func testPassivePanelPassesMouseAndFileDragsThroughUntilCaptureEnds() throws {
        _ = NSApplication.shared
        let panel = ShelfPanel(contentRect: CGRect(x: 0, y: 0, width: 150, height: 30),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let surface = try XCTUnwrap(panel.contentView)
        for passive in [false, true, false] {
            panel.setPassive(passive, filesEnabled: true)
            XCTAssertEqual(panel.ignoresMouseEvents, passive)
            XCTAssertEqual(panel.acceptsMouseMovedEvents, !passive)
            XCTAssertEqual(surface.registeredDraggedTypes.contains(.fileURL), !passive)
            XCTAssertEqual(panel.level.rawValue, NSWindow.Level.statusBar.rawValue + (passive ? 0 : 2))
        }
        panel.setPassive(false, filesEnabled: false)
        XCTAssertFalse(surface.registeredDraggedTypes.contains(.fileURL))
        XCTAssertFalse(panel.isVisible)
    }
}

import AppKit
import XCTest
@testable import KitPetch

final class CaptureShortcutCancellationTests: XCTestCase {
    @MainActor func testStillShortcutCancelsPreparationOnceAndAllowsNextCapture() async {
        let service = CaptureService()
        let panels = ImagePanels(availableScreens: { [] })
        panels.suspendForCapture()
        defer { panels.finishCapture() }
        let visibility = CaptureVisibility(panels: panels, showDesktopIcons: true)
        XCTAssertFalse(service.cancelSelectionForShortcut())
        for mode in [CaptureMode.area, .window, .screenText, .screen] {
            let finished = expectation(description: "Cancelled capture finishes normally")
            finished.assertForOverFulfill = true
            service.capture(mode, visibility: visibility) { image, screen, error in
                XCTAssertNil(image)
                XCTAssertNil(screen)
                XCTAssertNil(error)
                XCTAssertFalse(service.canCancelSelectionForShortcut)
                finished.fulfill()
            }
            // Cancel synchronously before the first display lookup.
            XCTAssertTrue(service.canCancelSelectionForShortcut)
            XCTAssertTrue(service.cancelSelectionForShortcut())
            XCTAssertFalse(service.cancelSelectionForShortcut())
            await fulfillment(of: [finished], timeout: 2)
            XCTAssertFalse(service.canCancelSelectionForShortcut)
        }
    }

    @MainActor func testAdvancedShortcutOnlyCancelsCurrentSelectionAndRestoresOwner() async throws {
        let suite = "KitPetch.CaptureShortcut." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppController(defaults: defaults)
        var previous: AdvancedCapture?
        for tool in [CaptureTool.scroll, .video] {
            let capture = AdvancedCapture(owner: app, tool: tool)
            XCTAssertFalse(capture.cancelSelectionForShortcut())
            app.isCapturing = true
            app.panels.suspendForCapture()
            app.advancedCapture = capture
            capture.choose()
            // Replace the pending request before the picker opens any panels.
            XCTAssertEqual(capture.tool, tool)
            XCTAssertEqual(capture.phase, .selecting)
            XCTAssertTrue(capture.canCancelSelectionForShortcut)
            if let previous { XCTAssertFalse(previous.cancelSelectionForShortcut()) }
            XCTAssertTrue(app.advancedCapture === capture)
            XCTAssertTrue(capture.cancelSelectionForShortcut())
            XCTAssertFalse(capture.cancelSelectionForShortcut())
            XCTAssertFalse(app.isCapturing)
            XCTAssertNil(app.advancedCapture)
            previous = capture
        }
        await Task.yield()
        XCTAssertFalse(app.isCapturing)
        XCTAssertNil(app.advancedCapture)
    }
}

import AppKit
import XCTest
@testable import KitPetch

final class RecordingInkWindowTests: XCTestCase {
    @MainActor func testPanelGestureAndClickThrough() throws {
        _ = NSApplication.shared
        let box = CGRect(x: -50320, y: -30400, width: 320, height: 160)
        let output = RecordingInkOutput()
        let controller = RecordingInkController(frame: box, output: output)
        controller.show()
        defer { controller.close() }
        let window = try XCTUnwrap(NSApp.windows.first { $0.frame == box && $0 is CaptureOverlayPanel })
        let view = try XCTUnwrap(window.contentView)
        XCTAssertTrue(window.ignoresMouseEvents)
        XCTAssertFalse(window.canBecomeKey)
        controller.enabled = true
        XCTAssertFalse(window.ignoresMouseEvents)
        XCTAssertTrue(window.canBecomeKey)
        let point = CGPoint(x: 32, y: 43)
        XCTAssertTrue(view.hitTest(point) === view)
        func mouse(_ type: NSEvent.EventType, _ p: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: p, modifierFlags: [],
                                            timestamp: 0, windowNumber: window.windowNumber,
                                            context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        view.mouseDown(with: try mouse(.leftMouseDown, point))
        view.mouseDragged(with: try mouse(.leftMouseDragged, CGPoint(x: 240, y: 130)))
        view.mouseUp(with: try mouse(.leftMouseUp, CGPoint(x: 248, y: 124)))
        XCTAssertTrue(controller.canUndo)
        XCTAssertTrue(controller.canClear)
        controller.setPaused(true)
        XCTAssertTrue(window.ignoresMouseEvents)
        controller.setPaused(false)
        XCTAssertFalse(window.ignoresMouseEvents)
        controller.setHidden(true)
        XCTAssertFalse(window.isVisible)
        controller.setHidden(false)
        XCTAssertFalse(window.ignoresMouseEvents)
        controller.undo()
        XCTAssertFalse(controller.canUndo)
        controller.tool = .text
        view.mouseDown(with: try mouse(.leftMouseDown, point))
        let field = try XCTUnwrap(view.subviews.first as? NSTextField)
        XCTAssertTrue(view.bounds.contains(field.frame))
        field.stringValue = "交换机"
        field.currentEditor()?.string = "交换机"
        controller.enabled = false
        XCTAssertTrue(controller.canUndo)
        XCTAssertTrue(window.ignoresMouseEvents)
        XCTAssertTrue(view.subviews.isEmpty)
        controller.clear()
        XCTAssertFalse(controller.canUndo)
        XCTAssertFalse(controller.canClear)
    }
}

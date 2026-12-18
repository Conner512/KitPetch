import AppKit
import XCTest
@testable import KitPetch

/// Simulate AppKit moving the first ordered panel below the menu bar without
/// putting a window on the desktop or requesting screen recording access.
@MainActor private final class InsetPickerPanel: PickerPanel {
    override func orderFrontRegardless() {
        setFrame(frame.offsetBy(dx: 0, dy: -32), display: false)
    }
}

@MainActor
final class MenuBarSelectionTests: XCTestCase {
    private let display = CGRect(x: -1440, y: 165, width: 1440, height: 900)

    private func drag(_ view: NSView, from start: CGPoint, to end: CGPoint) throws {
        let panel = try XCTUnwrap(view.window)
        XCTAssertFalse(panel.isVisible)
        let target = try XCTUnwrap(view.hitTest(start))
        XCTAssertTrue(target === view)
        XCTAssertFalse(target.mouseDownCanMoveWindow)
        func mouse(_ type: NSEvent.EventType, _ p: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(p, to: nil), modifierFlags: [],
                                             timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                                             eventNumber: 1, clickCount: 1, pressure: 1))
        }
        let down = try mouse(.leftMouseDown, start)
        XCTAssertTrue(target.acceptsFirstMouse(for: down))
        target.mouseDown(with: down)
        target.mouseDragged(with: try mouse(.leftMouseDragged, end))
        target.mouseUp(with: try mouse(.leftMouseUp, end))
    }

    func testTopEdgeBelongsToThisDisplayEvenWithAnotherDisplayAbove() {
        let top = CGPoint(x: display.midX, y: display.maxY)
        XCTAssertTrue(CaptureGeometry.containsMouse(top, in: display))
        XCTAssertFalse(CaptureGeometry.containsMouse(top, in: display.offsetBy(dx: 0, dy: display.height)))
    }

    func testMenuBarDragPreservesDisplayOriginAndPixelCrop() throws {
        _ = NSApplication.shared
        for mode in [CaptureMode.area, .screenText] {
            for scale: CGFloat in [1, 2] {
                let panel = InsetPickerPanel(displayFrame: display, screen: nil)
                defer { panel.close() }
                var results = [CGRect]()
                let view: NSView
                if mode == .area {
                    let region = RegionSelectionView(size: display.size, visible: CGRect(origin: .zero, size: display.size),
                                                     scale: scale, state: CaptureProgress(tool: .area, video: .mp4))
                    region.onConfirm = { rect, action in
                        XCTAssertEqual(action, .captureStill)
                        results.append(rect)
                    }
                    view = region
                } else {
                    let ocr = SelectionSurface(mode: mode, displayFrame: display, scale: scale,
                                               displayName: "Test", windows: [], includesBackground: false)
                    ocr.onConfirm = { _, rect, _ in if let rect { results.append(rect) } }
                    view = ocr
                }
                panel.present(view)
                XCTAssertEqual(panel.frame, display)
                XCTAssertEqual(panel.constrainFrameRect(display, to: NSScreen.main), display)
                XCTAssertGreaterThan(panel.level.rawValue, NSWindow.Level.statusBar.rawValue)
                XCTAssertFalse(panel.ignoresMouseEvents)
                XCTAssertFalse(panel.isMovable)
                for inset: CGFloat in [0, 1 / scale, 12, 23, 31] {
                    let start = CGPoint(x: 305, y: display.height - inset)
                    let count = results.count
                    let region = view as? RegionSelectionView
                    region?.clear()
                    try drag(view, from: start, to: CGPoint(x: 55, y: 700))
                    if let region {
                        XCTAssertEqual(results.count, count)
                        region.pressReturn()
                    }
                    XCTAssertEqual(results.count, count + 1)
                    let area = try XCTUnwrap(results.last)
                    XCTAssertEqual(area, CGRect(x: 55, y: 700, width: 250, height: 200 - inset))
                    let source = CaptureGeometry.flipped(area, height: display.height)
                    let grid = StillCaptureGrid(size: area.size, area: source, scale: scale)
                    XCTAssertEqual(try XCTUnwrap(grid.source).minY * scale + grid.crop.minY, inset * scale)
                }
                XCTAssertEqual(results.count, 5)
            }
        }
    }

    func testMenuBarAndDockStartDragsOutsideToolbarSafeArea() throws {
        _ = NSApplication.shared
        let safe = CGRect(x: 0, y: 75, width: 1440, height: 793)
        for (tool, format) in [(CaptureTool.scroll, RecordingFormat.mp4), (.video, .gif), (.video, .mp4), (.video, .mov)] {
            let panel = RegionPanel(displayFrame: display, screen: nil)
            defer { panel.close() }
            let view = RegionSelectionView(size: display.size, visible: safe, scale: 2,
                                           state: CaptureProgress(tool: tool, video: format))
            panel.contentView = view
            var results = [CGRect]()
            view.onConfirm = { rect, _ in results.append(rect) }
            for start: CGPoint in [CGPoint(x: 150, y: 895), CGPoint(x: 150, y: 20)] {
                view.clear()
                try drag(view, from: start, to: CGPoint(x: 450, y: 625))
                XCTAssertTrue(safe.contains(view.bar.frame))
                view.confirmSelection()
            }
            XCTAssertEqual(results, [CGRect(x: 150, y: 625, width: 300, height: 270),
                                     CGRect(x: 150, y: 20, width: 300, height: 605)])
        }
    }
}

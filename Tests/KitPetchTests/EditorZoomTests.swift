import SwiftUI
import XCTest
@testable import KitPetch

final class EditorZoomTests: XCTestCase {
    func testNativePixelsAndAnchorSurviveContinuousZoom() {
        let viewport = CGSize(width: 800, height: 500)
        let pixels = CGSize(width: 2400, height: 1800)
        let native = EditorZoomLayout(pixels: pixels, viewport: viewport, density: 2, level: 1)
        XCTAssertEqual(native.image.size, CGSize(width: 1200, height: 900))
        let cursor = CGPoint(x: 242, y: 127)
        let anchor = native.imageAnchor(at: CGPoint(x: cursor.x + 125, y: cursor.y + 70))
        for level: CGFloat in [1.12, 1.33, 2, 4, 8] {
            let next = EditorZoomLayout(pixels: pixels, viewport: viewport, density: 2, level: level)
            let origin = next.offset(keeping: anchor, at: cursor)
            let visible = next.imageAnchor(at: CGPoint(x: cursor.x + origin.x, y: cursor.y + origin.y))
            XCTAssertEqual(visible.x, anchor.x, accuracy: 0.0001)
            XCTAssertEqual(visible.y, anchor.y, accuracy: 0.0001)
        }
    }

    func testLimitsPreserveFitForLongScreenshotsAndCenterSmallImages() {
        XCTAssertEqual(EditorZoomLayout.pinched(from: 0.02, by: -0.2, fit: 0.02), 0.02)
        XCTAssertEqual(EditorZoomLayout.pinched(from: 0.02, by: 0.5, fit: 0.02), 0.03, accuracy: 0.0001)
        XCTAssertEqual(EditorZoomLayout.pinched(from: 0.2, by: -1, fit: 0.8), 0.1)
        XCTAssertEqual(EditorZoomLayout.pinched(from: 6, by: 1, fit: 1), 8)
        XCTAssertEqual(EditorZoomLayout.pinched(from: 2, by: .nan, fit: 1), 2)
        let layout = EditorZoomLayout(pixels: CGSize(width: 240, height: 120),
                                      viewport: CGSize(width: 800, height: 600), density: 1, level: 0.5)
        XCTAssertEqual(layout.image, CGRect(x: 340, y: 270, width: 120, height: 60))
        XCTAssertEqual(layout.offset(keeping: .zero, at: CGPoint(x: 10, y: 5)), .zero)
    }

    @MainActor func testPinchUpdatesPreviewOnlyAndResetsAfterCrop() throws {
        _ = NSApplication.shared
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 1200, height: 800, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = StillFormat.image(try XCTUnwrap(bitmap.makeImage()), logicalSize: CGSize(width: 600, height: 400))
        var doc = EditorDocument(image: image)
        var zoom: CGFloat?
        let viewport = EditorViewport(frame: CGRect(x: 0, y: 0, width: 700, height: 520))
        let stage = EditorCanvas(document: Binding(get: { doc }, set: { doc = $0 }),
                                 selected: .constant(nil), brush: EditorBrush(tool: .select),
                                 zoom: Binding(get: { zoom }, set: { zoom = $0 }), fit: 1, displayScale: 2,
                                 editText: { _ in XCTFail("Unexpected text edit") })
        viewport.update(stage)
        viewport.layoutSubtreeIfNeeded()
        XCTAssertTrue(viewport.gestureRecognizers.contains { $0 is NSMagnificationGestureRecognizer })
        let point = CGPoint(x: 260, y: 190)
        func sourcePoint() -> CGPoint {
            let origin = viewport.contentView.bounds.origin
            let inside = viewport.surface.convert(CGPoint(x: point.x + origin.x, y: point.y + origin.y),
                                                  from: viewport.contentView)
            return CGPoint(x: inside.x / viewport.surface.bounds.width, y: inside.y / viewport.surface.bounds.height)
        }
        let anchor = sourcePoint()
        viewport.magnify(phase: .began, delta: 0, location: point)
        viewport.magnify(phase: .changed, delta: 0.5, location: point)
        viewport.magnify(phase: .changed, delta: 1, location: point)
        viewport.magnify(phase: .ended, delta: 0, location: point)
        XCTAssertEqual(zoom, 2)
        XCTAssertEqual(viewport.surface.bounds.size, CGSize(width: 1200, height: 800))
        XCTAssertEqual(sourcePoint().x, anchor.x, accuracy: 0.002)
        XCTAssertEqual(sourcePoint().y, anchor.y, accuracy: 0.002)
        XCTAssertFalse(doc.canUndo)
        XCTAssertTrue(doc.state.marks.isEmpty)
        viewport.surface.stage?.brush.tool = .pen
        let cursor = viewport.contentView.convert(CGPoint(x: point.x + viewport.contentView.bounds.minX,
                                                          y: point.y + viewport.contentView.bounds.minY), to: nil)
        for eventType in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: eventType, location: cursor, modifierFlags: [],
                                                         timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0,
                                                         clickCount: 1, pressure: 1))
            if eventType == .leftMouseDown { viewport.surface.mouseDown(with: event) }
            else { viewport.surface.mouseUp(with: event) }
        }
        let dot = try XCTUnwrap(doc.state.marks.first)
        XCTAssertEqual(dot.a.x, anchor.x * 1200, accuracy: 1)
        XCTAssertEqual(dot.a.y, anchor.y * 800, accuracy: 1)
        doc.undo()
        XCTAssertTrue(doc.state.marks.isEmpty)
        doc.crop(to: CGRect(x: 5, y: 10, width: 601, height: 403))
        zoom = nil
        viewport.update(stage)
        XCTAssertEqual(viewport.surface.bounds.size, CGSize(width: 300.5, height: 201.5))
        XCTAssertEqual(viewport.contentView.bounds.origin, .zero)
    }
}

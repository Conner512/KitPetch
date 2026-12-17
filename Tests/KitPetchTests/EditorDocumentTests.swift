import AppKit
import SwiftUI
import XCTest
@testable import KitPetch

final class EditorDocumentTests: XCTestCase {
    /// Synthetic image with a red top half, blue bottom half and a single green detail.
    private func fixture() throws -> EditorDocument {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 16, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
                                        space: CGColorSpaceCreateDeviceRGB(),
                                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 6, width: 16, height: 6))
        ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 6))
        ctx.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 4, y: 9, width: 1, height: 1))
        let pixels = try XCTUnwrap(ctx.makeImage())
        return EditorDocument(image: NSImage(cgImage: pixels, size: CGSize(width: 8, height: 6)))
    }

    private func exported(_ document: EditorDocument) throws -> NSBitmapImageRep {
        let image = try XCTUnwrap(document.flattened())
        let cg = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let data = try XCTUnwrap(NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]))
        return try XCTUnwrap(NSBitmapImageRep(data: data))
    }

    private func pixel(_ image: NSBitmapImageRep, x: Int, fromBottom y: Int) throws -> NSColor {
        try XCTUnwrap(image.colorAt(x: x, y: image.pixelsHigh - y - 1)?.usingColorSpace(.deviceRGB))
    }

    func testSolidRedactionIsOpaqueAfterOverlappingMosaicAndCrop() throws {
        var doc = try fixture()
        let mask = EditorMark(kind: .solid, a: CGPoint(x: 6.7, y: 10.6),
                              b: CGPoint(x: 3.2, y: 8.4), ink: .black, weight: 1)
        doc.put(mask)
        doc.put(EditorMark(kind: .mosaic, a: CGPoint(x: 0, y: 6),
                           b: CGPoint(x: 10, y: 12), ink: .black, weight: 3))
        doc.crop(to: CGRect(x: 2, y: 6, width: 10, height: 6))
        let png = try exported(doc)
        XCTAssertEqual(png.pixelsWide, 10)
        XCTAssertEqual(png.pixelsHigh, 6)
        for x in 1...4 {
            for y in 2...4 {
                let value = try pixel(png, x: x, fromBottom: y)
                XCTAssertEqual(value.alphaComponent, 1)
                XCTAssertEqual(value.redComponent + value.greenComponent + value.blueComponent, 0, accuracy: 0.01)
            }
        }
        XCTAssertGreaterThan(try pixel(png, x: 8, fromBottom: 1).redComponent, 0.95)
    }

    func testMosaicSamplesCorrectPartOfImageAndObscuresDetail() throws {
        var doc = try fixture()
        let before = try exported(doc)
        XCTAssertGreaterThan(try pixel(before, x: 4, fromBottom: 9).greenComponent, 0.95)
        doc.put(EditorMark(kind: .mosaic, a: CGPoint(x: 0, y: 6),
                           b: CGPoint(x: 12, y: 12), ink: .black, weight: 6))
        let after = try exported(doc)
        let covered = try pixel(after, x: 4, fromBottom: 9)
        XCTAssertGreaterThan(covered.redComponent, 0.7)
        XCTAssertLessThan(covered.greenComponent, 0.3)
        XCTAssertGreaterThan(try pixel(after, x: 4, fromBottom: 2).blueComponent, 0.95)
    }

    func testCropUsesSourcePixelsAndUndoRedoPreserveOriginal() throws {
        var doc = try fixture()
        let full = doc.state
        XCTAssertFalse(doc.canUndo)
        doc.crop(to: CGRect(x: 2, y: 6, width: 12, height: 6))
        let crop = doc.state
        XCTAssertEqual(try XCTUnwrap(doc.flattened()).size, CGSize(width: 6, height: 3))
        XCTAssertGreaterThan(try pixel(exported(doc), x: 2, fromBottom: 3).greenComponent, 0.95)
        doc.crop(to: CGRect(x: 4, y: 3, width: 5, height: 7))
        XCTAssertEqual(doc.state.crop, CGRect(x: 4, y: 6, width: 5, height: 4))
        doc.undo()
        XCTAssertEqual(doc.state, crop)
        doc.undo()
        XCTAssertEqual(doc.state, full)
        XCTAssertFalse(doc.canUndo)
        doc.redo()
        XCTAssertEqual(doc.state, crop)
        let mark = EditorMark(kind: .solid, a: CGPoint(x: 3, y: 8),
                              b: CGPoint(x: 6, y: 11), ink: .black, weight: 1)
        doc.put(mark)
        XCTAssertFalse(doc.canRedo)
        XCTAssertLessThan(try pixel(exported(doc), x: 2, fromBottom: 3).greenComponent, 0.05)
        doc.undo()
        XCTAssertGreaterThan(try pixel(exported(doc), x: 2, fromBottom: 3).greenComponent, 0.95)
    }

    func testBlurUsesOnlySelectedPixelsAndHonorsChangesToRedactions() throws {
        var doc = try fixture()
        doc.put(EditorMark(kind: .blur, a: CGPoint(x: 12, y: 12),
                           b: CGPoint(x: 0, y: 6), ink: .black, weight: 1.5))
        let blurred = try exported(doc)
        let center = try pixel(blurred, x: 4, fromBottom: 9)
        let neighbor = try pixel(blurred, x: 5, fromBottom: 9)
        XCTAssertGreaterThan(center.redComponent, 0.7)
        XCTAssertLessThan(center.greenComponent, 0.5)
        XCTAssertGreaterThan(neighbor.greenComponent, 0.01)
        XCTAssertGreaterThan(try pixel(blurred, x: 4, fromBottom: 5).blueComponent, 0.98)

        // A cached blur must not carry the protected green pixel outside the new mask.
        doc.put(EditorMark(kind: .solid, a: CGPoint(x: 4, y: 9),
                           b: CGPoint(x: 5, y: 10), ink: .black, weight: 1))
        let protected = try exported(doc)
        let black = try pixel(protected, x: 4, fromBottom: 9)
        XCTAssertEqual(black.alphaComponent, 1)
        XCTAssertLessThan(black.redComponent + black.greenComponent + black.blueComponent, 0.01)
        XCTAssertLessThan(try pixel(protected, x: 5, fromBottom: 9).greenComponent, neighbor.greenComponent)
        doc.undo()
        XCTAssertEqual(try pixel(exported(doc), x: 5, fromBottom: 9).greenComponent,
                       neighbor.greenComponent, accuracy: 0.01)
    }

    func testShapesExportAndHitTestTheirActualGeometry() throws {
        var doc = try fixture()
        let a = CGPoint(x: 2, y: 2), b = CGPoint(x: 14, y: 10)
        let ellipse = EditorMark(kind: .ellipse, a: b, b: a, ink: .white, weight: 2)
        let center = CGPoint(x: 8, y: 6)
        XCTAssertFalse(ellipse.contains(center, tolerance: 0))
        XCTAssertTrue(ellipse.contains(CGPoint(x: 2, y: 6), tolerance: 0))
        XCTAssertFalse(ellipse.contains(a, tolerance: 0))
        doc.put(ellipse)
        let ring = try exported(doc)
        let initial = try exported(fixture())
        XCTAssertGreaterThan(try pixel(ring, x: 2, fromBottom: 6).greenComponent, 0.8)
        XCTAssertEqual(try pixel(ring, x: 8, fromBottom: 6).greenComponent,
                       try pixel(initial, x: 8, fromBottom: 6).greenComponent, accuracy: 0.01)

        let filled = EditorMark(kind: .filledRect, a: a, b: b, ink: .white, weight: 1)
        XCTAssertTrue(filled.contains(center, tolerance: 0))
        doc.put(filled)
        XCTAssertGreaterThan(try pixel(exported(doc), x: 8, fromBottom: 6).greenComponent, 0.99)
        doc.undo()
        XCTAssertEqual(doc.state.marks, [ellipse])

        let line = EditorMark(kind: .line, a: CGPoint(x: 1, y: 6), b: CGPoint(x: 13, y: 6),
                              ink: .black, weight: 2)
        doc.put(line)
        XCTAssertTrue(line.contains(center, tolerance: 0))
        XCTAssertFalse(line.contains(b, tolerance: 0))
        XCTAssertLessThan(try pixel(exported(doc), x: 8, fromBottom: 6).redComponent, 0.01)
    }

    func testWideBlurClampsToATinyCropAndSinglePointBrushPaintsADot() throws {
        var doc = try fixture()
        doc.put(EditorMark(kind: .blur, a: .zero, b: .init(x: 16, y: 12), ink: .red, weight: 40))
        doc.crop(to: .init(x: 1, y: 6, width: 6, height: 3))
        let blurred = try exported(doc)
        // No blue or green detail from the discarded rows may re-enter the crop.
        let expected = try pixel(exported(fixture()), x: 2, fromBottom: 6)
        for y in 0..<3 {
            let value = try pixel(blurred, x: 1, fromBottom: y)
            XCTAssertEqual(value.redComponent, expected.redComponent, accuracy: 0.02)
            XCTAssertEqual(value.greenComponent, expected.greenComponent, accuracy: 0.02)
            XCTAssertEqual(value.blueComponent, expected.blueComponent, accuracy: 0.02)
        }
        let point = CGPoint(x: 3, y: 7)
        doc.put(EditorMark(kind: .pen([]), a: point, b: point, ink: .black, weight: 4))
        XCTAssertLessThan(try pixel(exported(doc), x: 2, fromBottom: 1).redComponent, 0.01)
    }

    /// Exercise the editor surface directly. No events are sent to the system.
    @MainActor func testPenGestureMoveAndNumberingOnAScaledCanvas() async throws {
        _ = NSApplication.shared
        var doc = try fixture()
        var selected: UUID?
        let surface = EditorSurface(frame: CGRect(x: 0, y: 0, width: 160, height: 120))
        surface.stage = EditorCanvas(document: Binding(get: { doc }, set: { doc = $0 }),
                                     selected: Binding(get: { selected }, set: { selected = $0 }),
                                     brush: EditorBrush(tool: .pen, ink: .white, width: 1),
                                     editText: { _ in XCTFail("Unexpected text editor") })
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y),
                                            modifierFlags: [], timestamp: 0, windowNumber: 0,
                                            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        surface.mouseDown(with: try mouse(.leftMouseDown, 20, 30))
        surface.mouseDragged(with: try mouse(.leftMouseDragged, 70, 90))
        surface.mouseUp(with: try mouse(.leftMouseUp, 120, 30))
        let stroke = try XCTUnwrap(doc.state.marks.first)
        XCTAssertEqual(stroke.kind, .pen([CGPoint(x: 7, y: 9)]))
        XCTAssertTrue(stroke.contains(CGPoint(x: 7, y: 9), tolerance: 0))
        XCTAssertFalse(stroke.contains(CGPoint(x: 7, y: 3), tolerance: 0))
        XCTAssertGreaterThan(try pixel(exported(doc), x: 7, fromBottom: 8).greenComponent, 0.8)
        surface.stage?.brush.tool = .select
        surface.mouseDown(with: try mouse(.leftMouseDown, 70, 90))
        surface.mouseUp(with: try mouse(.leftMouseUp, 80, 80))
        XCTAssertEqual(doc.state.marks.first?.kind, .pen([CGPoint(x: 8, y: 8)]))
        doc.undo()
        XCTAssertEqual(doc.state.marks, [stroke])
        doc.undo()
        XCTAssertFalse(doc.canUndo)

        surface.stage?.brush.tool = .number
        surface.stage?.brush.ink = .black
        surface.stage?.brush.numberSize = 5
        for x in [CGFloat(5), 155] {
            let index = doc.state.nextNumber
            surface.mouseDown(with: try mouse(.leftMouseDown, x, 60))
            surface.mouseUp(with: try mouse(.leftMouseUp, x, 60))
            let badge = try XCTUnwrap(doc.state.marks.last)
            XCTAssertEqual(badge.kind, .number(index))
            XCTAssertEqual(badge.bounds.width, 10)
            XCTAssertTrue(doc.state.crop.contains(badge.bounds))
        }
        XCTAssertEqual(doc.state.nextNumber, 3)
        doc.undo()
        XCTAssertEqual(doc.state.nextNumber, 2)
        XCTAssertLessThan(try pixel(exported(doc), x: 2, fromBottom: 7).redComponent, 0.1)
        doc.redo()
        XCTAssertEqual(doc.state.nextNumber, 3)
    }
}

import AppKit
import SwiftUI
import XCTest
@testable import KitPetch

final class EditorCompositionTests: XCTestCase {
    private func photo(_ color: NSColor, _ width: Int, _ height: Int,
                       detail: (CGContext) -> Void = { _ in }) throws -> EditorPhoto {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(color.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        detail(ctx)
        return EditorPhoto(pixels: try XCTUnwrap(ctx.makeImage()))
    }

    private func base() throws -> EditorDocument {
        let pixels = try photo(.blue, 80, 60).pixels
        return EditorDocument(image: StillFormat.image(pixels, logicalSize: CGSize(width: 40, height: 30)))
    }

    private func exported(_ document: EditorDocument) throws -> NSBitmapImageRep {
        let image = try XCTUnwrap(document.flattened())
        let png = try XCTUnwrap(StillFormat.losslessPNG(from: image))
        return try XCTUnwrap(NSBitmapImageRep(data: png))
    }

    private func pixel(_ bitmap: NSBitmapImageRep, _ x: Int, _ y: Int) throws -> NSColor {
        try XCTUnwrap(bitmap.colorAt(x: x, y: bitmap.pixelsHigh - y - 1)?.usingColorSpace(.sRGB))
    }

    func testCroppedHighlightCanBeExtendedOntoJoinedImage() throws {
        for style in EditorHighlightStyle.allCases {
            var doc = try base()
            let original = EditorMark(kind: .highlight, a: CGPoint(x: 70, y: 50), b: CGPoint(x: 20, y: 10),
                                      ink: .red, weight: 1, highlightStyle: style, highlightOpacity: 0.55)
            doc.put(original)
            doc.crop(to: CGRect(x: 0, y: 0, width: 40, height: 60))
            try doc.insert([photo(.white, 40, 60)], placement: .right)
            var region = try XCTUnwrap(doc.state.marks.first { $0.id == original.id })
            XCTAssertEqual(region.bounds, CGRect(x: 20, y: 10, width: 20, height: 40))
            let before = try pixel(exported(doc), 55, 30)
            region.b.x = 65
            doc.put(region)
            let after = try pixel(exported(doc), 55, 30)
            if style == .spotlight {
                XCTAssertLessThan(before.redComponent, 0.8)
                XCTAssertGreaterThan(after.redComponent, 0.95)
            } else {
                XCTAssertGreaterThan(before.greenComponent, 0.95)
                XCTAssertLessThan(after.greenComponent, 0.8)
            }
            doc.undo()
            XCTAssertEqual(try pixel(exported(doc), 55, 30), before)
            doc.undo()
            XCTAssertEqual(doc.state.marks, [original])
        }
    }

    func testOverlayBatchIsOneEditAndReorderingAffectsTheExport() throws {
        var doc = try base()
        let initial = doc.state
        let group = try [photo(.red, 32, 24), photo(.green, 32, 24)]
        let top = try doc.insert(group, placement: .overlay)
        let inserted = doc.state
        XCTAssertEqual(inserted.photos.count, 2)
        XCTAssertEqual(inserted.photos.last?.id, top)
        XCTAssertEqual(inserted.crop, initial.crop)
        let image = try exported(doc)
        XCTAssertGreaterThan(try pixel(image, 40, 30).greenComponent, 0.95)
        XCTAssertGreaterThan(try pixel(image, 26, 40).redComponent, 0.95)
        XCTAssertGreaterThan(try pixel(image, 4, 4).blueComponent, 0.95)
        doc.undo()
        XCTAssertEqual(doc.state, initial)
        XCTAssertFalse(doc.canUndo)
        doc.redo()
        XCTAssertEqual(doc.state, inserted)
        doc.reorderPhoto(top, front: false)
        XCTAssertGreaterThan(try pixel(exported(doc), 40, 30).redComponent, 0.95)
        doc.undo()
        XCTAssertEqual(doc.state, inserted)
        doc.delete(id: top)
        XCTAssertEqual(doc.state.photos.count, 1)
        XCTAssertGreaterThan(try pixel(exported(doc), 40, 30).redComponent, 0.95)
    }

    func testJoinsPreserveOrderNativePixelsAndRetinaDensity() throws {
        var doc = try base()
        try doc.insert([photo(.red, 12, 20), photo(.green, 8, 30)], placement: .right)
        let horizontal = doc.state
        XCTAssertEqual(horizontal.crop, CGRect(x: 0, y: 0, width: 100, height: 60))
        try doc.insert([photo(.white, 50, 10)], placement: .below)
        let combined = doc.state
        XCTAssertEqual(combined.crop, CGRect(x: 0, y: -10, width: 100, height: 70))
        XCTAssertEqual(try XCTUnwrap(doc.flattened()).size, CGSize(width: 50, height: 35))
        let image = try exported(doc)
        XCTAssertEqual(image.pixelsWide, 100)
        XCTAssertEqual(image.pixelsHigh, 70)
        XCTAssertGreaterThan(try pixel(image, 79, 69).blueComponent, 0.95)
        XCTAssertGreaterThan(try pixel(image, 80, 69).redComponent, 0.95)
        XCTAssertGreaterThan(try pixel(image, 91, 50).redComponent, 0.95)
        XCTAssertGreaterThan(try pixel(image, 92, 40).greenComponent, 0.95)
        XCTAssertEqual(try pixel(image, 92, 39).alphaComponent, 0)
        XCTAssertGreaterThan(try pixel(image, 49, 0).redComponent, 0.95)
        XCTAssertEqual(try pixel(image, 50, 0).alphaComponent, 0)
        doc.undo()
        XCTAssertEqual(doc.state, horizontal)
        doc.redo()
        XCTAssertEqual(doc.state, combined)
    }

    func testRejectedJoinDoesNotLeavePartialPhotosOrUndoHistory() throws {
        var doc = try base()
        let initial = doc.state
        let strip = try photo(.green, 3_000, 2)
        XCTAssertThrowsError(try doc.insert(Array(repeating: strip, count: 13), placement: .overlay))
        XCTAssertThrowsError(try doc.insert(Array(repeating: strip, count: 11), placement: .right))
        XCTAssertEqual(doc.state, initial)
        XCTAssertFalse(doc.canUndo)
    }

    func testExtendingACropNeverRestoresDiscardedBasePhotosOrAnnotations() throws {
        var doc = try base()
        try doc.insert([photo(.red, 40, 30)], placement: .overlay)
        doc.put(EditorMark(kind: .filledRect, a: CGPoint(x: 40, y: 48), b: CGPoint(x: 60, y: 52),
                           ink: .green, weight: 1))
        doc.crop(to: CGRect(x: 20, y: 30, width: 24, height: 24))
        try doc.insert([photo(.clear, 20, 24)], placement: .right)
        try doc.insert([photo(.clear, 44, 20)], placement: .below)
        let image = try exported(doc)
        XCTAssertGreaterThan(try pixel(image, 2, 23).redComponent, 0.95)
        XCTAssertGreaterThan(try pixel(image, 2, 42).blueComponent, 0.95)
        XCTAssertGreaterThan(try pixel(image, 22, 40).greenComponent, 0.5)
        for y in 0..<44 {
            for x in 0..<44 where x >= 24 || y < 20 {
                XCTAssertEqual(try pixel(image, x, y).alphaComponent, 0)
            }
        }
    }

    func testFiltersReadInsertedPixelsAndCannotBleedProtectedDetail() throws {
        let red = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
        let clean = try photo(red, 40, 30)
        let layer = try photo(red, 40, 30) { ctx in
            ctx.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
            ctx.fill(CGRect(x: 18, y: 13, width: 4, height: 4))
        }
        for kind in [EditorMark.Kind.blur, .mosaic] {
            var doc = try base()
            doc.put(EditorMark(kind: kind, a: CGPoint(x: 20, y: 15), b: CGPoint(x: 60, y: 45),
                               ink: .black, weight: 4))
            // Prime the original-only blur cache before placing a layer.
            XCTAssertGreaterThan(try pixel(exported(doc), 40, 30).blueComponent, 0.95)
            try doc.insert([layer], placement: .overlay)
            XCTAssertGreaterThan(try pixel(exported(doc), 26, 20).redComponent, 0.95)
            doc.put(EditorMark(kind: .solid, a: CGPoint(x: 38, y: 28), b: CGPoint(x: 42, y: 32),
                               ink: .black, weight: 1))
            let image = try exported(doc)
            let center = try pixel(image, 40, 30)
            XCTAssertEqual(center.alphaComponent, 1)
            XCTAssertLessThan(center.redComponent + center.greenComponent + center.blueComponent, 0.01)
            // Replacing the protected detail must not change any displayed
            // pixel, regardless of the display profile or filter kernel.
            var reference = doc
            var replacement = try XCTUnwrap(reference.state.photos.first)
            replacement.kind = .image(clean)
            reference.put(replacement)
            let control = try exported(reference)
            let actual = try XCTUnwrap(image.bitmapData)
            let expected = try XCTUnwrap(control.bitmapData)
            XCTAssertEqual(image.bitsPerPixel, control.bitsPerPixel)
            for row in 0..<image.pixelsHigh {
                let count = image.pixelsWide * image.bitsPerPixel / 8
                let a = Data(bytes: actual + row * image.bytesPerRow, count: count)
                let b = Data(bytes: expected + row * control.bytesPerRow, count: count)
                XCTAssertEqual(a, b, "Protected pixels affected \(kind) at row \(row)")
            }
        }
    }

    func testClippedMaskDoesNotBleedIntoNewNeighbour() throws {
        for kind in [EditorMark.Kind.blur, .mosaic] {
            var doc = try base()
            doc.put(EditorMark(kind: .solid, a: CGPoint(x: 30, y: 0), b: CGPoint(x: 70, y: 60),
                               ink: .black, weight: 1))
            doc.crop(to: CGRect(x: 0, y: 0, width: 40, height: 60))
            try doc.insert([photo(.red, 40, 60)], placement: .right)
            doc.put(EditorMark(kind: kind, a: CGPoint(x: 40, y: 0), b: CGPoint(x: 80, y: 60),
                               ink: .black, weight: 4))
            let image = try exported(doc)
            XCTAssertLessThan(try pixel(image, 35, 30).blueComponent, 0.01)
            XCTAssertGreaterThan(try pixel(image, 50, 30).redComponent, 0.95)
        }
    }

    func testFiltersKeepTheBackgroundVisibleInTransparentJoinGaps() throws {
        for kind in [EditorMark.Kind.blur, .mosaic] {
            var doc = try base()
            try doc.insert([photo(.red, 24, 12)], placement: .right)
            doc.setBackground(.init(style: .solid(0x00FF00), padding: 2, cornerRadius: 0, shadow: 0))
            doc.put(EditorMark(kind: kind, a: CGPoint(x: 80, y: 0), b: CGPoint(x: 104, y: 48),
                               ink: .black, weight: 4))
            let gap = try pixel(exported(doc), 96, 28)
            XCTAssertEqual(gap.alphaComponent, 1)
            XCTAssertGreaterThan(gap.greenComponent, 0.95)
        }
    }

    /// Exercise the actual editor surface with local events on a cropped,
    /// padded canvas. No window is shown and no system event is posted.
    @MainActor func testDragAndCornerResizeExportAtTheSameCanvasPosition() throws {
        _ = NSApplication.shared
        var doc = try base()
        doc.crop(to: CGRect(x: 10, y: 10, width: 60, height: 40))
        doc.setBackground(.init(style: .solid(0x000000), padding: 5, cornerRadius: 0, shadow: 0))
        let id = try doc.insert([photo(.red, 20, 10)], placement: .overlay)
        var selected: UUID?
        let surface = EditorSurface(frame: CGRect(x: 0, y: 0, width: 240, height: 180))
        surface.stage = EditorCanvas(document: Binding(get: { doc }, set: { doc = $0 }),
                                     selected: Binding(get: { selected }, set: { selected = $0 }),
                                     brush: EditorBrush(tool: .select), editText: { _ in XCTFail() })
        func event(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: 3 * x, y: 3 * y),
                                            modifierFlags: [], timestamp: 0, windowNumber: 0,
                                            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        surface.mouseDown(with: try event(.leftMouseDown, 40, 30))
        surface.mouseDragged(with: try event(.leftMouseDragged, 30, 24))
        surface.mouseUp(with: try event(.leftMouseUp, 30, 24))
        XCTAssertEqual(selected, id)
        XCTAssertEqual(doc.state.photos.first?.bounds, CGRect(x: 20, y: 19, width: 20, height: 10))
        surface.mouseDown(with: try event(.leftMouseDown, 40, 29))
        surface.mouseDragged(with: try event(.leftMouseDragged, 60, 39))
        surface.mouseUp(with: try event(.leftMouseUp, 60, 39))
        XCTAssertEqual(doc.state.photos.first?.bounds, CGRect(x: 20, y: 19, width: 40, height: 20))
        let after = try exported(doc)
        XCTAssertGreaterThan(try pixel(after, 52, 34).redComponent, 0.95)
        XCTAssertGreaterThan(try pixel(after, 41, 16).blueComponent, 0.95)
        doc.undo()
        XCTAssertGreaterThan(try pixel(exported(doc), 52, 34).blueComponent, 0.95)
    }
}

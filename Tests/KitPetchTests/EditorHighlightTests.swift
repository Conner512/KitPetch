import AppKit
import ImageIO
import XCTest
@testable import KitPetch

@MainActor
final class EditorHighlightTests: XCTestCase {
    private let detail = CGRect(x: 32, y: 62, width: 20, height: 20)

    private func fixture(detailColor: NSColor = .white) throws -> EditorDocument {
        let size = CGSize(width: 240, height: 160)
        let ctx = try XCTUnwrap(ShotBackground.bitmap(size, space: CGColorSpace(name: CGColorSpace.sRGB)))
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(origin: .zero, size: size))
        ctx.setFillColor(detailColor.cgColor)
        ctx.fill(detail)
        let image = StillFormat.image(try XCTUnwrap(ctx.makeImage()), logicalSize: CGSize(width: 120, height: 80))
        return EditorDocument(image: image)
    }

    private func png(_ doc: EditorDocument) throws -> Data {
        let image = try XCTUnwrap(doc.flattened())
        XCTAssertEqual(image.representations.count, 1)
        return try XCTUnwrap(image.outputPNG())
    }

    private func bitmap(_ doc: EditorDocument) throws -> NSBitmapImageRep {
        try XCTUnwrap(NSBitmapImageRep(data: png(doc)))
    }

    private func pixel(_ image: NSBitmapImageRep, _ x: Int, _ y: Int) throws -> NSColor {
        try XCTUnwrap(image.colorAt(x: x, y: image.pixelsHigh - 1 - y)?.usingColorSpace(.sRGB))
    }

    private func region(_ rect: CGRect, _ style: EditorHighlightStyle, opacity: CGFloat = 0.45) throws -> EditorMark {
        var brush = EditorBrush(tool: .highlight)
        brush.highlightStyle = style
        brush.highlightOpacity = opacity
        var mark = try XCTUnwrap(brush.mark(at: CGPoint(x: rect.maxX, y: rect.maxY), scale: 2))
        mark.b = rect.origin // Drag backwards, as the canvas does.
        XCTAssertEqual(mark.kind, .highlight)
        XCTAssertEqual(mark.highlightStyle, style)
        XCTAssertEqual(mark.highlightOpacity, opacity)
        XCTAssertEqual(mark.bounds, rect)
        XCTAssertFalse(mark.isMask)
        return mark
    }

    func testHighlighterDotPathAndMovingSamplesUseSourcePixels() throws {
        var doc = try fixture()
        var brush = EditorBrush(tool: .highlighter)
        XCTAssertEqual(brush.highlighterInk, .yellow)
        brush.highlighterWidth = 6
        brush.highlighterOpacity = 0.35
        let start = CGPoint(x: 28, y: 30)
        var mark = try XCTUnwrap(brush.mark(at: start, scale: doc.scale))
        XCTAssertEqual(mark.kind, .highlighter([]))
        XCTAssertEqual(mark.ink, .yellow)
        XCTAssertEqual(mark.weight, 12)
        XCTAssertEqual(mark.highlightOpacity, 0.35)
        XCTAssertTrue(mark.contains(start, tolerance: 0))
        XCTAssertFalse(mark.contains(CGPoint(x: 28, y: 40), tolerance: 0))
        doc.put(mark)
        XCTAssertLessThan(try pixel(bitmap(doc), 28, 30).blueComponent, 0.95)

        let bend = CGPoint(x: 28, y: 100)
        mark.kind = .highlighter([bend])
        mark.b = CGPoint(x: 162, y: 100)
        XCTAssertTrue(mark.contains(CGPoint(x: 28, y: 70), tolerance: 0))
        XCTAssertFalse(mark.contains(CGPoint(x: 100, y: 70), tolerance: 0))
        mark.move(by: CGPoint(x: 50, y: 10))
        XCTAssertEqual(mark.kind, .highlighter([CGPoint(x: 78, y: 110)]))
        XCTAssertFalse(mark.contains(CGPoint(x: 28, y: 70), tolerance: 0))
        XCTAssertTrue(mark.contains(CGPoint(x: 78, y: 70), tolerance: 0))
        doc.put(mark)
        let moved = try bitmap(doc)
        XCTAssertEqual(try pixel(moved, 28, 30).blueComponent, 1, accuracy: 0.01)
        XCTAssertLessThan(try pixel(moved, 78, 70).blueComponent, 0.95)
        XCTAssertEqual(doc.state.marks.count, 1)
    }

    func testFoldingBackOverTheSameStrokeAppliesOpacityOnceAndKeepsDetailVisible() throws {
        var doc = try fixture(detailColor: .black)
        var brush = EditorBrush(tool: .highlighter)
        brush.highlighterInk = .blue
        brush.highlighterOpacity = 0.4
        var stroke = try XCTUnwrap(brush.mark(at: CGPoint(x: 10, y: 72), scale: doc.scale))
        stroke.kind = .highlighter([CGPoint(x: 175, y: 72), CGPoint(x: 82, y: 72)])
        stroke.b = CGPoint(x: 206, y: 72)
        doc.put(stroke)
        let result = try bitmap(doc)
        let single = try pixel(result, 65, 72)
        let repeated = try pixel(result, 120, 72)
        XCTAssertEqual(single.redComponent, repeated.redComponent, accuracy: 0.01)
        XCTAssertLessThan(single.redComponent, 0.95)
        XCTAssertGreaterThan(single.redComponent, 0.3)
        XCTAssertGreaterThan(single.blueComponent, single.redComponent)
        XCTAssertLessThan(try pixel(result, 42, 72).redComponent, single.redComponent - 0.2)
        XCTAssertEqual(try pixel(result, 120, 130).redComponent, 1, accuracy: 0.01)
    }

    func testOverlappingSpotlightsKeepTheirUnionClearAndShareOneDimmingPass() throws {
        var doc = try fixture()
        let left = try region(CGRect(x: 20, y: 30, width: 110, height: 90), .spotlight, opacity: 0.25)
        let right = try region(CGRect(x: 80, y: 40, width: 130, height: 80), .spotlight, opacity: 0.5)
        doc.put(left)
        let one = try png(doc)
        doc.put(right)
        XCTAssertEqual(doc.state.marks.map(\.highlightOpacity), [0.5, 0.5])
        let two = try bitmap(doc)
        for x in [45, 105, 185] {
            XCTAssertEqual(try pixel(two, x, 70).redComponent, 1, accuracy: 0.01)
        }
        // Compare in the exported color space, where 50% opacity need not yield 50% sRGB.
        var control = try fixture()
        control.put(right)
        let singlePass = try pixel(bitmap(control), 8, 12)
        XCTAssertLessThan(singlePass.redComponent, 0.9)
        XCTAssertEqual(try pixel(two, 8, 12), singlePass)
        doc.undo()
        XCTAssertEqual(try png(doc), one)
        XCTAssertEqual(doc.state.marks, [left])
        doc.redo()
        XCTAssertEqual(try pixel(bitmap(doc), 185, 70).redComponent, 1, accuracy: 0.01)
        doc.crop(to: CGRect(x: 20, y: 132, width: 80, height: 20))
        XCTAssertEqual(try pixel(bitmap(doc), 40, 10).redComponent, 1, accuracy: 0.01)
    }

    func testTintOnlyAffectsItsRectangleAndRemainsEditableAfterCrop() throws {
        var doc = try fixture(detailColor: .black)
        var tint = try region(CGRect(x: 22, y: 36, width: 108, height: 82), .tint, opacity: 0.35)
        tint.ink = .red
        doc.put(tint)
        doc.crop(to: CGRect(x: 20, y: 20, width: 160, height: 120))
        let result = try bitmap(doc)
        XCTAssertEqual(result.pixelsWide, 160)
        XCTAssertEqual(result.pixelsHigh, 120)
        XCTAssertEqual(try pixel(result, 132, 50).greenComponent, 1, accuracy: 0.01)
        let inside = try pixel(result, 60, 50)
        XCTAssertLessThan(inside.greenComponent, inside.redComponent)
        XCTAssertGreaterThan(inside.greenComponent, 0.5)
        XCTAssertLessThan(try pixel(result, 22, 52).redComponent, inside.redComponent - 0.2)
        tint.highlightOpacity = 0.7
        doc.put(tint)
        XCTAssertLessThan(try pixel(bitmap(doc), 60, 50).greenComponent, inside.greenComponent - 0.1)
        doc.delete(id: tint.id)
        XCTAssertEqual(try pixel(bitmap(doc), 60, 50).greenComponent, 1, accuracy: 0.01)
    }

    func testHighlightsCannotRevealMaskedPixelsInMagnifierOrEncodedFiles() throws {
        func rendered(_ secret: NSColor, coverFirst: Bool) throws -> Data {
            var doc = try fixture(detailColor: secret)
            let cover = EditorMark(kind: .solid, a: detail.origin, b: CGPoint(x: detail.maxX, y: detail.maxY),
                                   ink: .black, weight: 1)
            if coverFirst { doc.put(cover) }
            let lens = EditorMagnifier(origin: CGPoint(x: 108, y: 20), factor: 2)
            doc.put(EditorMark(kind: .magnifier(lens), a: CGPoint(x: 12, y: 42),
                               b: CGPoint(x: 72, y: 102), ink: .red, weight: 2))
            doc.put(try region(CGRect(x: 10, y: 35, width: 76, height: 80), .spotlight))
            doc.put(try region(CGRect(x: 24, y: 50, width: 48, height: 50), .tint))
            doc.put(EditorMark(kind: .highlighter([]), a: CGPoint(x: 10, y: 72),
                               b: CGPoint(x: 80, y: 72), ink: .yellow, weight: 14))
            if !coverFirst { doc.put(cover) }
            return try png(doc)
        }

        let output = try rendered(.red, coverFirst: true)
        XCTAssertEqual(output, try rendered(.green, coverFirst: true))
        XCTAssertEqual(output, try rendered(.green, coverFirst: false))
        for format in StillFormat.allCases {
            let data = format.encoded(fromPNG: output)
            if format == .heic && data == nil { continue }
            let source = try XCTUnwrap(CGImageSourceCreateWithData(try XCTUnwrap(data) as CFData, nil))
            XCTAssertEqual(CGImageSourceGetCount(source), 1)
            let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil)))
            for (x, y) in [(42, 72), (168, 80)] {
                let c = try pixel(rep, x, y)
                XCTAssertEqual(c.alphaComponent, 1)
                XCTAssertLessThan(c.redComponent + c.greenComponent + c.blueComponent, 0.10, format.title)
            }
        }
    }
}

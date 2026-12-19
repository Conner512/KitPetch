import AppKit
import XCTest
@testable import KitPetch

final class ComparisonWorkspaceTests: XCTestCase {
    private func tile(_ width: Int, _ height: Int, red: Bool = true) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: red ? 1 : 0, green: 0, blue: red ? 0 : 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: height - 5, width: width, height: 5))
        return try XCTUnwrap(context.makeImage())
    }

    @MainActor func testBothSidesShareMagnificationAndTravelButClampToOwnRange() throws {
        let pair = try ComparisonWorkspace(old: tile(900, 800), current: tile(1600, 1200))
        let size = CGSize(width: 400, height: 300)
        func map(_ side: ComparisonWorkspace.Side) -> ComparisonProjection {
            pair.projection(side, size: size, density: 2)
        }
        XCTAssertTrue(pair.linked)
        XCTAssertEqual(map(.history).scale, map(.current).scale)
        pair.zoom(.history, to: 2, size: size, density: 2)
        XCTAssertEqual(map(.current).scale, 1)
        pair.pan(.current, by: CGPoint(x: 300, y: -225), size: size, density: 2)
        XCTAssertEqual(map(.history).pan, CGPoint(x: 125, y: -125))
        XCTAssertEqual(map(.current).pan, CGPoint(x: 300, y: -225))
        pair.pan(.history, by: CGPoint(x: -8000, y: 9000), size: size, density: 2)
        XCTAssertEqual(map(.current).frame.maxX, 400)
        XCTAssertEqual(map(.current).frame.minY, 0)
        XCTAssertEqual(map(.history).frame.maxX, 400)
        XCTAssertEqual(map(.history).frame.minY, 0)
        pair.zoom(.current, to: 3, size: size, density: 2, anchor: CGPoint(x: 50, y: 60))
        XCTAssertEqual(pair.camera(.history).zoom, 3)
        XCTAssertEqual(pair.camera(.current), pair.camera(.history))
    }

    @MainActor func testDisconnectRestoresBothInitialViewsOnlyAndReplacementStartsFresh() throws {
        let session = try ComparisonSession(current: tile(1200, 800), date: Date())
        session.old = try tile(300, 2500)
        let pair = try XCTUnwrap(session.workspace)
        let size = CGSize(width: 400, height: 300)
        let original = ComparisonWorkspace.Side.allCases.map { pair.projection($0, size: size, density: 2).frame }
        let mark = EditorMark(kind: .rect, a: CGPoint(x: 80, y: 56), b: CGPoint(x: 213, y: 173), ink: .red, weight: 4)
        pair.canvas(.history).document.put(mark)
        pair.zoom(.current, to: 2, size: size, density: 2)
        pair.pan(.current, by: CGPoint(x: -300, y: 180), size: size, density: 2)
        XCTAssertEqual(pair.projection(.history, size: size, density: 2).pan.x, 0)
        XCTAssertGreaterThan(pair.projection(.history, size: size, density: 2).pan.y, 0)
        pair.setLinked(false)
        XCTAssertEqual(ComparisonWorkspace.Side.allCases.map { pair.projection($0, size: size, density: 2).frame }, original)
        XCTAssertEqual(pair.document(.history).state.marks, [mark])
        XCTAssertTrue(pair.document(.current).state.marks.isEmpty)
        pair.zoom(.history, to: 3, size: size, density: 2)
        pair.pan(.history, by: CGPoint(x: 7, y: -60), size: size, density: 2)
        XCTAssertEqual(pair.camera(.current), .init())
        XCTAssertEqual(pair.projection(.history, size: size, density: 2).pan.y, -60, accuracy: 0.001)
        pair.setLinked(true)
        XCTAssertEqual(pair.camera(.current), pair.camera(.history))
        pair.setLinked(false)
        session.old = try tile(500, 300)
        let next = try XCTUnwrap(session.workspace)
        XCTAssertFalse(next === pair)
        XCTAssertTrue(next.linked)
        XCTAssertTrue(next.document(.history).state.marks.isEmpty)
        XCTAssertEqual(next.camera(.history), .init())
        session.close()
        XCTAssertNil(session.workspace)
    }

    // Convert a top-left image feature to the AppKit coordinate that the
    // editor actually presents. Each viewport has its own local origin.
    private func feature(_ point: CGPoint, in map: ComparisonProjection) -> CGPoint {
        CGPoint(x: map.frame.minX + point.x * map.scale, y: map.frame.maxY - point.y * map.scale)
    }

    @MainActor func testLinkedWindowAndSidebarKeepTheSameRowsUnderTheMouse() throws {
        let crop = CGRect(x: 0, y: 0, width: 1098, height: 1128)
        let shift = CGPoint(x: 150, y: 302)
        let registration = ComparisonAlignment(scale: 1, offset: shift, overlap: crop)
        let pair = try ComparisonWorkspace(old: tile(3612, 1614), current: tile(1098, 1128),
                                           alignment: registration, order: .init(reference: Date(timeIntervalSince1970: 30),
                                                                                 current: Date(timeIntervalSince1970: 20)))
        let size = CGSize(width: 510, height: 452)
        func map(_ side: ComparisonWorkspace.Side) -> ComparisonProjection {
            pair.projection(side, size: size, density: 2)
        }
        let anchor = CGPoint(x: 140, y: 335)
        let right = map(.current)
        let point = CGPoint(x: (anchor.x - right.frame.minX) / right.scale,
                            y: (right.frame.maxY - anchor.y) / right.scale)
        let old = CGPoint(x: point.x + shift.x, y: point.y + shift.y)
        func verify(_ destination: CGPoint) {
            for p in [feature(old, in: map(.history)), feature(point, in: map(.current))] {
                XCTAssertEqual(p.x, destination.x, accuracy: 0.001)
                XCTAssertEqual(p.y, destination.y, accuracy: 0.001)
            }
        }
        XCTAssertEqual(pair.title(.history), "变更后")
        XCTAssertEqual(right.frame.height, size.height - 28, accuracy: 0.001)
        XCTAssertLessThan(map(.history).frame.minX, 0)
        verify(anchor)
        pair.zoom(.history, to: 1.4, size: size, density: 2, anchor: anchor)
        verify(anchor)
        pair.zoom(.current, to: 1.1, size: size, density: 2, anchor: anchor)
        verify(anchor)
        pair.pan(.current, by: CGPoint(x: 15, y: -25), size: size, density: 2)
        verify(CGPoint(x: 155, y: 310))
        pair.pan(.history, by: CGPoint(x: -30, y: 40), size: size, density: 2)
        verify(CGPoint(x: 125, y: 350))
        pair.setLinked(false)
        for side in ComparisonWorkspace.Side.allCases {
            let frame = map(side).frame
            XCTAssertLessThanOrEqual(frame.width, size.width)
            XCTAssertLessThanOrEqual(frame.height, size.height)
        }
        pair.zoom(.history, to: 2, size: size, density: 2)
        pair.setLinked(true)
        verify(anchor)
        pair.pan(.history, by: CGPoint(x: 10, y: 20), size: size, density: 2)
        verify(CGPoint(x: 150, y: 355))
        pair.zoom(.current, to: nil, size: size, density: 2)
        verify(anchor)
    }

    @MainActor func testLinkedScaleAndNegativeOffsetSurviveEdgePanAndResizing() throws {
        // A half-size reference occupies a rectangle within the current image.
        let overlap = CGRect(x: 180, y: 40, width: 600, height: 480)
        let registration = ComparisonAlignment(scale: 0.5, offset: CGPoint(x: -90, y: -20), overlap: overlap)
        let pair = try ComparisonWorkspace(old: tile(300, 240), current: tile(980, 720), manual: true,
                                           alignment: registration)
        let size = CGSize(width: 380, height: 280)
        let box = EditorMark(kind: .rect, a: CGPoint(x: 12, y: 35), b: CGPoint(x: 39, y: 79), ink: .blue, weight: 4)
        pair.canvas(.history).document.put(box)
        func verify(_ viewport: CGSize, density: CGFloat) {
            let left = pair.projection(.history, size: viewport, density: density)
            let right = pair.projection(.current, size: viewport, density: density)
            XCTAssertEqual(left.scale, right.scale * 2, accuracy: 0.0001)
            for p in [CGPoint.zero, CGPoint(x: 140, y: 212), CGPoint(x: 300, y: 240)] {
                let a = feature(p, in: left)
                let b = feature(CGPoint(x: 2 * p.x + 180, y: 2 * p.y + 40), in: right)
                XCTAssertEqual(a.x, b.x, accuracy: 0.001)
                XCTAssertEqual(a.y, b.y, accuracy: 0.001)
            }
            let center = CGPoint(x: viewport.width / 2, y: viewport.height / 2)
            XCTAssertTrue(left.frame.insetBy(dx: -0.01, dy: -0.01).contains(center))
        }
        verify(size, density: 2)
        pair.zoom(.current, to: 1, size: size, density: 2)
        XCTAssertEqual(pair.camera(.history).zoom, 2)
        pair.zoom(.history, to: 3, size: size, density: 2)
        XCTAssertEqual(pair.camera(.current).zoom, 1.5)
        pair.zoom(.current, to: 8, size: size, density: 2)
        XCTAssertEqual(pair.camera(.current).zoom, 4)
        XCTAssertEqual(pair.camera(.history).zoom, 8)
        for direction in [-1, 1] {
            pair.pan(.history, by: CGPoint(x: 10000 * direction, y: -20000 * direction), size: size, density: 2)
            verify(size, density: 2)
            verify(CGSize(width: 517, height: 463), density: 1)
        }
        XCTAssertEqual(pair.document(.history).state.marks, [box])
        let export = try XCTUnwrap(pair.flattened())
        XCTAssertEqual(export.width, 1280)
        XCTAssertEqual(export.height, 720)
    }

    @MainActor func testInvalidAlignmentRetainsPlainLinkedCamera() throws {
        for shift in [CGFloat.nan, 2000] {
            let alignment = ComparisonAlignment(scale: 1, offset: CGPoint(x: shift, y: 0),
                                                overlap: CGRect(x: 0, y: 0, width: 800, height: 400))
            let pair = try ComparisonWorkspace(old: tile(700, 450), current: tile(800, 400), alignment: alignment)
            XCTAssertNil(pair.alignment)
            pair.zoom(.current, to: 1.75, size: CGSize(width: 350, height: 220), density: 2)
            XCTAssertEqual(pair.camera(.history), pair.camera(.current))
        }
    }

    @MainActor func testOffscreenDragAndAllToolsStayAnchoredToTheirOwnPixels() throws {
        _ = NSApplication.shared
        let pair = try ComparisonWorkspace(old: tile(500, 300), current: tile(500, 300))
        let size = CGSize(width: 430, height: 240)
        let frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let surface = ComparisonPane.Surface(frame: frame)
        window.contentView = surface
        func event(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y), modifierFlags: .option,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        pair.zoom(.current, to: 2, size: size, density: 2)
        surface.update(.init(pair: pair, side: .current, density: 2))
        surface.mouseDown(with: try event(.leftMouseDown, x: 40, y: 45))
        surface.mouseDragged(with: try event(.leftMouseDragged, x: 60, y: 65))
        surface.mouseUp(with: try event(.leftMouseUp, x: 60, y: 65))
        XCTAssertEqual(pair.projection(.history, size: size, density: 2).pan, CGPoint(x: 20, y: 20))
        let tools: [(ComparisonWorkspace.Tool, EditorMark.Kind)] = [
            (.rectangle, .rect), (.ellipse, .ellipse), (.arrow, .arrow), (.mosaic, .mosaic), (.cover, .solid)
        ]
        for (tool, kind) in tools {
            pair.choose(tool)
            surface.update(.init(pair: pair, side: .current, density: 2))
            surface.editor.mouseDown(with: try event(.leftMouseDown, x: 40, y: 45))
            surface.editor.mouseDragged(with: try event(.leftMouseDragged, x: 90, y: 95))
            surface.editor.mouseUp(with: try event(.leftMouseUp, x: 90, y: 95))
            let mark = try XCTUnwrap(pair.document(.current).state.marks.last)
            XCTAssertEqual(mark.kind, kind)
            XCTAssertEqual(mark.a.x, 55, accuracy: 0.0001)
            XCTAssertEqual(mark.a.y, 55, accuracy: 0.0001)
            XCTAssertEqual(mark.b.x, 105, accuracy: 0.0001)
            XCTAssertEqual(mark.b.y, 105, accuracy: 0.0001)
        }
        pair.choose(.text)
        surface.update(.init(pair: pair, side: .history, density: 2))
        surface.editor.mouseDown(with: try event(.leftMouseDown, x: 140, y: 160))
        surface.update(.init(pair: pair, side: .history, density: 2))
        let field = try XCTUnwrap(surface.editor.inlineText?.input)
        field.string = "变化"
        field.didChangeText()
        pair.commitText()
        XCTAssertEqual(pair.document(.history).state.marks.first?.kind, .text("变化"))
        XCTAssertEqual(pair.document(.current).state.marks.count, tools.count)
        pair.undo()
        XCTAssertTrue(pair.document(.history).state.marks.isEmpty)
        pair.redo()
        XCTAssertEqual(pair.document(.history).state.marks.count, 1)
        XCTAssertFalse(window.isVisible)
    }

    @MainActor func testPNGIncludesBothWholeImagesAndOpaqueMasksEvenBeyondViewport() throws {
        let old = try tile(200, 140)
        let new = try tile(150, 80, red: false)
        let pair = ComparisonWorkspace(old: old, current: new)
        let size = CGSize(width: 45, height: 30)
        pair.zoom(.history, to: 8, size: size, density: 1)
        pair.pan(.current, by: CGPoint(x: 1000, y: -1000), size: size, density: 1)
        let cover = EditorMark(kind: .solid, a: CGPoint(x: 98, y: 10), b: CGPoint(x: 150, y: 30), ink: .black, weight: 1)
        pair.canvas(.history).document.put(cover)
        pair.canvas(.current).document.put(cover)
        pair.canvas(.history).document.put(EditorMark(kind: .mosaic, a: .zero, b: CGPoint(x: 180, y: 60),
                                                     ink: .black, weight: 12))
        let pixels = try XCTUnwrap(pair.flattened())
        let png = try XCTUnwrap(StillFormat.pngData(pixels, dpi: nil))
        let file = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        XCTAssertEqual(CGImageSourceGetCount(file), 1)
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(CGImageSourceCreateImageAtIndex(file, 0, nil)))
        func color(_ x: Int, _ y: Int) throws -> NSColor {
            try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
        }
        XCTAssertEqual(bitmap.pixelsWide, 350)
        XCTAssertEqual(bitmap.pixelsHigh, 140)
        // Inspect encoded samples directly. NSColor colorAt may convert via the display profile.
        for x in [15, 240] {
            var samples = [Int](repeating: 0, count: bitmap.samplesPerPixel)
            bitmap.getPixel(&samples, atX: x, y: 2)
            XCTAssertEqual(Array(samples.prefix(3)), [0, 255, 0])
        }
        XCTAssertGreaterThan(try color(15, 18).redComponent, 0.98)
        XCTAssertGreaterThan(try color(240, 18).blueComponent, 0.98)
        XCTAssertEqual(try color(240, 110).alphaComponent, 0)
        for (x, y) in [(120, 120), (320, 60)] {
            let pixel = try color(x, y)
            XCTAssertEqual(pixel.alphaComponent, 1)
            XCTAssertEqual(pixel.brightnessComponent, 0)
        }
        XCTAssertGreaterThan(try XCTUnwrap(NSBitmapImageRep(cgImage: old).colorAt(x: 120, y: 120)).redComponent, 0.98)
        XCTAssertGreaterThan(try XCTUnwrap(NSBitmapImageRep(cgImage: new).colorAt(x: 120, y: 60)).blueComponent, 0.98)
    }
}

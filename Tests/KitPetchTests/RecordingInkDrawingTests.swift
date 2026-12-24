import AppKit
import XCTest
@testable import KitPetch

final class RecordingInkDrawingTests: XCTestCase {
    private let bounds = CGRect(x: 0, y: 0, width: 200, height: 120)
    private let red = CGColor(red: 1, green: 0, blue: 0, alpha: 1)
    private let center = CGPoint(x: 100, y: 60)

    private func bitmap() throws -> CGContext {
        try XCTUnwrap(CGContext(data: nil, width: 200, height: 120, bitsPerComponent: 8,
                                bytesPerRow: 800, space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    }

    private func pixel(_ context: CGContext, x: Int, y: Int) throws -> [UInt8] {
        context.flush()
        let address = try XCTUnwrap(context.data).advanced(by: (119 - y) * 800 + x * 4)
        return Array(UnsafeBufferPointer(start: address.assumingMemoryBound(to: UInt8.self), count: 4))
    }

    func testEveryToolRendersAndTransientMarksDisappear() throws {
        for tool in RecordingInkTool.allCases where tool != .eraser {
            var state = RecordingInkHistory(bounds: bounds)
            state.begin(tool, at: CGPoint(x: 30, y: 20), color: red, weight: 3.5, lifetime: 5,
                        now: 1, label: "端口 1")
            state.move(to: center, now: 1.1)
            let scene = state.drawing(at: 1.1)
            let context = try bitmap()
            let source = try bitmap()
            source.setFillColor(red)
            source.fill(bounds)
            scene.draw(in: context, source: try XCTUnwrap(source.makeImage()))
            context.flush()
            let buffer = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            XCTAssertTrue(stride(from: 3, to: 800 * 120, by: 4).contains { buffer[$0] != 0 }, tool.rawValue)
            XCTAssertEqual(scene.needsSource, [.mosaic, .magnifier].contains(tool))
            state.finish(at: 1.2)
            XCTAssertEqual(state.drawing(at: 1.6).visible, !tool.transient, tool.rawValue)
            XCTAssertEqual(state.drawing(at: 6.3).visible, tool == .mosaic, tool.rawValue)
        }
    }

    @MainActor func testPermanentDefaultAndDurationChangesApplyOnlyToNewStrokes() {
        _ = NSApplication.shared
        let ink = RecordingInkController(frame: bounds, output: RecordingInkOutput())
        defer { ink.close() }
        var history = RecordingInkHistory(bounds: bounds)
        func add(_ tool: RecordingInkTool, at time: TimeInterval) {
            history.begin(tool, at: center, color: red, weight: ink.weight, lifetime: ink.lifetime, now: time)
            history.finish(at: time)
        }

        XCTAssertEqual(ink.lifetime, 0)
        add(.pen, at: 0)
        add(.laser, at: 1)
        XCTAssertEqual(history.drawing(at: 20).marks.map(\.tool), [.pen])

        ink.lifetime = 3
        add(.marker, at: 21)
        add(.mosaic, at: 22)
        ink.lifetime = 0
        XCTAssertEqual(history.drawing(at: 23).marks.map(\.tool), [.pen, .marker, .mosaic])
        XCTAssertEqual(history.drawing(at: 24).marks.map(\.tool), [.pen, .mosaic])
        history.undo()
        XCTAssertEqual(history.drawing(at: 3600).marks.map(\.tool), [.pen])
    }

    func testExpiryStartsAfterStrokeAndOldSnapshotIsStable() throws {
        var state = RecordingInkHistory(bounds: bounds)
        state.begin(.pen, at: center, color: red, weight: 6, lifetime: 3, now: 0)
        let early = state.drawing(at: 5)
        state.move(to: CGPoint(x: 150, y: 60), now: 6)
        state.finish(at: 6)
        XCTAssertEqual(early.marks.first?.points.count, 1)
        let late = state.drawing(at: 8.83)
        let context = try bitmap()
        late.draw(in: context, source: nil)
        XCTAssertEqual(Double(try pixel(context, x: 120, y: 60)[3]), 128, accuracy: 1)
        XCTAssertFalse(state.drawing(at: 9).visible)
        XCTAssertFalse(state.canUndo)
        XCTAssertTrue(early.visible)
    }

    @MainActor func testEraserCursorTracksSizeIndependentlyOfPenAndMarker() {
        _ = NSApplication.shared
        let ink = RecordingInkController(frame: bounds, output: RecordingInkOutput())
        defer { ink.close() }
        XCTAssertEqual(ink.eraserSize, .medium)
        XCTAssertEqual(RecordingEraserSize.allCases.map(\.diameter), [8, 14, 22, 32])
        ink.weight = 2
        ink.tool = .marker
        ink.weight = 6
        ink.tool = .eraser
        for size in RecordingEraserSize.allCases {
            ink.eraserSize = size
            let side = size.diameter + 4 // Two points of padding around the cursor ring.
            XCTAssertEqual(ink.eraserCursor.image.size, CGSize(width: side, height: side))
            XCTAssertEqual(ink.eraserCursor.hotSpot, CGPoint(x: side / 2, y: side / 2))
        }
        ink.tool = .pen
        XCTAssertEqual(ink.weight, 2)
        ink.tool = .marker
        XCTAssertEqual(ink.weight, 6)
        ink.tool = .eraser
        XCTAssertEqual(ink.eraserSize, .extraLarge)
    }

    func testEraserDiameterMatchesCutForTapAndFastDrag() throws {
        var state = RecordingInkHistory(bounds: bounds)
        state.begin(.pen, at: CGPoint(x: 10, y: 60), color: red, weight: 6, lifetime: 0, now: 0)
        state.move(to: CGPoint(x: 190, y: 60), now: 0.1)
        state.finish(at: 0.2)
        for size in RecordingEraserSize.allCases {
            for drag in [false, true] {
                // Neither endpoint of a fast drag hits the line.
                let start = drag ? CGPoint(x: 100, y: 10) : center
                state.begin(.eraser, at: start, color: red, weight: 2, lifetime: 0, now: 1, eraserSize: size)
                if drag { state.move(to: CGPoint(x: 100, y: 110), now: 1.1) }
                state.finish(at: 1.2)
                let canvas = try bitmap()
                state.drawing(at: 2).draw(in: canvas, source: nil)
                let gap = try (60..<140).filter { try pixel(canvas, x: $0, y: 60)[3] < 128 }
                let radius = size.rawValue / 2
                XCTAssertEqual(gap, Array((100 - radius)..<(100 + radius)))
                state.undo()
                let restored = try bitmap()
                state.drawing(at: 2).draw(in: restored, source: nil)
                XCTAssertEqual(try pixel(restored, x: 100, y: 60)[3], 255)
            }
        }
    }

    func testDraggingEraserHitsOnlyStrokesAndUndoRestoresOneGesture() throws {
        var state = RecordingInkHistory(bounds: bounds)
        state.begin(.rectangle, at: CGPoint(x: 10, y: 10), color: red, weight: 2, lifetime: 0, now: 0)
        state.move(to: CGPoint(x: 190, y: 110), now: 0.5)
        state.finish(at: 1)
        for x in [65, 135] {
            state.begin(.step, at: CGPoint(x: x, y: 60), color: red, weight: 3.5, lifetime: 0, now: 1)
            state.finish(at: 1)
        }
        state.begin(.eraser, at: CGPoint(x: 38, y: 60), color: red, weight: 3.5, lifetime: 3, now: 11)
        state.move(to: CGPoint(x: 160, y: 60), now: 11.1)
        state.finish(at: 11.2)
        let partial = state.drawing(at: 12)
        let canvas = try bitmap()
        partial.draw(in: canvas, source: nil)
        for x in [65, 135] {
            XCTAssertEqual(try pixel(canvas, x: x, y: 60)[3], 0)
            XCTAssertGreaterThan(try pixel(canvas, x: x, y: 70)[3], 200)
        }
        XCTAssertEqual(try pixel(canvas, x: 10, y: 60)[3], 255)
        state.undo()
        let restored = state.drawing(at: 12)
        XCTAssertEqual(restored.marks.map(\.label), ["", "1", "2"])
        let full = try bitmap()
        restored.draw(in: full, source: nil)
        for x in [65, 135] { XCTAssertEqual(try pixel(full, x: x, y: 60)[3], 255) }
        state.undo()
        state.begin(.step, at: center, color: red, weight: 3.5, lifetime: 0, now: 12)
        state.finish(at: 12)
        XCTAssertEqual(state.drawing(at: 30).marks.last?.label, "2")
    }

    func testEraserTapCutsAllLayersWithoutChangingTheirTimeouts() throws {
        var state = RecordingInkHistory(bounds: bounds)
        for tool in [RecordingInkTool.marker, .pen] {
            state.begin(tool, at: CGPoint(x: 15, y: 60), color: red, weight: 6,
                        lifetime: tool == .marker ? 0 : 3, now: 1)
            state.move(to: CGPoint(x: 185, y: 60), now: 1.2)
            state.finish(at: 1.4)
        }
        let before = state.drawing(at: 1.5)
        state.begin(.eraser, at: center, color: red, weight: 6, lifetime: 0, now: 2)
        let during = state.drawing(at: 2)
        state.finish(at: 2.1)
        let afterExpiry = state.drawing(at: 5)
        XCTAssertEqual(afterExpiry.marks.map(\.tool), [.marker])
        state.undo()
        let undone = state.drawing(at: 5)
        for (scene, expected) in [(before, 255), (during, 0), (afterExpiry, 0), (undone, 97)] {
            let canvas = try bitmap()
            scene.draw(in: canvas, source: nil)
            XCTAssertEqual(Int(try pixel(canvas, x: 100, y: 60)[3]), expected, accuracy: 1)
            XCTAssertEqual(Int(try pixel(canvas, x: 100, y: 70)[3]), 97, accuracy: 1)
            XCTAssertEqual(Int(try pixel(canvas, x: 106, y: 66)[3]), 97, accuracy: 1)
        }
    }

    func testEraserTurnsDoNotCutDiagonallyAndUndoRestoresOnlyTheLastDrag() throws {
        var state = RecordingInkHistory(bounds: bounds)
        state.begin(.mosaic, at: CGPoint(x: 5, y: 5), color: red, weight: 2, lifetime: 3, now: 0)
        state.move(to: CGPoint(x: 195, y: 115), now: 1)
        state.finish(at: 1)
        state.begin(.eraser, at: CGPoint(x: 20, y: 20), color: red, weight: 2, lifetime: 0, now: 2)
        state.move(to: CGPoint(x: 20, y: 100), now: 2.1)
        state.move(to: CGPoint(x: 180, y: 100), now: 2.2)
        state.move(to: CGPoint(x: 20, y: 100), now: 2.3)
        state.finish(at: 3)
        state.begin(.eraser, at: center, color: red, weight: 2, lifetime: 0, now: 4)
        state.finish(at: 4)
        for expected in [[0, 0, 0], [0, 0, 255], [255, 255, 255]] {
            let canvas = try bitmap()
            state.drawing(at: 10).draw(in: canvas, source: nil)
            XCTAssertEqual(try [(20, 60), (100, 100), (100, 60)].map {
                Int(try pixel(canvas, x: $0.0, y: $0.1)[3])
            }, expected)
            state.undo()
        }
        XCTAssertFalse(state.canUndo)
    }

    func testLocalCutPreservesUnrelatedShapeEdgesAndText() throws {
        for tool in [RecordingInkTool.arrow, .ellipse, .rectangle, .text] {
            var state = RecordingInkHistory(bounds: bounds)
            let start = CGPoint(x: 25, y: 30)
            let end = CGPoint(x: 175, y: tool == .arrow ? 30 : 90)
            state.begin(tool, at: start, color: red, weight: 6, lifetime: 0, now: 1, label: "KitPetch screen")
            state.move(to: end, now: 1.1)
            state.finish(at: 1.2)
            let before = state.drawing(at: 2)
            state.begin(.eraser, at: CGPoint(x: 100, y: 30), color: red, weight: 2, lifetime: 3, now: 3)
            state.finish(at: 3.1)
            let after = state.drawing(at: 4)
            let checkX = tool == .ellipse ? 75 : 35
            for (scene, cut) in [(before, false), (after, true)] {
                let canvas = try bitmap()
                scene.draw(in: canvas, source: nil)
                XCTAssertEqual(try pixel(canvas, x: 100, y: 30)[3], cut ? 0 : 255, tool.rawValue)
                XCTAssertGreaterThan(try pixel(canvas, x: checkX, y: 30)[3], 200, tool.rawValue)
                if tool == .ellipse || tool == .rectangle {
                    XCTAssertEqual(try pixel(canvas, x: 100, y: 60)[3], 0)
                    XCTAssertEqual(try pixel(canvas, x: 100, y: 90)[3], 255)
                }
            }
        }
    }

    func testCompleteEraseAndEmptyEraserGestures() {
        var state = RecordingInkHistory(bounds: bounds)
        func tap(_ tool: RecordingInkTool, at point: CGPoint) {
            state.begin(tool, at: point, color: red, weight: 3.5, lifetime: 0, now: 1)
            state.finish(at: 1)
        }
        tap(.pen, at: center)
        tap(.eraser, at: .zero)
        tap(.eraser, at: center)
        XCTAssertFalse(state.drawing(at: 2).visible)
        XCTAssertFalse(state.canClear)
        XCTAssertTrue(state.canUndo)
        tap(.eraser, at: center)
        state.undo()
        XCTAssertTrue(state.drawing(at: 2).visible)
        state.undo()
        XCTAssertFalse(state.canUndo)
    }

    func testLensSamplesBottomLeftCoordinatesAndCannotRevealMosaic() throws {
        var state = RecordingInkHistory(bounds: bounds)
        let position = CGPoint(x: 83, y: 30)
        let source = try bitmap()
        source.setFillColor(gray: 0, alpha: 1)
        source.fill(bounds)
        source.setFillColor(red)
        source.fill(CGRect(x: 0, y: 0, width: 200, height: 60))
        for masked in [false, true] {
            if masked {
                state.begin(.mosaic, at: position, color: red, weight: 3.5, lifetime: 0, now: 2)
                state.finish(at: 2.1)
            }
            state.begin(.magnifier, at: position, color: red, weight: 3.5, lifetime: 3, now: 3)
            let context = try bitmap()
            state.drawing(at: 3).draw(in: context, source: try XCTUnwrap(source.makeImage()))
            let pixel = try pixel(context, x: 83, y: 30)
            if masked {
                XCTAssertEqual(pixel[0], pixel[1])
                XCTAssertEqual(pixel[3], 255)
            } else {
                XCTAssertEqual(pixel, try self.pixel(source, x: 83, y: 30))
                XCTAssertNotEqual(pixel, try self.pixel(source, x: 83, y: 90))
            }
            state.finish(at: 3.2)
        }
    }

    @MainActor func testShortcutNeverIncludesOrdinaryTypingOrProtectedInput() {
        for flags: NSEvent.ModifierFlags in [[], .shift, .option, [.shift, .option]] {
            XCTAssertNil(RecordingInkController.shortcut(code: 0, flags: flags, secure: false))
        }
        XCTAssertNil(RecordingInkController.shortcut(code: 0, flags: .command, secure: true))
        XCTAssertNil(RecordingInkController.shortcut(code: 65535, flags: .command, secure: false))
        XCTAssertEqual(RecordingInkController.shortcut(code: 8, flags: .command, secure: false), "⌘C")
    }

    func testClickAndShortcutCuesExpireIndependently() {
        var state = RecordingInkHistory(bounds: bounds)
        state.cues = [.init(point: center, time: 5), .init(point: .zero, time: 5, shortcut: "⌘C")]
        XCTAssertEqual(state.drawing(at: 5.1).cues.count, 2)
        XCTAssertEqual(state.drawing(at: 5.6).cues.first?.shortcut, "⌘C")
        XCTAssertFalse(state.drawing(at: 6.3).visible)
    }
}

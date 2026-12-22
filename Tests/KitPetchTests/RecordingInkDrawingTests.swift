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

    func testDraggingEraserHitsOnlyStrokesAndUndoRestoresOneGesture() {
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
        XCTAssertEqual(state.drawing(at: 12).marks.map(\.tool), [.rectangle])
        state.undo()
        XCTAssertEqual(state.drawing(at: 12).marks.map(\.label), ["", "1", "2"])
        state.undo()
        state.begin(.step, at: center, color: red, weight: 3.5, lifetime: 0, now: 12)
        state.finish(at: 12)
        XCTAssertEqual(state.drawing(at: 30).marks.last?.label, "2")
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

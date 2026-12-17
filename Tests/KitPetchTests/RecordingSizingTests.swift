import XCTest
import CoreGraphics
@testable import KitPetch

final class RecordingSizingTests: XCTestCase {
    private let source = CGSize(width: 1600, height: 900)

    func testAspectRatioAndInvalidInputs() throws {
        for format in [RecordingFormat.mp4, .mov] {
            var model = RecordingSizing(.init(sourceSize: source), format: format)
            model.set(.width, text: "1280")
            XCTAssertEqual(model.height, "720")
            model.set(.height, text: "1080")
            XCTAssertEqual(model.width, "1920")
            let valid = model.edit
            for text in ["", "0", "-1", "1001", "2", "4098", "12x", "1.5"] {
                model.set(.width, text: text)
                XCTAssertNotNil(model.error)
                XCTAssertEqual(model.edit, valid)
            }
            model.set(.width, text: "4096")
            XCTAssertNil(model.error)
            XCTAssertEqual(model.height, "2304")
            model.reset()
            XCTAssertTrue(model.edit.isIdentity)
            XCTAssertEqual(try XCTUnwrap(model.resized(to: 75)).outputSize, CGSize(width: 1200, height: 676))
            XCTAssertNil(model.resized(to: 1))
        }
        var gif = RecordingSizing(.init(sourceSize: CGSize(width: 640, height: 320)), format: .gif)
        gif.set(.width, text: "501")
        XCTAssertEqual(gif.height, "251")
        gif.set(.height, text: "960")
        XCTAssertEqual(gif.width, "1920")
        gif.set(.height, text: "961")
        XCTAssertNotNil(gif.error)
        XCTAssertNil(gif.resized(to: 301))
    }

    func testMoveResizeAndRedrawStayInSourcePixels() throws {
        let size = CGSize(width: 800, height: 450)
        let first = RecordingSizing(.init(sourceSize: source), format: .mp4)
        let drawn = first.dragged(.select, from: CGPoint(x: 650, y: 420), to: CGPoint(x: 50, y: 20), in: size)
        XCTAssertEqual(drawn.crop, CGRect(x: 100, y: 40, width: 1200, height: 800))
        var model = RecordingSizing(drawn, format: .mp4)
        model.set(.width, text: "600")
        XCTAssertEqual(model.displayed(in: CGSize(width: 400, height: 225)), CGRect(x: 25, y: 10, width: 300, height: 200))
        let moved = model.dragged(.move, from: CGPoint(x: 70, y: 40), to: CGPoint(x: 880, y: -10), in: size)
        XCTAssertEqual(moved.crop, CGRect(x: 400, y: 0, width: 1200, height: 800))
        XCTAssertEqual(moved.outputSize, CGSize(width: 600, height: 400))
        let resized = model.dragged(.resize(.topLeft), from: CGPoint(x: 50, y: 20),
                                    to: CGPoint(x: 100, y: 50), in: size)
        XCTAssertEqual(resized.crop, CGRect(x: 200, y: 100, width: 1100, height: 740))
        XCTAssertEqual(resized.outputSize, CGSize(width: 550, height: 370))
        for edge in RegionGeometry.Handle.allCases {
            let start = edge.point(in: model.displayed(in: size))
            let r = model.dragged(.resize(edge), from: start, to: CGPoint(x: 930, y: 600), in: size)
            XCTAssertNoThrow(try r.validate(for: source, format: .mp4))
            XCTAssertGreaterThanOrEqual(min(r.crop.height, r.crop.width), 16)
        }
    }

    func testProxyCropAndAppKitMoviePlacementUseSameOrigin() throws {
        let edit = RecordingFrameEdit(sourceSize: source, crop: CGRect(x: 200, y: 50, width: 800, height: 400))
        XCTAssertEqual(edit.movieLayerFrame(in: CGSize(width: 400, height: 200)),
                       CGRect(x: -100, y: -225, width: 800, height: 450))
        let context = try XCTUnwrap(CGContext(data: nil, width: 800, height: 450, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let proxy = try XCTUnwrap(context.makeImage())
        let crop = try XCTUnwrap(edit.croppedPreview(proxy))
        XCTAssertEqual(crop.width, 400)
        XCTAssertEqual(crop.height, 200)
        XCTAssertThrowsError(try edit.render(proxy))
    }
}

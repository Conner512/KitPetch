import CoreGraphics
import CoreText
import XCTest
@testable import KitPetch

final class ScrollIndicatorTests: XCTestCase {
    private let width = 1154, height = 1800, view = 780

    private func bitmap(_ h: Int) throws -> CGContext {
        try XCTUnwrap(CGContext(data: nil, width: width, height: h, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    }

    private func document(dark: Bool = false) throws -> CGImage {
        let ctx = try bitmap(height)
        ctx.setFillColor(gray: dark ? 0.10 : 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = try XCTUnwrap(CTFontCreateUIFontForLanguage(.system, 48, nil))
        for i in 0..<31 {
            let text = NSAttributedString(string: "\(i + 1) · Item \(i * 317 % 1021)  /  Section \(i * 7 % 13)", attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: dark ? 0.85 : 0.2, alpha: 1)
            ])
            ctx.textPosition = CGPoint(x: 18, y: height - 48 - i * 58)
            CTLineDraw(CTLineCreateWithAttributedString(text), ctx)
        }
        // A real thin gray rule and a three-pixel window edge must survive.
        ctx.setFillColor(gray: 0.5, alpha: 1)
        ctx.fill(CGRect(x: width - 31, y: 14, width: 2, height: height - 46))
        ctx.setFillColor(gray: 0.9, alpha: 1)
        ctx.fill(CGRect(x: 0, y: height - 3, width: width, height: 3))
        return try XCTUnwrap(ctx.makeImage())
    }

    private func frame(_ page: CGImage, _ top: Int, indicatorX: Int? = nil, start: Int? = nil) throws -> CGImage {
        let ctx = try bitmap(view)
        ctx.draw(page, in: CGRect(x: 0, y: top + view - height, width: width, height: height))
        if let x = indicatorX {
            let y = start ?? (9 + top * 427 / 1000)
            ctx.setFillColor(gray: 0.5, alpha: 1)
            ctx.addPath(CGPath(roundedRect: CGRect(x: x, y: view - 335 - y, width: 16, height: 335),
                               cornerWidth: 8, cornerHeight: 8, transform: nil))
            ctx.fillPath()
        }
        return try XCTUnwrap(ctx.makeImage())
    }

    private func bytes(_ image: CGImage?) throws -> Data {
        try XCTUnwrap(image?.dataProvider?.data) as Data
    }

    func testNumberedTextWithCroppedThumbAndWindowBorder() throws {
        let page = try document()
        let stitch = ScrollStitcher()
        for top in [0, 50, 114, 198, 302, 414, 540, 680, 820, 957, 1020] {
            let image = try frame(page, top, indicatorX: top == 0 ? nil : width - 4)
            XCTAssertEqual(stitch.append(image, automaticStep: true), .appended)
            XCTAssertEqual(stitch.height, view + top)
        }
        let result = try bytes(stitch.output())
        let residual = (0..<height).filter { result[(($0 + 1) * width - 1) * 4] < 220 }
        XCTAssertEqual(residual.count, 0, "Unexpected gray pixels in the last column")
        XCTAssertEqual(result, try bytes(page))
    }

    func testManualAndAutomaticStepsWithAndWithoutThumb() throws {
        let page = try document()
        for (x, automatic, offsets): (Int?, Bool, [Int]) in [
            (nil, true, [0, 120, 278, 466, 680, 929, 1020]),
            (width - 2, false, [0, 135, 334, 666, 898, 1020]),
            (width - 20, true, [0, 117, 287, 493, 654, 843, 1020])
        ] {
            let stitch = ScrollStitcher()
            for top in offsets {
                let image = try frame(page, top, indicatorX: x)
                XCTAssertEqual(stitch.append(image, automaticStep: automatic), .appended)
            }
            XCTAssertEqual(stitch.height, height)
            XCTAssertEqual(try bytes(stitch.output()), try bytes(page))
        }
    }

    func testDarkMarginAndDifferentVisibilityDuringScrolling() throws {
        let page = try document(dark: true)
        let stitch = ScrollStitcher()
        for (top, visible) in [(0, false), (90, true), (253, true), (399, false), (555, false),
                               (708, true), (868, true), (1020, false)] {
            let image = try frame(page, top, indicatorX: visible ? width - 4 : nil)
            XCTAssertEqual(stitch.append(image), .appended)
        }
        XCTAssertEqual(try bytes(stitch.output()), try bytes(page))
    }

    func testBridgedJoinCleansOnlyItsOwnRowsAndPreservesEarlierOutput() throws {
        let page = try document()
        let stitch = ScrollStitcher()
        let first = try frame(page, 0, indicatorX: width - 4)
        XCTAssertEqual(stitch.append(first), .appended)
        let single = try XCTUnwrap(stitch.output())
        XCTAssertEqual(try bytes(single), try bytes(first))
        let middle = try frame(page, 210, indicatorX: width - 4)
        let last = try frame(page, 450, indicatorX: width - 4)
        XCTAssertEqual(stitch.append(last, through: [middle], automaticStep: true), .appended)
        XCTAssertEqual(stitch.count, 3)
        XCTAssertEqual(try bytes(single), try bytes(first))
        let reference = try bytes(page)
        XCTAssertEqual(try bytes(stitch.output()), Data(reference.prefix((view + 450) * width * 4)))
        for top in [650, 807, 1020] {
            XCTAssertEqual(stitch.append(try frame(page, top, indicatorX: width - 4)), .appended)
        }
        XCTAssertEqual(stitch.append(try frame(page, 1020)), .unchanged)
        XCTAssertEqual(try bytes(stitch.output()), reference)
    }

    func testTwoSeparateGrayShapesOutsideOverlapAreNotOneMovingThumb() throws {
        let page = try document()
        let stitch = ScrollStitcher()
        // Two identical document marks at y=40 and y=790 are never visible
        // together. Their viewport positions alone could look like motion.
        let first = try frame(page, 0, indicatorX: width - 4, start: 40)
        let second = try frame(page, 390, indicatorX: width - 4, start: 400)
        XCTAssertEqual(stitch.append(first), .appended)
        XCTAssertEqual(stitch.append(second), .appended)
        let result = try bytes(stitch.output())
        XCTAssertEqual(Data(result.prefix(view * width * 4)), try bytes(first))
        XCTAssertEqual(Data(result.suffix(view * width * 4)), try bytes(second))
    }

    func testGrayContentMovingWithDocumentOrFixedInWindowIsPreserved() throws {
        let page = try document()
        let stitch = ScrollStitcher()
        let original = try frame(page, 0, indicatorX: width - 4, start: 340)
        XCTAssertEqual(stitch.append(original), .appended)
        for top in [96, 181, 256] {
            let image = try frame(page, top, indicatorX: width - 4, start: 340 - top)
            XCTAssertEqual(stitch.append(image), .appended)
        }
        let pinned = try bytes(stitch.output())
        XCTAssertEqual(Data(pinned.prefix(view * width * 4)), try bytes(original))
        XCTAssertEqual(stitch.append(try frame(page, 128, indicatorX: width - 4, start: 212)), .noMatch)
        XCTAssertEqual(try bytes(stitch.output()), pinned)
        let fixed = ScrollStitcher()
        for top in [0, 92, 164] {
            XCTAssertEqual(fixed.append(try frame(page, top, indicatorX: width - 4, start: 220)), .appended)
        }
        let result = try bytes(fixed.output())
        XCTAssertEqual(result[(300 * width + width - 1) * 4], 128)
        XCTAssertEqual(result[((164 + 470) * width + width - 1) * 4], 128)
    }
}

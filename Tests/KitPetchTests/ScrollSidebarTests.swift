import CoreGraphics
import CoreText
import XCTest
@testable import KitPetch

final class ScrollSidebarTests: XCTestCase {
    private let width = 526, height = 554

    // Sparse labels and repeated folder outlines, rendered into an offscreen
    // bitmap at the original Retina viewport dimensions.
    private func sidebar(_ top: Int, hover: Bool = false, drift: Bool = false, dark: Bool = false,
                         repeated: Bool = false, blank: Bool = false, bar: Bool = false,
                         animation: Int? = nil) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                         bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let font = try XCTUnwrap(CTFontCreateUIFontForLanguage(.system, 27, nil))
        let bg = dark ? 0.13 : 0.98, fg = dark ? 0.98 : 0.23
        func fill(_ gray: CGFloat, x: Int, y: Int, w: Int, h: Int) {
            ctx.setFillColor(gray: gray, alpha: 1)
            ctx.fill(CGRect(x: x, y: height - y - h, width: w, height: h))
        }
        func draw(_ label: String, x: Int, y: Int, gray: CGFloat) {
            let text = NSAttributedString(string: label, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: gray, alpha: 1)
            ])
            ctx.textPosition = CGPoint(x: x, y: height - y - 40)
            CTLineDraw(CTLineCreateWithAttributedString(text), ctx)
        }
        fill(bg, x: 0, y: 0, w: width, h: height)
        let labels = ["SDWAN", "项目", "更新", "NCE", "更新 App", "近期", "Test", "APP", "统计", "配置",
                      "Cloud", "A", "设置", "文件", "工具", "存储", "编辑", "概要", "网络", "选区"]
        let labelCount = animation == nil ? labels.count : 100
        for row in 0..<labelCount {
            let y = row * 64 - top
            guard y + 64 >= 0, y < height else { continue }
            let active = hover && (y..<(y + 64)).contains(height / 2)
            let shade = active ? (dark ? bg + 0.12 : bg - 0.078) : bg
            if active { fill(shade, x: 12, y: y + 2, w: width - 24, h: 60) }
            if blank { continue }
            if active { draw("…", x: 465, y: y, gray: fg) }
            fill(fg, x: 30, y: y + 20, w: 26, h: 22)
            fill(shade, x: 32, y: y + 22, w: 22, h: 18)
            let suffix = animation == nil ? "" : " \(row + 1)"
            draw(repeated ? labels[0] : labels[row % labels.count] + suffix, x: 76, y: y, gray: fg)
        }
        fill(bg, x: 0, y: 0, w: width, h: 72)
        draw("项目", x: 29, y: 8, gray: 0.52)
        if bar { fill(0.38, x: 486, y: top / 3, w: 10, h: 80) }
        if let animation {
            let page = top / 320
            fill(page.isMultiple(of: 2) ? 0.94 : bg, x: 0, y: 0, w: width, h: 72)
            draw("项目 \(page + 1)", x: 29, y: 8, gray: 0.52)
            fill(animation.isMultiple(of: 2) ? 0.78 : 0.87, x: 0, y: height - 72, w: width, h: 72)
            draw("已完成 \(animation) 项", x: 29, y: height - 72, gray: fg)
            fill(animation.isMultiple(of: 2) ? 0.36 : 0.69, x: 482, y: 76 + top / 12, w: 10, h: 90)
            // Alternate integer-aligned and quarter-pixel rasterizations.
            if !animation.isMultiple(of: 2) {
                let data = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
                let stride = width * 4
                for i in 0..<((height - 1) * stride) {
                    data[i] = UInt8((3 * Int(data[i]) + Int(data[i + stride])) / 4)
                }
            }
        }
        if drift {
            let data = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
            for y in 0..<height {
                let level = Int(3 * sin(Double(y) / 53 + Double(top) / 130))
                for offset in (y * width * 4)..<((y + 1) * width * 4) where offset % 4 != 3 {
                    data[offset] = UInt8(clamping: Int(data[offset]) + level)
                }
            }
        }
        return try XCTUnwrap(ctx.makeImage())
    }

    func testFirstWheelStepThroughSparseHoveredSidebar() throws {
        for dark in [false, true] {
            let stitcher = ScrollStitcher()
            XCTAssertEqual(stitcher.append(try sidebar(0, dark: dark)), .appended)
            XCTAssertEqual(stitcher.append(try sidebar(110, hover: true, dark: dark, bar: true)), .appended)
            XCTAssertEqual(stitcher.height, height + 110)
        }
    }

    func testLongSequenceWithRepaintedTextChangingPinnedBarsAndFadingScrollbar() throws {
        let stitcher = ScrollStitcher()
        let steps = [48, 60, 64, 78, 82, 90, 96, 110]
        var top = 0
        for index in 0...24 {
            if index > 0 { top += steps[(index - 1) % steps.count] }
            let image = try sidebar(top, hover: true, animation: index)
            guard stitcher.append(image) == .appended else { return XCTFail("Stopped at frame \(index)") }
            XCTAssertEqual(stitcher.height, height + top)
        }
        XCTAssertEqual(stitcher.append(try sidebar(top, hover: true, animation: 25)), .unchanged)
        XCTAssertEqual(stitcher.output()?.height, height + top)
        XCTAssertEqual(stitcher.count, 25)
    }

    func testRepaintDoesNotAuthorizeReverseOrUnrelatedMovement() throws {
        let stitcher = ScrollStitcher()
        XCTAssertEqual(stitcher.append(try sidebar(170, hover: true, animation: 0)), .appended)
        for top in [110, 820] {
            XCTAssertEqual(stitcher.append(try sidebar(top, hover: true, animation: 1)), .noMatch)
        }
        XCTAssertEqual(stitcher.height, height)
        XCTAssertEqual(stitcher.append(try sidebar(242, hover: true, animation: 1)), .appended)
        XCTAssertEqual(stitcher.height, height + 72)
        let repeated = ScrollStitcher()
        XCTAssertEqual(repeated.append(try sidebar(0, repeated: true, animation: 0)), .appended)
        XCTAssertEqual(repeated.append(try sidebar(110, repeated: true, animation: 1)), .noMatch)
    }

    func testBackgroundDriftDoesNotCopyThePinnedTitleOverBodyText() throws {
        let first = try sidebar(64)
        let next = try sidebar(174)
        // A quiet strip of the pinned title matches the background better
        // than the actual overlap, whose tint has changed by eight levels.
        let stride = width * 4
        var pixels = try XCTUnwrap(next.dataProvider?.data) as Data
        pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for y in 0..<height where !(6...24).contains(y) {
                for i in (y * stride)..<((y + 1) * stride) where i % 4 != 3 {
                    bytes[i] = bytes[i] > 8 ? bytes[i] - 8 : 0
                }
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: pixels as CFData))
        let tinted = try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                           bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
                                           bitmapInfo: next.bitmapInfo, provider: provider, decode: nil,
                                           shouldInterpolate: false, intent: .defaultIntent))
        let stitcher = ScrollStitcher()
        XCTAssertEqual(stitcher.append(first), .appended)
        let reference = try XCTUnwrap(stitcher.output()?.dataProvider?.data) as Data
        XCTAssertEqual(stitcher.append(tinted), .appended)
        XCTAssertEqual(stitcher.height, height + 110)
        let result = try XCTUnwrap(stitcher.output()?.dataProvider?.data) as Data
        // All 72 rows beneath the incoming header must retain original pixels.
        let body = (110 * stride)..<((110 + 72) * stride)
        XCTAssertEqual(result[body], reference[body])
    }

    func testMovingHighlightOverRepeatedIconsAndChangingTint() throws {
        let stitcher = ScrollStitcher()
        let offsets = [45, 155, 239, 299, 423, 533, 585]
        for top in offsets {
            let image = try sidebar(top, hover: true, drift: true)
            XCTAssertEqual(stitcher.append(image), .appended, "offset \(top)")
            XCTAssertEqual(stitcher.height, height + top - 45)
        }
        XCTAssertEqual(stitcher.count, offsets.count)
        XCTAssertEqual(stitcher.output()?.height, height + 540)
    }

    func testClippedIconCannotOutvoteTheFullColumn() throws {
        let stitcher = ScrollStitcher()
        for top in [55, 110, 165] {
            XCTAssertEqual(stitcher.append(try sidebar(top, hover: true)), .appended)
            XCTAssertEqual(stitcher.height, height + top - 55)
        }
    }

    func testStationaryTextWithChangingHoverDoesNotAdvanceOrBlock() throws {
        for hover in [false, true] {
            let stitcher = ScrollStitcher()
            XCTAssertEqual(stitcher.append(try sidebar(45, hover: hover)), .appended)
            XCTAssertEqual(stitcher.append(try sidebar(45, hover: !hover)), .unchanged)
            XCTAssertEqual(stitcher.count, 1)
            XCTAssertEqual(stitcher.append(try sidebar(155, hover: true)), .appended)
            XCTAssertEqual(stitcher.height, height + 110)
        }
    }

    func testUnverifiedMovementKeepsLastAcceptedFrame() throws {
        let stitcher = ScrollStitcher()
        XCTAssertEqual(stitcher.append(try sidebar(155)), .appended)
        XCTAssertEqual(stitcher.append(try sidebar(45, hover: true)), .noMatch)
        XCTAssertEqual(stitcher.append(try sidebar(155, blank: true)), .noMatch)
        XCTAssertEqual(stitcher.count, 1)
        XCTAssertEqual(stitcher.append(try sidebar(265, hover: true)), .appended)
        XCTAssertEqual(stitcher.height, height + 110)
        for blank in [false, true] {
            let ambiguous = ScrollStitcher()
            XCTAssertEqual(ambiguous.append(try sidebar(0, repeated: true, blank: blank)), .appended)
            XCTAssertEqual(ambiguous.append(try sidebar(110, hover: true, repeated: true, blank: blank)), .noMatch)
            XCTAssertEqual(ambiguous.height, height)
        }
    }
}

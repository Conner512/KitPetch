import CoreGraphics
import XCTest
@testable import KitPetch

final class ScrollStitcherTests: XCTestCase {
    typealias Pixel = SIMD4<UInt8>

    private func frame(_ w: Int, _ h: Int, pixel: (Int, Int) -> Pixel) throws -> CGImage {
        var buffer = [Pixel]()
        buffer.reserveCapacity(w * h)
        for y in 0..<h {
            for x in 0..<w { buffer.append(pixel(x, y)) }
        }
        let data = buffer.withUnsafeBytes { Data($0) }
        let provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
        return try XCTUnwrap(CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                                     bytesPerRow: 4 * w, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                     provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    private func bytes(_ image: CGImage?) throws -> Data {
        try XCTUnwrap(image?.dataProvider?.data) as Data
    }

    /// Every row has a unique combination of colors. Sharp, one-pixel
    /// transitions make a flipped axis or subpixel seam fail byte comparison.
    private func pattern(_ x: Int, _ y: Int) -> Pixel {
        Pixel(UInt8(truncatingIfNeeded: y * 43 + x), UInt8(truncatingIfNeeded: y * y + x * 5),
              UInt8(truncatingIfNeeded: y / 5 + x * 19), 255)
    }

    func testOddRetinaOffsetsPreserveAllPixelsAndEarlierSnapshot() throws {
        let stitch = ScrollStitcher()
        XCTAssertNil(stitch.output())
        let w = 327, h = 242
        let start = try frame(w, h, pixel: pattern)
        XCTAssertEqual(stitch.append(start), .appended)
        let snapshot = stitch.output()
        for top in [1, 13, 92, 245, 333, 439] {
            let next = try frame(w, h) { self.pattern($0, $1 + top) }
            XCTAssertEqual(stitch.append(next), .appended, "offset \(top)")
            XCTAssertEqual(stitch.height, h + top)
            XCTAssertEqual(stitch.append(next), .unchanged)
        }
        XCTAssertEqual(stitch.count, 7)
        XCTAssertEqual(try bytes(snapshot), try bytes(start))
        XCTAssertEqual(try bytes(stitch.output()), try bytes(frame(w, h + 439, pixel: pattern)))
    }

    func testStickyChromeAndBlankMarginsAreIncludedOnlyOnce() throws {
        let stitch = ScrollStitcher()
        let w = 240, h = 334, head = 51, foot = 33
        func part(top: Int, rows: Int) throws -> CGImage {
            try frame(w, rows) { x, y in
                if y < head { return self.pattern(x, y + 610) }
                if y >= rows - foot { return self.pattern(x, 829 + rows - y) }
                if x < 50 || x > 138 { return .init(repeating: 255) }
                return self.pattern(x, y + top)
            }
        }
        for top in [0, 71, 133, 246] {
            XCTAssertEqual(stitch.append(try part(top: top, rows: h)), .appended)
        }
        XCTAssertEqual(try bytes(stitch.output()), try bytes(part(top: 0, rows: h + 246)))
    }

    func testRejectsReverseAndUnrelatedFramesWithoutLosingContinuation() throws {
        let stitch = ScrollStitcher()
        func part(_ top: Int) throws -> CGImage { try frame(152, 133) { self.pattern($0, $1 + top) } }
        XCTAssertEqual(stitch.append(try part(100)), .appended)
        XCTAssertEqual(stitch.append(try part(55)), .noMatch)
        XCTAssertEqual(stitch.append(try part(580)), .noMatch)
        XCTAssertEqual(stitch.append(try frame(151, 133, pixel: pattern)), .noMatch)
        XCTAssertEqual(stitch.append(try frame(152, 133) { _, _ in .init(repeating: 255) }), .noMatch)
        XCTAssertEqual(stitch.count, 1)
        XCTAssertEqual(stitch.height, 133)
        XCTAssertEqual(stitch.append(try part(122)), .appended)
        XCTAssertEqual(try bytes(stitch.output()), try bytes(frame(152, 155) { self.pattern($0, $1 + 100) }))
    }

    func testLargeWhiteAreasWithOneMovingTextBlockAndScrollbar() throws {
        let stitch = ScrollStitcher()
        func part(_ top: Int, bar: Int) throws -> CGImage {
            try frame(370, 390) { x, y in
                if x >= 360 && (bar..<(bar + 52)).contains(y) { return .init(82, 82, 82, 255) }
                let row = y + top - 229
                if (0..<20).contains(row), (72..<142).contains(x), (x * 13 + row * 17) % 23 < 9 {
                    return .init(0, 0, 0, 255)
                }
                return .init(repeating: 255)
            }
        }
        XCTAssertEqual(stitch.append(try part(0, bar: 0)), .appended)
        XCTAssertEqual(stitch.append(try part(0, bar: 27)), .unchanged)
        XCTAssertEqual(stitch.append(try part(121, bar: 85)), .appended)
        XCTAssertEqual(stitch.height, 511)
    }

    func testSimilarRowsDoNotConfuseWholeLinesWithScrollDistance() throws {
        func text(_ top: Int, varying: Bool) throws -> CGImage {
            try frame(360, 540) { x, y in
                let line = (y + top) / 32, row = (y + top) % 32
                let suffix = varying && x >= 120 ? line : 10
                if (6..<24).contains(row), (20..<170).contains(x), (x * 23 + row * 43 + suffix * 17) % 35 < 19 {
                    return .init(6, 6, 6, 255)
                }
                return .init(repeating: 255)
            }
        }
        let stitch = ScrollStitcher()
        for top in [100, 181, 260, 340, 500] {
            XCTAssertEqual(stitch.append(try text(top, varying: true)), .appended)
            XCTAssertEqual(stitch.height, 540 + top - 100)
        }
        let ambiguous = ScrollStitcher()
        XCTAssertEqual(ambiguous.append(try text(100, varying: false)), .appended)
        XCTAssertEqual(ambiguous.append(try text(181, varying: false)), .noMatch)
        XCTAssertEqual(ambiguous.height, 540)
    }

    func testLimitDoesNotReplaceGoodOutput() throws {
        let stitch = ScrollStitcher()
        let valid = try frame(32, 32, pixel: pattern)
        XCTAssertEqual(stitch.append(valid), .appended)
        XCTAssertEqual(stitch.append(try frame(30_001, 16, pixel: pattern)), .limit)
        XCTAssertEqual(try bytes(stitch.output()), try bytes(valid))
    }
}

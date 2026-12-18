import CoreGraphics
import XCTest
@testable import KitPetch

final class ComparisonLinkRegistrationTests: XCTestCase {
    private let window = CGRect(x: 112, y: 112, width: 3388, height: 1390)
    private let crop = CGRect(x: 119, y: 311, width: 1098, height: 1128)

    private func canvas(_ width: Int, _ height: Int) throws -> CGContext {
        try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    }

    // Narrow text on the left, whitespace to its right, and a separate body.
    // Matching the sidebar in a crop is useful, but a different body occupying
    // the rest of a complete screenshot must count against the transform.
    private func page(body: UInt64 = 33, repeatingRows: Bool = false) throws -> CGImage {
        let c = try canvas(3612, 1614)
        c.translateBy(x: 0, y: 1614)
        c.scaleBy(x: 1, y: -1)
        c.setFillColor(gray: 0.45, alpha: 1)
        c.fill(CGRect(x: 0, y: 0, width: 3612, height: 1614))
        c.setFillColor(gray: 1, alpha: 1)
        c.fill(window)
        c.setFillColor(gray: 0.96, alpha: 1)
        c.fill(CGRect(x: 112, y: 112, width: 532, height: 1390))
        var state: UInt64 = 17
        func random(_ n: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 32) % UInt64(n))
        }
        func label(_ x: Int, _ y: Int, count: Int) {
            for i in 0..<count {
                c.setFillColor(gray: CGFloat(random(145)) / 255, alpha: 1)
                c.fill(CGRect(x: x + i * 12, y: y + random(9), width: 4 + random(7), height: 10 + random(11)))
            }
        }
        for y in stride(from: 158, to: 1480, by: 62) {
            if repeatingRows { state = 17 }
            label(146, y, count: 2)
            label(197, y, count: 5 + random(14))
        }
        state = body
        for y in stride(from: 196, to: 1440, by: 43) {
            label(1420, y, count: 20 + random(85))
        }
        return try XCTUnwrap(c.makeImage())
    }

    func testNarrowCropAlignsWithWallpaperWindowAndScaledReverse() throws {
        let history = try page()
        let part = try XCTUnwrap(history.cropping(to: crop))
        let old = ComparisonFeatures.extract(history, contentRect: window)
        for ratio in [1.0, 0.75, 1.25] {
            let scaled = CGSize(width: crop.width * ratio, height: crop.height * ratio)
            let c = try canvas(Int(scaled.width.rounded()), Int(scaled.height.rounded()))
            c.interpolationQuality = .high
            c.draw(part, in: CGRect(x: 0, y: 0, width: c.width, height: c.height))
            let current = try XCTUnwrap(c.makeImage())
            let now = ComparisonFeatures.extract(current)
            let map = try XCTUnwrap(now.linkedAlignment(with: old, currentImage: current, oldImage: history))
            XCTAssertEqual(map.scale, 1 / ratio, accuracy: 0.004)
            XCTAssertEqual(map.offset.x, crop.minX, accuracy: 2)
            XCTAssertEqual(map.offset.y, crop.minY, accuracy: 2)
            XCTAssertEqual(map.overlap.width, CGFloat(current.width), accuracy: 2)
            let reverse = try XCTUnwrap(old.linkedAlignment(with: now, currentImage: history, oldImage: current))
            XCTAssertEqual(map.scale * reverse.scale, 1, accuracy: 0.004)
            XCTAssertEqual(reverse.overlap.minX, crop.minX, accuracy: 2)
            XCTAssertEqual(reverse.overlap.minY, crop.minY, accuracy: 2)
        }
    }

    func testDroppedWindowWithoutContentBoundsAndResizedSidebar() throws {
        let source = try page()
        let part = try XCTUnwrap(source.cropping(to: CGRect(x: 119, y: 304, width: 1074, height: 960)))
        func scaled(_ image: CGImage, _ w: Int, _ h: Int) throws -> CGImage {
            let c = try canvas(w, h)
            c.interpolationQuality = .high
            c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return try XCTUnwrap(c.makeImage())
        }
        let whole = try scaled(source, 2048, 915)
        let current = try scaled(part, 1009, 901)
        let a = ComparisonFeatures.extract(current)
        let b = ComparisonFeatures.extract(whole)
        let map = try XCTUnwrap(a.linkedAlignment(with: b, currentImage: current, oldImage: whole))
        XCTAssertEqual(map.scale, 0.604, accuracy: 0.004)
        XCTAssertEqual(map.offset.x, 119 * 2048.0 / 3612, accuracy: 2)
        XCTAssertEqual(map.offset.y, 304 * 915.0 / 1614, accuracy: 2)
        let reverse = try XCTUnwrap(b.linkedAlignment(with: a, currentImage: whole, oldImage: current))
        XCTAssertEqual(map.scale * reverse.scale, 1, accuracy: 0.000001)
        XCTAssertEqual(map.offset.x * reverse.scale + reverse.offset.x, 0, accuracy: 0.000001)
        XCTAssertEqual(map.offset.y * reverse.scale + reverse.offset.y, 0, accuracy: 0.000001)
        XCTAssertEqual(reverse.overlap.minX, map.overlap.minX * map.scale + map.offset.x, accuracy: 0.000001)
        XCTAssertEqual(reverse.overlap.minY, map.overlap.minY * map.scale + map.offset.y, accuracy: 0.000001)
    }

    func testRepeatedRowsAndDifferentBodyRemainUnlinked() throws {
        let pageA = try page(), pageB = try page(body: 283)
        let a = ComparisonFeatures.extract(pageA, contentRect: window)
        let b = ComparisonFeatures.extract(pageB, contentRect: window)
        XCTAssertNil(a.linkedAlignment(with: b, currentImage: pageA, oldImage: pageB))
        let repeated = try page(repeatingRows: true)
        let panel = try XCTUnwrap(repeated.cropping(to: crop))
        let ref = ComparisonFeatures.extract(repeated, contentRect: window)
        let cut = ComparisonFeatures.extract(panel)
        XCTAssertNil(cut.linkedAlignment(with: ref, currentImage: panel, oldImage: repeated))
    }
}

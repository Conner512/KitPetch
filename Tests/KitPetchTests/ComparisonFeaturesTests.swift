import CoreGraphics
import XCTest
@testable import KitPetch

final class ComparisonFeaturesTests: XCTestCase {
    private func canvas(_ width: Int, _ height: Int) throws -> CGContext {
        try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    }

    // Synthetic table with irregular label lengths and repeated chrome. No
    // external content or system services are required to generate fixtures.
    private func table(_ width: Int, _ height: Int, seed: UInt64 = 1, repeated: Bool = false) throws -> CGImage {
        let context = try canvas(width, height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        var state = seed
        func random(_ limit: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 32) % UInt64(limit))
        }
        func box(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ value: Int) {
            context.setFillColor(gray: CGFloat(value) / 255, alpha: 1)
            context.fill(CGRect(x: x, y: y, width: w, height: h))
        }
        for y in stride(from: 0, to: height, by: 40) {
            if repeated { state = 42 }
            box(0, y, width, 1, 214)
            for x in stride(from: 0, to: width, by: 232) {
                box(x + 10, y + 8, 22, 22, 80 + random(150))
                let count = 4 + random(16)
                for j in 0..<count {
                    box(x + 39 + j * 9, y + 11, 2 + random(6), 6 + random(13), random(140))
                }
            }
        }
        return try XCTUnwrap(context.makeImage())
    }

    private func resample(_ image: CGImage, factor: Double) throws -> CGImage {
        if factor == 1 { return image }
        let w = Int(Double(image.width) * factor), h = Int(Double(image.height) * factor)
        let context = try canvas(w, h)
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return try XCTUnwrap(context.makeImage())
    }

    func testCompactFormatRejectsTruncationCorruptionAndOldVersions() throws {
        let features = ComparisonFeatures.extract(try table(520, 280))
        let data = features.encoded
        let decoded = try XCTUnwrap(ComparisonFeatures(data: data))
        XCTAssertTrue(decoded.informative)
        XCTAssertEqual(decoded.keys, features.keys)
        XCTAssertEqual(decoded.hash, features.hash)
        XCTAssertEqual(decoded.encoded, data)
        XCTAssertLessThan(data.count, 30_000)
        XCTAssertNil(ComparisonFeatures(data: data.dropLast()))
        var corrupted = data
        corrupted[0] ^= 1
        XCTAssertNil(ComparisonFeatures(data: corrupted))
        corrupted = data
        corrupted.replaceSubrange((data.count - 28)..<(data.count - 24), with: Array(repeating: UInt8.max, count: 4))
        XCTAssertNil(ComparisonFeatures(data: corrupted))
    }

    func testSmallCropFindsLargePageInBothDirectionsWithoutGlobalHash() throws {
        let full = try table(2560, 1600)
        let cached = ComparisonFeatures.extract(full)
        let rect = CGRect(x: 243, y: 549, width: 640, height: 400)
        let crop = try XCTUnwrap(full.cropping(to: rect))
        let globalKeys = Set(cached.keys)
        for factor in [0.5, 0.75, 1.0, 1.5, 2.0] {
            let small = try resample(crop, factor: factor)
            let current = ComparisonFeatures.extract(small)
            XCTAssertGreaterThan((current.hash ^ cached.hash).nonzeroBitCount, 12)
            XCTAssertGreaterThanOrEqual(globalKeys.intersection(current.keys).count, 3)
            let result = try XCTUnwrap(current.verifiedAlignment(with: cached, currentImage: small, oldImage: full),
                                       "small to full at \(factor)")
            XCTAssertEqual(result.scale, 1 / factor, accuracy: 0.005)
            XCTAssertEqual(result.offset.x, rect.minX, accuracy: 2)
            XCTAssertEqual(result.offset.y, rect.minY, accuracy: 2)
            XCTAssertEqual(result.overlap, current.bounds)
            let reverse = try XCTUnwrap(cached.verifiedAlignment(with: current, currentImage: full, oldImage: small),
                                        "full to small at \(factor)")
            XCTAssertEqual(result.scale * reverse.scale, 1, accuracy: 0.005)
            XCTAssertEqual(reverse.overlap.minX, rect.minX, accuracy: 2)
            XCTAssertEqual(reverse.overlap.minY, rect.minY, accuracy: 2)
            XCTAssertEqual(reverse.overlap.maxX, rect.maxX, accuracy: 2)
            XCTAssertEqual(reverse.overlap.maxY, rect.maxY, accuracy: 2)
        }
    }

    func testPartialScrollExposesOnlyIntersectionAndRejectsChangedBody() throws {
        let full = try table(2560, 1600)
        let first = try XCTUnwrap(full.cropping(to: CGRect(x: 230, y: 51, width: 930, height: 623)))
        let second = try XCTUnwrap(full.cropping(to: CGRect(x: 230, y: 296, width: 930, height: 623)))
        let a = ComparisonFeatures.extract(first), b = ComparisonFeatures.extract(second)
        let result = try XCTUnwrap(a.verifiedAlignment(with: b, currentImage: first, oldImage: second))
        XCTAssertEqual(result.offset, CGPoint(x: 0, y: -245))
        XCTAssertEqual(result.overlap, CGRect(x: 0, y: 245, width: 930, height: 378))
        let wrong = try table(930, 623, seed: 8)
        XCTAssertNil(a.verifiedAlignment(with: b, currentImage: first, oldImage: wrong))
    }

    func testFullFrameResamplingBetweenPyramidLevelsKeepsGenuineResults() throws {
        let original = try table(900, 610)
        let old = ComparisonFeatures.extract(original)
        for factor in [0.625, 1.125, 1.75] {
            let image = try resample(original, factor: factor)
            let current = ComparisonFeatures.extract(image)
            XCTAssertNotNil(current.match(old), "current to history at \(factor)")
            XCTAssertNotNil(old.match(current), "history to current at \(factor)")
            let unrelated = try resample(table(900, 610, seed: 55), factor: factor)
            XCTAssertNil(ComparisonFeatures.extract(unrelated).match(old))
        }
    }

    func testSharedTableLayoutAloneDoesNotProduceCandidates() throws {
        let original = ComparisonFeatures.extract(try table(564, 311))
        for seed: UInt64 in [111, 135, 327, 437, 1003, 1089] {
            let other = ComparisonFeatures.extract(try table(564, 311, seed: seed))
            XCTAssertNil(original.match(other), "seed \(seed)")
            XCTAssertNil(other.match(original), "reverse seed \(seed)")
        }
    }

    func testTinyIdenticalScreenshotIsStillAResultWithoutGuessingAlignment() throws {
        let tiny = ComparisonFeatures.extract(try table(48, 84))
        let archived = try XCTUnwrap(ComparisonFeatures(data: tiny.encoded))
        let match = try XCTUnwrap(tiny.match(archived))
        XCTAssertNil(match.alignment)
        let other = ComparisonFeatures.extract(try table(48, 84, seed: 77))
        XCTAssertNil(tiny.match(other))
    }

    func testBlankAndPeriodicRowsNeverUnlockSlider() throws {
        let empty = try XCTUnwrap(canvas(260, 240).makeImage())
        let blank = ComparisonFeatures.extract(empty)
        XCTAssertFalse(blank.informative)
        XCTAssertNil(blank.match(blank))
        let repeated = try table(800, 640, repeated: true)
        let table = ComparisonFeatures.extract(repeated)
        XCTAssertNotNil(table.match(table))
        XCTAssertNil(table.verifiedAlignment(with: table, currentImage: repeated, oldImage: repeated))
    }

    func testSmallValueChangeSurvivesVerificationButStickyHeaderAloneCannotAlign() throws {
        let base = try table(760, 530)
        let context = try canvas(base.width, base.height)
        let frame = CGRect(x: 0, y: 0, width: base.width, height: base.height)
        context.draw(base, in: frame)
        context.setFillColor(gray: 0.5, alpha: 1)
        context.fill(CGRect(x: 285, y: 245, width: 65, height: 23))
        let edited = try XCTUnwrap(context.makeImage())
        let cached = ComparisonFeatures.extract(base)
        let changed = ComparisonFeatures.extract(edited)
        let alignment = try XCTUnwrap(changed.verifiedAlignment(with: cached, currentImage: edited, oldImage: base))
        XCTAssertEqual(alignment.overlap, frame)
        context.clip(to: CGRect(x: 0, y: 0, width: base.width, height: base.height - 82))
        context.draw(try table(760, 530, seed: 97), in: frame)
        let unrelated = try XCTUnwrap(context.makeImage())
        let sharedHeader = ComparisonFeatures.extract(unrelated)
        XCTAssertNil(sharedHeader.match(cached))
        XCTAssertNil(sharedHeader.verifiedAlignment(with: cached, currentImage: unrelated, oldImage: base))
    }
}

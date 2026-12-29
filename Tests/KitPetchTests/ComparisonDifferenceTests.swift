import AppKit
import XCTest
@testable import KitPetch

final class ComparisonDifferenceTests: XCTestCase {
    private func image(_ width: Int = 48, _ height: Int = 36, patch: CGRect? = nil,
                       value: CGFloat = 1, alpha: CGFloat = 1) throws -> CGImage {
        let context = try XCTUnwrap(ShotBackground.bitmap(CGSize(width: width, height: height), space: nil))
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if let patch {
            context.setBlendMode(.copy)
            context.setFillColor(red: value, green: 0, blue: 0, alpha: alpha)
            context.fill(CGRect(x: patch.minX, y: CGFloat(height) - patch.maxY,
                                width: patch.width, height: patch.height))
        }
        return try XCTUnwrap(context.makeImage())
    }

    private func pixel(_ image: CGImage, x: Int, y: Int) throws -> [UInt8] {
        let data = try XCTUnwrap(image.dataProvider?.data)
        let pointer = try XCTUnwrap(CFDataGetBytePtr(data)).advanced(by: y * image.bytesPerRow + x * 4)
        return Array(UnsafeBufferPointer(start: pointer, count: 4))
    }

    func testNoiseIsIgnoredButAlphaAndColorAreDetectedInTheCorrectCorner() throws {
        let size = CGSize(width: 48, height: 36)
        let region = try XCTUnwrap(ComparisonDifference.Region(current: size, history: size, alignment: nil))
        let blank = try image()
        func diff(_ changed: CGImage) throws -> CGImage? {
            try XCTUnwrap(ComparisonDifference(current: changed, history: blank, region: region)).mask
        }
        let topRight = CGRect(x: 42, y: 0, width: 6, height: 6)
        XCTAssertNil(try diff(blank))
        XCTAssertNil(try diff(image(patch: topRight, value: 0.03)))
        for changed in [try image(patch: topRight), try image(patch: topRight, value: 0, alpha: 0)] {
            let mask = try XCTUnwrap(diff(changed))
            XCTAssertGreaterThan(try pixel(mask, x: 7, y: 0)[3], 0)
            XCTAssertEqual(try pixel(mask, x: 7, y: 5)[3], 0)
            XCTAssertEqual(try pixel(mask, x: 0, y: 0)[3], 0)
        }
    }

    func testOnlyRegisteredOverlapIsComparedAndLargeSamplesAreBounded() throws {
        let current = CGSize(width: 48, height: 36), history = CGSize(width: 120, height: 120)
        XCTAssertNil(ComparisonDifference.Region(current: current, history: history, alignment: nil))
        let overlap = CGRect(x: 6, y: 6, width: 36, height: 24)
        let alignment = ComparisonAlignment(scale: 2, offset: CGPoint(x: 8, y: 10), overlap: overlap)
        let region = try XCTUnwrap(ComparisonDifference.Region(current: current, history: history, alignment: alignment))
        XCTAssertEqual(region.current, overlap)
        XCTAssertEqual(region.history, CGRect(x: 20, y: 22, width: 72, height: 48))
        let outside = try image(120, 120, patch: CGRect(x: 16, y: 5, width: 94, height: 12))
        let unchanged = try XCTUnwrap(ComparisonDifference(current: image(), history: outside, region: region))
        XCTAssertNil(unchanged.mask)
        let changed = try image(120, 120, patch: CGRect(x: 24, y: 24, width: 5, height: 5))
        let mask = try XCTUnwrap(ComparisonDifference(current: image(), history: changed, region: region)?.mask)
        XCTAssertGreaterThan(try pixel(mask, x: 0, y: 0)[3], 0)
        XCTAssertEqual(try pixel(mask, x: 0, y: 3)[3], 0)
        for size in [CGSize(width: 8000, height: 8000), CGSize(width: 1, height: 32768)] {
            let sample = try XCTUnwrap(ComparisonDifference.Region(current: size, history: size, alignment: nil)).sampleSize
            XCTAssertGreaterThanOrEqual(min(sample.width, sample.height), 1)
            XCTAssertLessThanOrEqual(max(sample.width, sample.height), 4096)
            XCTAssertLessThanOrEqual(sample.width * sample.height, 1_048_576)
        }
    }

    @MainActor
    func testRapidCancellationReuseAndProjectionLeaveRedactionAndExportIntact() async throws {
        let current = try image(), history = try image(100, 90, patch: CGRect(x: 10, y: 14, width: 24, height: 12))
        let alignment = ComparisonAlignment(scale: 2, offset: CGPoint(x: 10, y: 14),
                                            overlap: CGRect(x: 0, y: 0, width: 42, height: 30))
        let pair = ComparisonWorkspace(old: history, current: current, alignment: alignment)
        pair.canvas(.current).document.put(EditorMark(kind: .solid, a: CGPoint(x: 0, y: 27),
                                                      b: CGPoint(x: 6, y: 36), ink: .black, weight: 1))
        let output = try XCTUnwrap(pair.snapshot())
        let before = await output.png()
        XCTAssertNotNil(before)
        for _ in 0..<10 {
            pair.toggleDifference()
            pair.toggleDifference()
        }
        pair.toggleDifference()
        for _ in 0..<100 {
            if case .ready = pair.difference { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let preview = try XCTUnwrap(pair.canvas(.current).preview)
        XCTAssertEqual(preview.frame, CGRect(x: 0, y: 6, width: 42, height: 30))
        XCTAssertEqual(pair.preview(.history)?.frame, CGRect(x: 10, y: 16, width: 84, height: 60))
        let document = pair.document(.current)
        func draw(_ overlay: EditorDocument.PreviewOverlay?) throws -> CGImage {
            let ctx = try XCTUnwrap(ShotBackground.bitmap(document.state.crop.size, space: nil))
            document.draw(in: ctx, state: document.state, preview: overlay)
            return try XCTUnwrap(ctx.makeImage())
        }
        let highlighted = try draw(preview), original = try draw(nil)
        XCTAssertEqual(try pixel(highlighted, x: 2, y: 2), try pixel(original, x: 2, y: 2))
        XCTAssertNotEqual(try pixel(highlighted, x: 8, y: 2), try pixel(original, x: 8, y: 2))
        pair.setLinked(false)
        XCTAssertTrue(pair.matches(output))
        let after = await pair.snapshot()?.png()
        XCTAssertEqual(before, after)
        pair.toggleDifference()
        XCTAssertNil(pair.preview(.current))
        pair.toggleDifference()
        XCTAssertTrue(pair.preview(.history)?.image === preview.image)
    }
}

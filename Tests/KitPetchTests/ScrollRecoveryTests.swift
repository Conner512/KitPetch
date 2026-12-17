import AppKit
import XCTest
@testable import KitPetch

final class ScrollRecoveryTests: XCTestCase {
    private func sidebar(shade: CGFloat) throws -> CGImage {
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 526, height: 554, bitsPerComponent: 8,
            bytesPerRow: 526 * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        canvas.setFillColor(gray: 0.98, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 526, height: 554))
        canvas.setFillColor(gray: shade, alpha: 1)
        canvas.fill(CGRect(x: 10, y: 245, width: 506, height: 62))
        return try XCTUnwrap(canvas.makeImage())
    }

    func testBaselineWaitsForHoverAndKeepsTheSettledPixels() async throws {
        let assembler = ScrollAssembler()
        let settled = try sidebar(shade: 0.94)
        let first = await assembler.append(try sidebar(shade: 0.98), waitForStill: true, now: 0)
        let second = await assembler.append(settled, waitForStill: true, now: 0.12)
        XCTAssertNil(first.0)
        XCTAssertNil(second.0)
        XCTAssertEqual(second.2, 0)
        let accepted = await assembler.append(settled, waitForStill: true, now: 0.24)
        XCTAssertEqual(accepted.0, .appended)
        XCTAssertEqual(accepted.1, 554)
        XCTAssertEqual(accepted.2, 1)
        XCTAssertNotNil(accepted.3)
        let output = await assembler.output()
        XCTAssertEqual(try XCTUnwrap(output?.dataProvider?.data) as Data,
                       try XCTUnwrap(settled.dataProvider?.data) as Data)
    }

    func testBaselineDeadlineAndImmediateManualOrFinalFrame() async throws {
        let assembler = ScrollAssembler()
        let first = await assembler.append(try sidebar(shade: 0.98), waitForStill: true, now: 1)
        XCTAssertNil(first.0)
        let animated = await assembler.append(try sidebar(shade: 0.88), waitForStill: true, now: 1.66)
        XCTAssertEqual(animated.0, .appended)
        let immediate = await ScrollAssembler().append(try sidebar(shade: 0.98), waitForStill: false, now: 1)
        XCTAssertEqual(immediate.0, .appended)
    }

    @MainActor func testRetryAfterMissNeedsOverlapThenUsesTwoShortWheelEvents() throws {
        let bounds = CGRect(x: 0, y: 0, width: 263, height: 277)
        let viewport = try XCTUnwrap(ScrollViewport(selection: bounds, display: bounds,
                                                   primaryTop: bounds.height, scale: 2))
        var plan = ScrollProgress(automatic: true, now: 0)
        XCTAssertEqual(plan.advance(.appended, count: 1, now: 0, finishing: false), .scroll)
        XCTAssertFalse(plan.useShortStep)
        XCTAssertEqual(plan.advance(.noMatch, count: 1, now: 2.5, finishing: false), .wait)
        XCTAssertTrue(plan.blocked)
        XCTAssertTrue(plan.unmatched)
        plan.resume(automatic: true, now: 3)
        XCTAssertEqual(plan.advance(.noMatch, count: 1, now: 3.2, finishing: false), .wait)
        for i in 0...2 {
            let result: ScrollStitcher.Result = i == 0 ? .unchanged : .appended
            XCTAssertEqual(plan.advance(result, count: 1 + i, now: 3.5 + Double(i), finishing: false), .scroll)
            XCTAssertFalse(plan.unmatched)
            let event = try XCTUnwrap(plan.driver.wheelEvent(for: viewport, shortStep: plan.useShortStep))
            let input = try XCTUnwrap(NSEvent(cgEvent: event))
            XCTAssertEqual(input.scrollingDeltaY, i < 2 ? -27 : -55)
        }
    }
}

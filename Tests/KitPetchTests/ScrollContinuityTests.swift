import AppKit
import XCTest
@testable import KitPetch

final class ScrollContinuityTests: XCTestCase {
    // A crop from a longer image. Preserve every source byte including the two
    // joins so an off-by-one seam or reversed bridge cannot pass on height alone.
    private func page(_ top: Int, height: Int = 240) throws -> CGImage {
        let width = 136
        let canvas = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let data = try XCTUnwrap(canvas.data).assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            let row = top + y
            for x in 0..<width {
                let i = 4 * (y * width + x)
                data[i] = UInt8(truncatingIfNeeded: row * 37 + x)
                data[i + 1] = UInt8(truncatingIfNeeded: row * row + x * 11)
                data[i + 2] = UInt8(truncatingIfNeeded: row / 7 + x * 31)
                data[i + 3] = 255
            }
        }
        return try XCTUnwrap(canvas.makeImage())
    }

    func testFastScrollUsesOnlyFullyValidatedIntermediateFrame() async throws {
        let first = try page(0), middle = try page(112), final = try page(213)
        let direct = ScrollStitcher()
        XCTAssertEqual(direct.append(first), .appended)
        XCTAssertEqual(direct.append(final), .noMatch)
        let assembler = ScrollAssembler()
        _ = await assembler.append(first, waitForStill: false, now: 0)
        await assembler.beginStep(now: 0.1)
        let moving = await assembler.append(middle, waitForStill: true, now: 0.16)
        let landing = await assembler.append(final, waitForStill: true, now: 0.24)
        XCTAssertNil(moving.0)
        XCTAssertNil(landing.0)
        XCTAssertEqual(landing.2, 1)
        let joined = await assembler.append(final, waitForStill: true, now: 0.32)
        XCTAssertEqual(joined.0, .appended)
        XCTAssertEqual(joined.1, 453)
        XCTAssertEqual(joined.2, 3)
        let output = await assembler.output()
        XCTAssertEqual(try XCTUnwrap(output?.dataProvider?.data) as Data,
                       try XCTUnwrap(page(0, height: 453).dataProvider?.data) as Data)
    }

    func testMissingSecondJoinNeverPublishesAPartialBridge() throws {
        let stitch = ScrollStitcher()
        let first = try page(0)
        XCTAssertEqual(stitch.append(first), .appended)
        XCTAssertEqual(stitch.append(try page(620), through: [try page(108)]), .noMatch)
        XCTAssertEqual(stitch.append(try page(212), through: [try page(700)]), .noMatch)
        XCTAssertEqual(stitch.count, 1)
        XCTAssertEqual(stitch.height, 240)
        XCTAssertEqual(try XCTUnwrap(stitch.output()?.dataProvider?.data) as Data,
                       try XCTUnwrap(first.dataProvider?.data) as Data)
        XCTAssertEqual(stitch.append(try page(43)), .appended)
        XCTAssertEqual(stitch.height, 283)
    }

    func testLargeAutomaticJumpNeedsCorroborationButManualStillAcceptsIt() throws {
        let first = try page(0), tail = try page(158)
        let auto = ScrollStitcher()
        XCTAssertEqual(auto.append(first), .appended)
        XCTAssertEqual(auto.append(tail, automaticStep: true), .noMatch)
        XCTAssertEqual(auto.height, 240)
        XCTAssertEqual(auto.append(tail, through: [try page(77)], automaticStep: true), .appended)
        XCTAssertEqual(auto.height, 398)
        let manual = ScrollStitcher()
        XCTAssertEqual(manual.append(first), .appended)
        XCTAssertEqual(manual.append(tail), .appended)
        XCTAssertEqual(try XCTUnwrap(auto.output()?.dataProvider?.data) as Data,
                       try XCTUnwrap(manual.output()?.dataProvider?.data) as Data)
    }

    func testNewInputAndRetryDropOldTimingAndBridgeSamples() async throws {
        let assembler = ScrollAssembler()
        _ = await assembler.append(try page(0), waitForStill: false, now: 0)
        await assembler.beginStep(now: 0)
        _ = await assembler.append(try page(110), waitForStill: true, now: 0.06)
        await assembler.beginStep(now: 3.0)
        let a = await assembler.append(try page(211), waitForStill: true, now: 3.06)
        let b = await assembler.append(try page(211), waitForStill: true, now: 3.14)
        XCTAssertNil(a.0)
        XCTAssertNil(b.0)
        let c = await assembler.append(try page(211), waitForStill: true, now: 3.22)
        XCTAssertEqual(c.0, .noMatch)
        XCTAssertEqual(c.2, 1)
        await assembler.resetSampling()
        let d = await assembler.append(try page(40), waitForStill: true, now: 7)
        XCTAssertNil(d.0)
        let e = await assembler.append(try page(40), waitForStill: true, now: 7.1)
        XCTAssertEqual(e.0, .appended)
        XCTAssertEqual(e.1, 280)
    }

    func testRetryKeepsConfirmedDriverAndWaitsForOverlap() {
        var state = ScrollProgress(automatic: true, now: 0)
        XCTAssertEqual(state.advance(.appended, count: 1, now: 0, finishing: false), .scroll)
        _ = state.advance(.unchanged, count: 1, now: 0.4, finishing: false)
        XCTAssertEqual(state.advance(.unchanged, count: 1, now: 1, finishing: false), .scroll)
        XCTAssertEqual(state.driver, .lines)
        XCTAssertEqual(state.advance(.appended, count: 2, now: 1.4, finishing: false), .scroll)
        XCTAssertEqual(state.advance(.noMatch, count: 2, now: 4, finishing: false), .wait)
        XCTAssertTrue(state.blocked)
        state.resume(automatic: true, now: 5)
        XCTAssertEqual(state.advance(.noMatch, count: 2, now: 5.1, finishing: false), .wait)
        XCTAssertEqual(state.advance(.appended, count: 3, now: 5.4, finishing: false), .scroll)
        XCTAssertEqual(state.driver, .lines)
        XCTAssertTrue(state.useShortStep)
    }

    @MainActor func testPaceFollowsObservedPixelDisplacementAtBothScales() throws {
        for scale: CGFloat in [1, 2] {
            let area = CGRect(x: 0, y: 0, width: 500, height: 500)
            let view = try XCTUnwrap(ScrollViewport(selection: area, display: area, primaryTop: 500, scale: scale))
            var pace = ScrollPace(viewport: view)
            XCTAssertEqual(pace.pixelLimit, 33)
            for _ in 0..<5 { pace.observe(distance: Int(50 * scale), shortStep: false, bridged: false) }
            XCTAssertEqual(pace.pixelLimit, 100)
            pace.observe(distance: Int(200 * scale), shortStep: false, bridged: false)
            XCTAssertEqual(pace.pixelLimit, 41)
            let event = try XCTUnwrap(ScrollDriver.pixels.wheelEvent(for: view, pixelLimit: pace.pixelLimit))
            XCTAssertEqual(try XCTUnwrap(NSEvent(cgEvent: event)).scrollingDeltaY, -41)
            pace.observe(distance: Int(90 * scale), shortStep: false, bridged: true)
            XCTAssertEqual(pace.pixelLimit, 20)
        }
        XCTAssertEqual(ScrollDriver.nextPosition(current: 0, min: 0, max: 1, shortStep: true), 0.005)
    }
}

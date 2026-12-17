import AppKit
import XCTest
@testable import KitPetch

final class ScrollCaptureTests: XCTestCase {
    func testRetinaSourceAndWheelCenterOnDisplayAboveLeft() throws {
        let display = CGRect(x: -1440, y: 900, width: 1440, height: 900)
        let rect = CGRect(x: 100, y: 140.5, width: 602.5, height: 412.5)
        let viewport = try XCTUnwrap(ScrollViewport(selection: rect, display: display, primaryTop: 900, scale: 2))
        XCTAssertEqual(viewport.source, CGRect(x: 100, y: 347, width: 602.5, height: 412.5))
        XCTAssertEqual(viewport.pixels, CGSize(width: 1205, height: 825))
        XCTAssertEqual(viewport.center, CGPoint(x: -1038.75, y: -346.75))
        XCTAssertEqual(viewport.wheelDelta, -82)
    }

    func testRegionBoundsStepAndAllocationLimits() throws {
        let screen = CGRect(x: 0, y: 0, width: 6000, height: 3000)
        func viewport(_ width: CGFloat, _ height: CGFloat) -> ScrollViewport? {
            ScrollViewport(selection: CGRect(x: 0, y: 0, width: width, height: height),
                           display: screen, primaryTop: screen.maxY, scale: 2)
        }
        XCTAssertNil(viewport(31, 500))
        XCTAssertNil(viewport(500, 3001))
        XCTAssertNil(viewport(6000, 3000))
        XCTAssertEqual(try XCTUnwrap(viewport(32, 32)).wheelDelta, -6)
        XCTAssertEqual(try XCTUnwrap(viewport(500, 3000)).wheelDelta, -160)
    }

    func testOnlyClickThroughControlsMayBeIgnoredAtCenter() throws {
        func row(_ id: Int, _ pid: Int, alpha: Double = 1, x: CGFloat = 0) -> [String: Any] {
            [kCGWindowNumber as String: id,
             kCGWindowOwnerPID as String: pid,
             kCGWindowLayer as String: 0,
             kCGWindowAlpha as String: alpha,
             kCGWindowBounds as String: CGRect(x: x, y: 0, width: 200, height: 200).dictionaryRepresentation]
        }
        func front(_ list: [[String: Any]]) -> ScrollWindow? {
            ScrollWindow.front(at: CGPoint(x: 100, y: 100), in: list, ownPID: 20, transparentControls: [1])
        }
        let content = row(10, 50)
        let visual = try XCTUnwrap(front([row(1, 20), row(2, 30, alpha: 0), row(3, 40, x: 150), content]))
        XCTAssertFalse(visual.canScroll(frontPID: 50, visible: visual, permitted: true))
        let target = try desktopTarget(id: 10, pid: 50, bounds: visual.bounds)
        XCTAssertEqual(target.id, 10)
        XCTAssertEqual(target.pid, 50)
        XCTAssertNil(front([row(2, 20), content]))
        for cover in [row(99, 50), row(1, 60), row(10, 50, x: 5)] {
            XCTAssertFalse(target.canScroll(frontPID: 50, visible: front([cover, content]), permitted: true))
        }
        XCTAssertTrue(target.canScroll(frontPID: 50, visible: target, permitted: true))
        XCTAssertFalse(target.canScroll(frontPID: 50, visible: target, permitted: false))
        XCTAssertFalse(target.canScroll(frontPID: 40, visible: target, permitted: true))
        XCTAssertFalse(target.canScroll(frontPID: 50, visible: nil, permitted: true))
        let panel = ScrollWindow(id: 10, pid: 50, layer: 8, bounds: target.bounds)
        XCTAssertFalse(panel.canScroll(frontPID: 50, visible: panel, permitted: true))
    }

    func testManualModeNeverGeneratesStepsAndResetsIdleDeadlineOnProgress() {
        var state = ScrollProgress(automatic: false, now: 0)
        XCTAssertEqual(state.advance(.appended, count: 1, now: 2, finishing: false), .wait)
        XCTAssertEqual(state.advance(.unchanged, count: 1, now: 120, finishing: false), .wait)
        XCTAssertEqual(state.advance(.appended, count: 2, now: 121, finishing: false), .wait)
        XCTAssertEqual(state.advance(.unchanged, count: 2, now: 240, finishing: false), .wait)
        guard case .finish(.some) = state.advance(.unchanged, count: 2, now: 241, finishing: false)
        else { return XCTFail("The manual session must end after 120 idle seconds") }
    }

    func testAutomaticWaitsForMatchingFramesAndDetectsEnd() {
        var state = ScrollProgress(automatic: true, now: 0)
        XCTAssertEqual(state.advance(.appended, count: 1, now: 0, finishing: false), .scroll)
        XCTAssertEqual(state.advance(nil, count: 1, now: 0.3, finishing: false), .wait)
        XCTAssertEqual(state.advance(.noMatch, count: 1, now: 0.5, finishing: false), .wait)
        XCTAssertEqual(state.advance(.appended, count: 2, now: 0.7, finishing: false), .scroll)
        XCTAssertEqual(state.advance(.unchanged, count: 2, now: 1.8, finishing: false), .wait)
        XCTAssertEqual(state.advance(.unchanged, count: 2, now: 2.4, finishing: false), .scroll)
        XCTAssertEqual(state.advance(.unchanged, count: 2, now: 2.7, finishing: false), .wait)
        XCTAssertEqual(state.advance(.unchanged, count: 2, now: 3.5, finishing: false), .finish(nil))
    }

    func testRetryModesRequireStationaryContentAndPreserveWorkingDriver() {
        var state = ScrollProgress(automatic: true, now: 0)
        XCTAssertEqual(state.advance(.appended, count: 1, now: 0, finishing: false), .scroll)
        XCTAssertEqual(state.driver, .pixels)
        XCTAssertEqual(state.advance(.unchanged, count: 1, now: 0.8, finishing: false), .wait)
        XCTAssertEqual(state.advance(.unchanged, count: 1, now: 1, finishing: false), .scroll)
        XCTAssertEqual(state.driver, .lines)
        XCTAssertEqual(state.advance(.appended, count: 2, now: 1.5, finishing: false), .scroll)
        XCTAssertEqual(state.driver, .lines)
        XCTAssertEqual(state.advance(.unchanged, count: 2, now: 1.7, finishing: false), .wait)
        XCTAssertEqual(state.advance(.appended, count: 3, now: 1.9, finishing: false), .scroll)
        XCTAssertEqual(state.driver, .lines)
        XCTAssertTrue(state.automatic)
    }

    func testInvisibleMovementNeverTriggersExtraStep() {
        for result in [ScrollStitcher.Result.noMatch, nil] {
            var state = ScrollProgress(automatic: true, now: 0)
            XCTAssertEqual(state.advance(.appended, count: 1, now: 0, finishing: false), .scroll)
            XCTAssertEqual(state.advance(.unchanged, count: 1, now: 0.3, finishing: false), .wait)
            XCTAssertEqual(state.advance(result, count: 1, now: 0.65, finishing: false), .wait)
            XCTAssertEqual(state.advance(result, count: 1, now: 2.5, finishing: false), .wait)
            XCTAssertTrue(state.automatic)
            XCTAssertTrue(state.blocked)
            XCTAssertEqual(state.advance(.appended, count: 2, now: 3, finishing: false), .wait)
            state.resume(automatic: true, now: 4)
            XCTAssertFalse(state.blocked)
            XCTAssertEqual(state.advance(.noMatch, count: 1, now: 4.1, finishing: false), .wait)
            XCTAssertEqual(state.advance(.unchanged, count: 1, now: 4.3, finishing: false), .scroll)
        }
    }

    func testManualModeRequiresExplicitSelectionAfterRetries() {
        var state = ScrollProgress(automatic: true, now: 0)
        XCTAssertEqual(state.advance(.appended, count: 1, now: 0, finishing: false), .scroll)
        for (i, mode) in [ScrollDriver.lines, .verticalBar].enumerated() {
            XCTAssertEqual(state.advance(.unchanged, count: 1, now: Double(i) + 0.3, finishing: false), .wait)
            XCTAssertEqual(state.advance(.unchanged, count: 1, now: Double(i) + 1, finishing: false), .scroll)
            XCTAssertEqual(state.driver, mode)
        }
        XCTAssertEqual(state.advance(.unchanged, count: 1, now: 2.4, finishing: false), .wait)
        XCTAssertEqual(state.advance(.unchanged, count: 1, now: 2.8, finishing: false), .wait)
        XCTAssertTrue(state.automatic)
        XCTAssertTrue(state.blocked)
        XCTAssertFalse(state.hint.contains("手动"))
        XCTAssertEqual(state.advance(.unchanged, count: 1, now: 9, finishing: false), .wait)
        state.resume(automatic: false, now: 10)
        XCTAssertFalse(state.automatic)
        XCTAssertFalse(state.blocked)
        XCTAssertEqual(state.advance(.appended, count: 2, now: 11, finishing: false), .wait)
        state.resume(automatic: true, now: 12)
        XCTAssertFalse(state.automatic)
    }

    func testNativeScrollProgressUsesSmallStepsAndClampsAtEnd() {
        XCTAssertEqual(ScrollDriver.nextPosition(current: 0, min: 0, max: 1), 0.01)
        XCTAssertEqual(ScrollDriver.nextPosition(current: 0.998, min: 0, max: 1), 1)
        XCTAssertEqual(ScrollDriver.nextPosition(current: 20, min: 0, max: 100), 21)
        XCTAssertNil(ScrollDriver.nextPosition(current: 1, min: 0, max: 1))
        XCTAssertNil(ScrollDriver.nextPosition(current: -1, min: 0, max: 1))
        XCTAssertNil(ScrollDriver.nextPosition(current: .nan, min: 0, max: 1))
    }

    @MainActor func testBlockedDispatchNeverCreatesOrPostsInput() throws {
        let bounds = CGRect(x: 0, y: 0, width: 960, height: 690)
        let viewport = try XCTUnwrap(ScrollViewport(selection: bounds, display: bounds,
                                                    primaryTop: bounds.height, scale: 2))
        let target = try desktopTarget(id: 10, pid: 146, bounds: bounds)
        XCTAssertEqual(ScrollDriver.pixels.delta(for: viewport), -138)
        XCTAssertEqual(ScrollDriver.lines.delta(for: viewport), -4)
        for driver in ScrollDriver.allCases {
            var queries = 0
            XCTAssertFalse(driver.send(viewport, to: target) { queries += 1; return false })
            XCTAssertEqual(queries, 1)
        }
    }

    func testCursorPlacementAndRespectingUserMovement() {
        let toolbar = CGPoint(x: 540, y: 812)
        let center = CGPoint(x: 540, y: 425)
        var pointer = ScrollPointer()
        var positions = [CGPoint]()
        func warp(_ p: CGPoint) -> Bool { positions.append(p); return true }
        XCTAssertTrue(pointer.place(at: center, from: toolbar, warp: warp))
        XCTAssertFalse(pointer.place(at: center, from: .zero, warp: warp))
        pointer.release(at: center, warp: warp)
        XCTAssertEqual(positions, [center, toolbar])
        XCTAssertTrue(pointer.place(at: center, from: toolbar, warp: warp))
        pointer.release(at: CGPoint(x: 50, y: 10), warp: warp)
        pointer.release(at: center, warp: warp)
        XCTAssertEqual(positions, [center, toolbar, center])
        XCTAssertTrue(pointer.place(at: center, from: center, warp: warp))
        pointer.release(at: center, warp: warp)
        XCTAssertFalse(pointer.place(at: center, from: toolbar, warp: { _ in false }))
        XCTAssertEqual(positions.count, 3)
    }

    @MainActor func testNativeRoutingValidatesWindowAgainBeforeSending() throws {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let active = try desktopTarget(id: 15, pid: Int32.max, layer: NSWindow.Level.floating.rawValue, bounds: bounds)
        let covered = try desktopTarget(id: 16, pid: Int32.max, bounds: bounds)
        XCTAssertTrue(active.canScroll(frontPID: active.pid, visible: active, permitted: true))
        let viewport = try XCTUnwrap(ScrollViewport(selection: bounds, display: bounds, primaryTop: 700, scale: 2))
        for driver in [ScrollDriver.pixels, .lines] {
            var sent = [CGEvent]()
            var checks = 0
            XCTAssertFalse(driver.send(viewport, to: active, post: { sent.append($0) }) {
                checks += 1
                return active.canScroll(frontPID: active.pid, visible: checks == 1 ? active : covered, permitted: true)
            })
            XCTAssertEqual(checks, 2)
            XCTAssertTrue(sent.isEmpty)
            XCTAssertTrue(driver.send(viewport, to: active, post: { sent.append($0) }) { true })
            XCTAssertEqual(sent.count, 1)
            let event = try XCTUnwrap(sent.first)
            XCTAssertEqual(event.type, .scrollWheel)
            XCTAssertEqual(event.location, viewport.center)
            XCTAssertLessThan(try XCTUnwrap(NSEvent(cgEvent: event)).scrollingDeltaY, 0)
        }
    }

    func testAutomaticHasAnIndependentStepLimitForTinyRegions() {
        var state = ScrollProgress(automatic: true, now: 0)
        for index in 1...180 {
            XCTAssertEqual(state.advance(.appended, count: index, now: Double(index), finishing: false), .scroll)
        }
        guard case .finish(.some) = state.advance(.appended, count: 181, now: 181, finishing: false)
        else { return XCTFail("Even a continuously changing page must stop") }
    }

    func testFinishAndSizeLimitNeverSendOneMoreStep() {
        var state = ScrollProgress(automatic: true, now: 0)
        XCTAssertEqual(state.advance(.appended, count: 1, now: 0, finishing: true), .finish(nil))
        for result in [ScrollStitcher.Result.limit, .noMatch] {
            guard case .finish(.some) = state.advance(result, count: 2, now: 0.5, finishing: true)
            else { return XCTFail("Partial output needs an explicit warning") }
        }
    }
}

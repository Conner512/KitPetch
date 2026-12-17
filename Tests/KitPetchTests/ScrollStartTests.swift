import XCTest
import AppKit
@testable import KitPetch

/// Resolve the same evidence used in production instead of assuming that
/// a WindowServer rectangle will accept a wheel event.
func desktopTarget(id: Int, pid: pid_t, layer: Int = 0, bounds: CGRect) throws -> ScrollWindow {
    let row: [String: Any] = [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: pid,
        kCGWindowLayer as String: layer, kCGWindowBounds as String: bounds.dictionaryRepresentation]
    return try XCTUnwrap(ScrollWindow.resolve(at: CGPoint(x: bounds.midX, y: bounds.midY),
        primaryTop: bounds.maxY, in: [row], ownPID: 83, transparentControls: [],
        hit: { _, _ in id }, owner: { _ in .regular }, accessibility: { nil }))
}

@MainActor
final class ScrollStartTests: XCTestCase {
    private let bounds = CGRect(x: 100, y: 30, width: 1060, height: 672)

    func testDismissOverlayThenRetryFindsNewWindowWithoutManualSwitch() async throws {
        let menu = ScrollWindow(id: 207, pid: 412, layer: NSWindow.Level.popUpMenu.rawValue, bounds: bounds)
        let page = try desktopTarget(id: 212, pid: 435, layer: 8, bounds: bounds)
        var candidates = [menu, page]
        var starts: [CGWindowID] = []
        var hints: [String] = []
        let result = await ScrollStart.choose(automatic: true, lookup: {
            candidates.isEmpty ? nil : candidates.removeFirst()
        }, prepare: { starts.append($0.id); return nil }, recover: { reason in
            hints.append(reason)
            return hints.count == 1 ? .retry : nil
        })
        XCTAssertTrue(try XCTUnwrap(result?.automatic))
        XCTAssertEqual(result?.target, page)
        XCTAssertEqual(hints.count, 1)
        XCTAssertEqual(starts, [page.id])
    }

    func testScrollOutlineKeepsAllFourEdgesOutsideSelection() {
        for area in [CGRect(x: -1440, y: 903.5, width: 870.5, height: 630),
                     CGRect(x: 0, y: 0, width: 32, height: 32), bounds] {
            let frames = CaptureHUD.scrollEdges(around: area)
            XCTAssertEqual(frames.count, 4)
            XCTAssertEqual(frames.reduce(CGRect.null) { $0.union($1) }, area.insetBy(dx: -2, dy: -2))
            for edge in frames {
                XCTAssertTrue(edge.intersection(area).isEmpty)
                XCTAssertEqual(min(edge.width, edge.height), 2)
            }
        }
    }

    func testExplicitManualChoiceDoesNotRunAutomaticSetup() async {
        let page = ScrollWindow(id: 153, pid: 804, layer: 0, bounds: bounds)
        var reads = 0
        let result = await ScrollStart.choose(automatic: true, lookup: {
            reads += 1
            return reads == 1 ? nil : page
        }, prepare: { _ in XCTFail(); return nil }, recover: { _ in .manual })
        XCTAssertEqual(result?.automatic, false)
        XCTAssertEqual(result?.target, page)
        XCTAssertEqual(reads, 2)
    }

    func testCancelDuringActivationFailureDoesNotEnterCaptureLoop() async throws {
        let page = try desktopTarget(id: 22, pid: 119, bounds: bounds)
        let result = await ScrollStart.choose(automatic: true, lookup: {
            page
        }, prepare: { _ in "blocked" }, recover: { reason in
            XCTAssertEqual(reason, "blocked")
            return nil
        })
        XCTAssertNil(result)
    }
}

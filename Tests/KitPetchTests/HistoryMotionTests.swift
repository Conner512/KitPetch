import AppKit
import SwiftUI
import XCTest
@testable import KitPetch

final class HistoryMotionTests: XCTestCase {
    func testPathStartsBelowPhysicalEdgeAndClipsToOnlyOneDisplay() {
        // The screen at negative y has a bottom Dock; a second screen
        // can border it with no gap in global coordinates.
        let target = CGRect(x: -1130, y: -952, width: 920, height: 270)
        let slide = HistorySlide(target: target, screenBottom: -1040)
        XCTAssertEqual(slide.viewport.minY, -1040)
        XCTAssertEqual(slide.viewport.maxY, target.maxY)
        XCTAssertEqual(slide.content(at: 0).maxY, 0)
        let local = CGRect(origin: .zero, size: slide.viewport.size)
        for i in 0...40 {
            let contents = slide.content(at: CGFloat(i) / 40)
            XCTAssertEqual(contents.size, target.size)
            let visible = contents.intersection(local)
            if visible.isEmpty { continue }
            XCTAssertGreaterThanOrEqual(visible.minY + slide.viewport.minY, -1040)
            XCTAssertLessThanOrEqual(visible.maxY + slide.viewport.minY, target.maxY)
        }
        let last = slide.content(at: 1).offsetBy(dx: slide.viewport.minX, dy: slide.viewport.minY)
        XCTAssertEqual(last, target)
    }

    func testCurvesReverseAndClosingMidwayNeverJumpsForward() {
        for i in 0...60 {
            let t = CGFloat(i) / 60
            let open = HistorySlide.fraction(at: t, closing: false, start: 0)
            let closing = HistorySlide.fraction(at: 1 - t, closing: true, start: 1)
            XCTAssertEqual(open, closing, accuracy: 0.000001)
        }
        let interrupted: CGFloat = 0.57
        var last = interrupted
        for i in 0...60 {
            let closing = HistorySlide.fraction(at: CGFloat(i) / 60, closing: true, start: interrupted)
            XCTAssertLessThanOrEqual(closing, last)
            XCTAssertGreaterThanOrEqual(closing, 0)
            last = closing
        }
        XCTAssertEqual(last, 0)
        XCTAssertEqual(HistorySlide.fraction(at: 5, closing: false, start: 0), 1)
    }

    @MainActor func testInterruptedPresentationAndInstantCaptureCleanupStayIsolated() async throws {
        _ = NSApplication.shared
        let target = CGRect(x: 100, y: 90, width: 440, height: 270)
        func hiddenPanel() -> NSPanel {
            let panel = NSPanel(contentRect: target, styleMask: [.borderless], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: Text("Synthetic"))
            host.sizingOptions = []
            panel.contentView = host
            return panel
        }

        let motion = HistoryMotion()
        let first = hiddenPanel()
        let next = hiddenPanel()
        let original = next.contentView
        var activations = 0
        // Deliberately leave both panels offscreen. Only the caller can
        // activate a panel, and it is invoked once per explicit opening.
        motion.present(first, from: 0) { activations += 1 }
        motion.dismiss(first)
        motion.present(next, from: 0) { activations += 1 }
        motion.settle(next)
        XCTAssertNil(first.contentView)
        XCTAssertEqual(next.frame, target)
        XCTAssertTrue(motion.host(in: next) === original)
        XCTAssertEqual(original?.frame, CGRect(origin: .zero, size: target.size))
        try await Task.sleep(for: .milliseconds(380))
        XCTAssertEqual(activations, 2)
        XCTAssertTrue(motion.host(in: next) === original)
        XCTAssertFalse(next.isVisible)
        motion.dismiss(next, animated: false)
        XCTAssertNil(next.contentView)
        let third = hiddenPanel()
        motion.present(third, from: 0) {}
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertTrue(try XCTUnwrap(third.contentView).clipsToBounds)
            XCTAssertEqual(try XCTUnwrap(motion.host(in: third)).frame.maxY, 0)
            XCTAssertEqual(third.frame.minY, 0)
            // A sleeping or missing display must not strand a clipped panel.
            try await Task.sleep(for: .milliseconds(360))
            XCTAssertEqual(third.frame, target)
            XCTAssertEqual(motion.host(in: third)?.frame.origin, .zero)
        }
        motion.dismiss(third, animated: false)
        motion.dismiss(nil, animated: false)
        XCTAssertNil(third.contentView)
    }
}

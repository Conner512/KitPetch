import XCTest
import AppKit
import SwiftUI
@testable import KitPetch

final class CaptureBarRevisionTests: XCTestCase {
    @MainActor func testSwitchToManualOnlyAfterFirstFrameAndOnlyOnce() {
        let progress = CaptureProgress(tool: .scroll, video: .mp4)
        var choices: [CaptureProgress.Recovery] = []
        progress.retryScroll = { choices.append(.retry) }
        progress.manualScroll = { choices.append(.manual) }
        progress.phase = .running
        progress.automaticScroll = true
        progress.recoverScroll(.manual)
        XCTAssertTrue(choices.isEmpty)
        progress.scrollSize = "1630 px  ·  3 帧"
        progress.recoverScroll(.retry)
        XCTAssertTrue(choices.isEmpty)
        progress.recoverScroll(.manual)
        progress.recoverScroll(.manual)
        XCTAssertEqual(choices, [.manual])
        XCTAssertFalse(progress.automaticScroll)
        XCTAssertEqual(progress.scrollSize, "1630 px  ·  3 帧")
    }

    func testLiveSwitchStopsWheelEventsWithoutRequestingRestart() {
        var plan = ScrollProgress(automatic: true, now: 0)
        XCTAssertEqual(plan.advance(.appended, count: 1, now: 0.5, finishing: false), .scroll)
        plan.resume(automatic: false, now: 0.7)
        XCTAssertFalse(plan.automatic)
        XCTAssertFalse(plan.blocked)
        XCTAssertEqual(plan.advance(.appended, count: 2, now: 1, finishing: false), .wait)
        plan.resume(automatic: true, now: 1.3)
        XCTAssertFalse(plan.automatic)
        XCTAssertEqual(plan.advance(.unchanged, count: 2, now: 8, finishing: false), .wait)
        XCTAssertEqual(plan.advance(.unchanged, count: 2, now: 9, finishing: true), .finish(nil))
    }

    @MainActor func testScrollPickerIsPositionedForHandoff() throws {
        _ = NSApplication.shared
        for width in [360, 480, 546, 600, 860] {
            let bounds = CGRect(x: 0, y: 0, width: width, height: 530)
            let picker = RegionSelectionView(size: bounds.size, visible: bounds, scale: 2,
                                             state: CaptureProgress(tool: .scroll, video: .mp4))
            let selected = bounds.insetBy(dx: 30, dy: 135)
            picker.setSelection(selected)
            let bar = picker.bar
            XCTAssertTrue(bar.superview === picker)
            XCTAssertEqual(bar.frame, CaptureHUD.frame(around: selected, visible: bounds))
            XCTAssertFalse(bar.frame.intersects(selected))
            picker.layoutSubtreeIfNeeded()
            let rows = bar.subviews.compactMap { $0 as? NSStackView }
            XCTAssertEqual(rows.count, 2)
            for (i, row) in rows.enumerated() {
                XCTAssertTrue(bar.bounds.contains(row.frame), "\(width) \(row.frame)")
                XCTAssertFalse(rows.dropFirst(i+1).contains { row.frame.intersects($0.frame) })
            }
        }
    }

    @MainActor func testAutomaticScrollBarFitsRegularAndCompactWidths() throws {
        _ = NSApplication.shared
        let running = CaptureProgress(tool: .scroll, video: .mp4)
        running.phase = .running
        running.automaticScroll = true
        running.hint = "正在自动滚动"
        running.scrollSize = "3264 px  ·  6 帧"
        running.scrollThumbnail = try XCTUnwrap(DesignFixture.schedule().cgImage(forProposedRect: nil, context: nil, hints: nil))
        let blocked = CaptureProgress(tool: .scroll, video: .mp4)
        blocked.phase = .running
        blocked.automaticScroll = true
        blocked.scrollBlocked = true
        blocked.hint = "稍向上滚动后重试"
        blocked.scrollSize = running.scrollSize
        let proof = VStack(spacing: 20) {
            ForEach([CGFloat(620), 344], id: \.self) { width in
                ScrollControlStrip(state: running, end: {}, discard: {}, width: width)
                ScrollControlStrip(state: blocked, end: {}, discard: {}, width: width)
            }
        }
        .padding(30).background(LinearGradient(colors: [Color(red: 0.67, green: 0.86, blue: 1), Color.white, Color(red: 0.78, green: 0.89, blue: 1)],
                                               startPoint: .topLeading, endPoint: .bottomTrailing))
        .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: proof)
        renderer.scale = 2
        let rendered = try XCTUnwrap(renderer.cgImage)
        XCTAssertEqual(rendered.width, 1360)
        XCTAssertEqual(rendered.height, 912)
        guard let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] else { return }
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: rendered).representation(using: .png, properties: [:]))
        try png.write(to: directory.appendingPathComponent("ScrollBars.png"), options: .atomic)
    }
}

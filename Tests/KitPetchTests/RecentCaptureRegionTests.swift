import AppKit
import XCTest
@testable import KitPetch

@MainActor
final class RecentCaptureRegionTests: XCTestCase {
    private let display = RecentCaptureRegion.Display(uuid: "left", size: CGSize(width: 1440, height: 900),
                                                     scale: 2, pixels: CGSize(width: 2880, height: 1800), rotation: 0)
    private let rect = CGRect(x: 100.5, y: 250, width: 521, height: 310.5)

    func testRestoresOnlyForSameDisplayAndModeGeometry() {
        let recent = RecentCaptureRegion(display: display, rect: rect)
        XCTAssertEqual(recent.selection(on: display, for: .area), rect)
        XCTAssertEqual(recent.selection(on: display, for: .video), rect)
        for tool in [CaptureTool.scroll, .screen, .window] {
            XCTAssertNil(recent.selection(on: display, for: tool))
        }
        for other: RecentCaptureRegion.Display in [
            .init(uuid: "right", size: display.size, scale: 2, pixels: display.pixels, rotation: 0),
            .init(uuid: "left", size: CGSize(width: 1280, height: 800), scale: 2, pixels: display.pixels, rotation: 0),
            .init(uuid: "left", size: display.size, scale: 1, pixels: display.pixels, rotation: 0),
            .init(uuid: "left", size: display.size, scale: 2, pixels: CGSize(width: 2560, height: 1600), rotation: 0),
            .init(uuid: "left", size: display.size, scale: 2, pixels: display.pixels, rotation: 180)
        ] {
            XCTAssertNil(recent.selection(on: other, for: .area))
            XCTAssertNil(recent.selection(on: other, for: .video))
        }
    }

    func testRejectsDamagedAndOutOfBoundsRecords() throws {
        let name = "test-recent-area-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(Data("invalid".utf8), forKey: RecentCaptureRegion.key)
        XCTAssertNil(RecentCaptureRegion.load(from: defaults))
        for bad in [CGRect.zero, rect.offsetBy(dx: -101, dy: 0), rect.offsetBy(dx: 0, dy: 450),
                    rect.offsetBy(dx: 900, dy: 0), rect.offsetBy(dx: 0.25, dy: 0),
                    CGRect(x: 200, y: 50, width: -50, height: 150),
                    CGRect(x: CGFloat.nan, y: 50, width: 100, height: 100)] {
            let record = RecentCaptureRegion(display: display, rect: bad)
            XCTAssertNil(record.selection(on: display, for: .area))
            record.save(to: defaults)
            XCTAssertNil(RecentCaptureRegion.load(from: defaults))
        }
        let tiny = CGRect(x: 8.5, y: 28, width: 2, height: 2)
        let record = RecentCaptureRegion(display: display, rect: tiny)
        XCTAssertEqual(record.selection(on: display, for: .area), tiny)
        XCTAssertNil(record.selection(on: display, for: .video))
    }

    private func buttons(_ view: NSView) -> [NSButton] {
        if let button = view as? NSButton { return [button] }
        return view.subviews.flatMap { buttons($0) }
    }

    private func drag(_ view: RegionSelectionView, from start: CGPoint, to end: CGPoint,
                      flags: NSEvent.ModifierFlags = []) throws {
        let panel = try XCTUnwrap(view.window)
        XCTAssertFalse(panel.isVisible)
        func mouse(_ type: NSEvent.EventType, _ p: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(p, to: nil), modifierFlags: flags,
                                            timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                                            eventNumber: 1, clickCount: 1, pressure: 1))
        }
        view.mouseDown(with: try mouse(.leftMouseDown, start))
        view.mouseDragged(with: try mouse(.leftMouseDragged, end))
        view.mouseUp(with: try mouse(.leftMouseUp, end))
    }

    func testConfirmedScreenshotsAndStartedRecordingsShareOneRectAndCancelLeavesItAlone() throws {
        _ = NSApplication.shared
        let name = "test-recent-area-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let screen = display
        let frame = CGRect(origin: .zero, size: screen.size)
        let panel = RegionPanel(displayFrame: frame, screen: nil)
        defer { panel.close() }
        var actions = [RegionAction]()
        var canceled = false
        func open(_ tool: CaptureTool) -> RegionSelectionView {
            let state = CaptureProgress(tool: tool, video: .gif)
            let view = RegionSelectionView(size: frame.size, visible: frame, scale: screen.scale, state: state)
            view.onCancel = { canceled = true }
            view.onConfirm = { selected, action in
                actions.append(action)
                RecentCaptureRegion(display: screen, rect: selected).save(to: defaults)
            }
            panel.contentView = view
            if let saved = RecentCaptureRegion.load(from: defaults)?.selection(on: screen, for: tool) {
                view.setSelection(saved)
            }
            return view
        }
        let still = open(.area)
        XCTAssertFalse(still.hasSelection)
        try drag(still, from: rect.origin, to: CGPoint(x: rect.maxX, y: rect.maxY))
        XCTAssertNil(RecentCaptureRegion.load(from: defaults))
        XCTAssertTrue(actions.isEmpty)
        still.pressReturn()
        XCTAssertEqual(actions, [.captureStill])
        XCTAssertEqual(RecentCaptureRegion.load(from: defaults)?.rect, rect)

        let video = open(.video)
        XCTAssertTrue(video.hasSelection)
        video.pressReturn()
        let center = CGPoint(x: rect.midX, y: rect.midY)
        try drag(video, from: center, to: CGPoint(x: center.x + 25, y: center.y + 10))
        let corner = CGPoint(x: rect.maxX + 25, y: rect.maxY + 10)
        try drag(video, from: corner, to: CGPoint(x: corner.x + 80, y: corner.y + 40))
        XCTAssertEqual(actions, [.captureStill])
        XCTAssertEqual(RecentCaptureRegion.load(from: defaults)?.rect, rect)
        try XCTUnwrap(buttons(video).first { $0.title == "开始录制" }).performClick(nil)
        XCTAssertEqual(actions, [.captureStill, .startRecording])
        let recorded = CGRect(x: rect.minX + 25, y: rect.minY + 10, width: rect.width + 80, height: rect.height + 40)
        XCTAssertEqual(RecentCaptureRegion.load(from: defaults)?.rect, recorded)

        let another = open(.area)
        XCTAssertTrue(another.hasSelection)
        try drag(another, from: .zero, to: CGPoint(x: 200, y: 200))
        panel.cancelOperation(nil)
        XCTAssertTrue(canceled)
        XCTAssertEqual(actions, [.captureStill, .startRecording])
        XCTAssertEqual(RecentCaptureRegion.load(from: defaults)?.rect, recorded)
        let restored = open(.area)
        try XCTUnwrap(buttons(restored).first { $0.title == "确认截图" }).performClick(nil)
        XCTAssertEqual(actions, [.captureStill, .startRecording, .captureStill])
        XCTAssertEqual(RecentCaptureRegion.load(from: defaults)?.rect, recorded)
        let data = try XCTUnwrap(defaults.data(forKey: RecentCaptureRegion.key))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["display", "rect"])
    }

    func testRestoredFullRecordingRegionCanBeClearedWithoutStartingOrChangingFormat() throws {
        _ = NSApplication.shared
        for (width, format) in [(360, RecordingFormat.gif), (1440, .mov)] {
            let frame = CGRect(x: 0, y: 0, width: width, height: 800)
            let panel = RegionPanel(displayFrame: frame, screen: nil)
            defer { panel.close() }
            let state = CaptureProgress(tool: .video, video: format)
            let view = RegionSelectionView(size: frame.size, visible: frame, scale: 2, state: state)
            panel.contentView = view
            view.onConfirm = { _, _ in XCTFail("Changing the selection must not start capture") }
            let full = try XCTUnwrap(buttons(view).first { $0.accessibilityLabel() == "全屏" })
            let start = try XCTUnwrap(buttons(view).first { $0.title == "开始录制" })
            view.setSelection(frame)
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(full.accessibilityLabel(), "重新框选")
            XCTAssertNotNil(full.image)
            XCTAssertTrue(view.bar.bounds.contains(full.convert(full.bounds, to: view.bar)))
            XCTAssertTrue(start.isEnabled)
            full.performClick(nil)
            XCTAssertFalse(view.hasSelection)
            XCTAssertFalse(start.isEnabled)
            XCTAssertEqual(full.accessibilityLabel(), "全屏")
            try drag(view, from: CGPoint(x: 64, y: 320), to: CGPoint(x: 264, y: 600))
            XCTAssertTrue(start.isEnabled)
            XCTAssertEqual(full.accessibilityLabel(), "全屏")
            full.performClick(nil)
            XCTAssertEqual(full.accessibilityLabel(), "重新框选")
            XCTAssertEqual(state.phase, .selecting)
            XCTAssertEqual(state.format, format)
        }
    }

    func testStillActionsFitAndCanReselectEvenFromFullScreen() throws {
        _ = NSApplication.shared
        for width in [360, 546, 620, 1440] {
            let frame = CGRect(x: 0, y: 0, width: width, height: 800)
            let panel = RegionPanel(displayFrame: frame, screen: nil)
            defer { panel.close() }
            let view = RegionSelectionView(size: frame.size, visible: frame, scale: 2,
                                           state: CaptureProgress(tool: .area, video: .mp4))
            panel.contentView = view
            let reset = try XCTUnwrap(buttons(view).first { $0.title == "重新框选" })
            let confirm = try XCTUnwrap(buttons(view).first { $0.title == "确认截图" })
            XCTAssertFalse(confirm.isEnabled)
            var results = [CGRect]()
            view.onConfirm = { selected, _ in results.append(selected) }
            view.setSelection(frame)
            view.layoutSubtreeIfNeeded()
            XCTAssertTrue(frame.contains(view.bar.frame))
            let rows = view.bar.subviews.compactMap { $0 as? NSStackView }
            XCTAssertEqual(rows.count, 2)
            for row in rows {
                XCTAssertTrue(view.bar.bounds.contains(row.frame), "\(width) \(row.frame)")
            }
            XCTAssertFalse(rows[0].frame.intersects(rows[1].frame), "\(width) \(rows.map(\.frame))")
            let start = CGPoint(x: 50, y: 300)
            try drag(view, from: start, to: CGPoint(x: 52, y: 302), flags: .option)
            XCTAssertTrue(results.isEmpty)
            view.confirmSelection()
            XCTAssertEqual(results, [CGRect(x: 50, y: 300, width: 2, height: 2)])
            reset.performClick(nil)
            XCTAssertFalse(confirm.isEnabled)
            view.pressReturn()
            XCTAssertEqual(results.count, 1)
        }
    }
}

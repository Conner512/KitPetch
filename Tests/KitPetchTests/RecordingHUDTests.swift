import AppKit
import XCTest
@testable import KitPetch

final class RecordingHUDTests: XCTestCase {
    private func label(_ key: String) -> String { RecordingStrings.text(key) }

    @MainActor private func press(_ title: String, in row: NSView) throws {
        let button = try XCTUnwrap(([row] + row.subviews).compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == title }, title)
        let window = try XCTUnwrap(row.window)
        XCTAssertTrue(window.isVisible)
        XCTAssertFalse(window.ignoresMouseEvents)
        XCTAssertTrue(button.isEnabled)
        XCTAssertFalse(button.isHidden)
        XCTAssertTrue(button.sendAction(button.action, to: button.target))
    }

    @MainActor func testIndependentWindowsRetainInkThroughFoldAndCleanUp() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.screens.first, screen.visibleFrame.width >= 600 else {
            throw XCTSkip("需要已连接显示器的桌面会话。")
        }
        let progress = CaptureProgress(tool: .video, video: .mp4)
        progress.phase = .starting
        let strip = CaptureStrip(state: progress, togglePause: {}, end: {}, discard: {})
        let area = CGRect(x: screen.visibleFrame.midX - 120, y: screen.visibleFrame.midY - 80,
                          width: 240, height: 160)
        let hud = RecordingHUD(screen: screen, selection: area, strip: strip, placement: .menu)
        defer { hud.close() }
        let bars = hud.controls
        let windows = try [bars.main, bars.tools, bars.details, bars.style, bars.capsule].map { try XCTUnwrap($0.window) }
        let main = windows[0], tools = windows[1], details = windows[2], color = windows[3], capsule = windows[4]
        XCTAssertEqual(windows.filter(\.isVisible), [capsule])
        progress.phase = .running
        hud.changePhase(.running)
        try press(label("expand"), in: bars.capsule)
        try press(label("annotate"), in: bars.main)
        try press(label("more"), in: bars.tools)
        XCTAssertTrue(hud.ink.enabled)
        XCTAssertTrue(details.isVisible)
        XCTAssertLessThan(main.frame.maxY, capsule.frame.minY)
        XCTAssertEqual(main.frame.midX, screen.frame.midX, accuracy: 1)
        XCTAssertLessThan(details.frame.maxY, tools.frame.minY)
        XCTAssertLessThan(tools.frame.maxY, main.frame.minY)
        let original = tools.frame
        try press(label("style"), in: bars.tools)
        XCTAssertFalse(details.isVisible)
        XCTAssertTrue(color.isVisible)
        XCTAssertEqual(tools.frame, original)
        XCTAssertLessThan(color.frame.maxY, tools.frame.minY)
        let paletteFrame = color.frame
        for (tool, thickness, weight) in [("marker", "thick", CGFloat(6)), ("pen", "thin", CGFloat(2))] {
            try press(label(tool), in: bars.tools)
            XCTAssertNil(bars.detail)
            XCTAssertTrue(color.ignoresMouseEvents)
            try press(label("style"), in: bars.tools)
            try press(RecordingStrings.text("width", label(thickness)), in: bars.style)
            XCTAssertEqual(hud.ink.weight, weight)
            XCTAssertEqual(bars.detail, .style)
            XCTAssertTrue(color.isVisible)
            XCTAssertEqual(color.frame, paletteFrame)
            XCTAssertEqual(color.frame.size, CGSize(width: 236, height: 96))
            XCTAssertEqual(bars.style.bounds.size, color.frame.size)
            XCTAssertEqual(tools.frame.minY - color.frame.maxY, 8, accuracy: 1)
            XCTAssertEqual(tools.frame, original)
        }
        let outside = CGPoint(x: area.minX, y: screen.visibleFrame.minY)
        hud.checkMouse(at: 0, mouse: CGPoint(x: color.frame.midX, y: color.frame.midY))
        hud.checkMouse(at: 20, mouse: CGPoint(x: tools.frame.midX, y: tools.frame.midY))
        hud.checkMouse(at: 21, mouse: outside)
        hud.checkMouse(at: 25.8, mouse: outside)
        XCTAssertFalse(main.ignoresMouseEvents)
        hud.checkMouse(at: 25.9, mouse: CGPoint(x: main.frame.midX, y: main.frame.midY))
        hud.checkMouse(at: 26, mouse: outside)
        hud.checkMouse(at: 30.99, mouse: outside)
        XCTAssertFalse(main.ignoresMouseEvents)
        hud.checkMouse(at: 31, mouse: outside)
        XCTAssertTrue(main.ignoresMouseEvents)
        XCTAssertTrue(hud.ink.enabled)
        try press(label("expand"), in: bars.capsule)
        XCTAssertFalse(tools.ignoresMouseEvents)
        XCTAssertTrue(color.ignoresMouseEvents)
        try press(label("eraser"), in: bars.tools)
        try press(RecordingStrings.text("eraserSize", 32), in: bars.tools)
        XCTAssertEqual(hud.ink.eraserSize, .extraLarge)
        XCTAssertEqual(tools.frame, original)
        progress.phase = .paused
        hud.changePhase(.paused)
        XCTAssertTrue(tools.ignoresMouseEvents)
        progress.phase = .running
        hud.changePhase(.running)
        XCTAssertEqual(hud.ink.eraserSize, .extraLarge)
        try press(RecordingStrings.text("eraserSize", 8), in: bars.tools)
        XCTAssertEqual(hud.ink.eraserSize, .small)
        try press(label("pointer"), in: bars.tools)
        XCTAssertFalse(hud.ink.enabled)
        hud.setHidden(true)
        XCTAssertFalse(windows.contains(where: \.isVisible))
        hud.setHidden(false)
        XCTAssertTrue(main.isVisible && tools.isVisible && capsule.isVisible)
        hud.close()
        XCTAssertFalse(windows.contains(where: \.isVisible))
    }
}

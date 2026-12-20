import AppKit
import XCTest
@testable import KitPetch

final class CapturePaletteWindowTests: XCTestCase {
    /// A direct panel.sendEvent bypasses the WindowServer hit mask. Ask which
    /// window would receive each press without posting any desktop input.
    @MainActor func testWindowServerTargetsTheEntireToolbarBeforeHover() async throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.screens.first(where: {
            PaletteLayout(in: $0.visibleFrame).frame.size == PaletteLayout.regularSize
        }) else { throw XCTSkip("需要可显示单行截图工具栏的桌面会话。") }

        let palette = CapturePalette()
        defer { palette.close() }
        palette.present(on: screen, select: { _ in }, dismiss: {})
        let panel = try XCTUnwrap(NSApp.windows.first {
            $0.isVisible && $0.title == ShortcutAction.allInOne.title
        } as? NSPanel)
        try XCTSkipUnless(panel.windowNumber > 0, "需要 WindowServer 窗口编号。")

        // Move the panel, never the pointer. A highlighted tile supplies its
        // own background and could mask a hole in the unhighlighted button.
        if panel.frame.contains(NSEvent.mouseLocation) {
            panel.setFrameOrigin(NSPoint(x: panel.frame.minX, y: screen.visibleFrame.maxY - panel.frame.height))
        }
        panel.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        try XCTSkipIf(panel.frame.contains(NSEvent.mouseLocation), "请将指针移出工具栏后重试。")
        XCTAssertTrue(palette.isVisible)

        func check(_ x: CGFloat, _ top: CGFloat, _ label: String) {
            let point = panel.convertPoint(toScreen: NSPoint(x: x, y: panel.frame.height - top))
            XCTAssertEqual(NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0),
                           panel.windowNumber, "\(label) (\(x), \(top))")
        }
        check(26, 49, "关闭")
        check(10, 49, "关闭按钮留白")
        check(150, 49, "按钮间隙")
        for (tool, center) in zip(CaptureTool.allCases, [104, 197, 290, 383, 476] as [CGFloat]) {
            check(center, 42, tool.title)
            check(center, 49, tool.title)
            check(center, 68, tool.title)
            check(center - 35, 49, tool.title)
            check(center + 35, 49, tool.title)
        }
    }
}

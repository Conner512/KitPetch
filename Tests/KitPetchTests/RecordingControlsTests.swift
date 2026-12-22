import AppKit
import XCTest
@testable import KitPetch

final class RecordingControlsTests: XCTestCase {
    @MainActor private func button(_ name: String, in view: NSView) throws -> NSButton {
        try XCTUnwrap(view.subviews.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == name }, name)
    }

    @MainActor private func click(_ button: NSButton) {
        XCTAssertFalse(button.isHidden)
        XCTAssertTrue(button.isEnabled)
        XCTAssertTrue(button.acceptsFirstMouse(for: nil))
        XCTAssertTrue(button.sendAction(button.action, to: button.target))
    }

    @MainActor func testCapsuleAndMainRowFollowRecordingThroughPauseAndSaving() throws {
        _ = NSApplication.shared
        let progress = CaptureProgress(tool: .video, video: .mp4)
        progress.phase = .starting
        let ink = RecordingInkController(frame: CGRect(x: 0, y: 0, width: 640, height: 480), output: RecordingInkOutput())
        defer { ink.close() }
        var actions: [String] = []
        let strip = CaptureStrip(state: progress, togglePause: {
            progress.phase = progress.phase == .running ? .paused : .running
        }, end: { actions.append("end") }, discard: { actions.append("cancel") })
        let controls = RecordingControls(strip: strip, ink: ink)
        controls.onToggleInk = { actions.append("ink") }
        controls.onToggleMenu = { actions.append("capsule") }
        controls.onFold = { actions.append("fold") }
        let main = controls.main
        let capsule = try XCTUnwrap(controls.capsule as? NSButton)
        controls.refresh(menu: true, expanded: false, above: false)
        XCTAssertEqual(main.frame.size, RecordingControls.mainSize(menu: true))
        XCTAssertEqual(capsule.accessibilityLabel(), "展开录制控制")
        click(capsule)
        controls.refresh(menu: true, expanded: true, above: false)
        click(try button("取消启动录制", in: main))
        progress.phase = .running
        progress.elapsed = 211
        for view in [main, capsule] {
            XCTAssertTrue(view.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue == "03:31" })
        }
        click(try button("切换批注", in: main))
        click(try button("暂停录制", in: main))
        XCTAssertEqual(progress.phase, .paused)
        XCTAssertFalse(try button("切换批注", in: main).isEnabled)
        click(try button("收起录制栏", in: main))
        click(capsule)
        click(try button("继续录制", in: main))
        XCTAssertEqual(progress.phase, .running)
        controls.refresh(menu: false, expanded: true, above: true)
        XCTAssertEqual(main.frame.size, RecordingControls.mainSize(menu: false))
        XCTAssertTrue(try button("收起录制栏", in: main).isHidden)
        click(try button("结束录制", in: main))
        progress.phase = .saving
        XCTAssertTrue(main.subviews.compactMap { $0 as? NSButton }.allSatisfy(\.isHidden))
        XCTAssertEqual(actions, ["capsule", "cancel", "ink", "fold", "capsule", "end"])
    }

    @MainActor func testToolSelectionAndPaletteChangesKeepAnnotationRowInPlace() throws {
        _ = NSApplication.shared
        let progress = CaptureProgress(tool: .video, video: .gif)
        progress.phase = .running
        let strip = CaptureStrip(state: progress, togglePause: {}, end: {}, discard: {})
        let ink = RecordingInkController(frame: CGRect(x: 0, y: 0, width: 480, height: 270), output: RecordingInkOutput())
        defer { ink.close() }
        let controls = RecordingControls(strip: strip, ink: ink)
        controls.onChange = { [weak controls] in
            controls?.refresh(menu: false, expanded: true, above: true, toolsOpen: true)
        }
        let tools = controls.tools
        let frame = tools.frame
        let more = try button("更多批注工具", in: tools)
        let style = try button("颜色与粗细", in: tools)
        click(try button("画笔", in: tools))
        XCTAssertTrue(ink.enabled)
        click(more)
        XCTAssertEqual(controls.detail, .more)
        click(style)
        XCTAssertEqual(controls.detail, .style)
        click(try button("蓝色", in: controls.style))
        click(try button("笔迹粗细 · 粗", in: controls.style))
        XCTAssertEqual(ink.weight, 6)
        XCTAssertEqual(try XCTUnwrap(ink.color.usingColorSpace(.sRGB)).blueComponent, 1, accuracy: 0.001)
        XCTAssertEqual(ink.lifetime, 5)
        XCTAssertNotNil(try button("新笔迹保留时间 · 5 秒", in: tools).image)
        click(more)
        XCTAssertEqual(controls.detail, .more)
        let keys = try button("按键显示", in: controls.details)
        XCTAssertEqual(keys.isEnabled, RecordingInkController.canShowKeys)
        XCTAssertFalse(ink.showKeys)
        let highlight = try button("点击高亮", in: controls.details)
        click(highlight)
        XCTAssertTrue(ink.showClicks)
        click(highlight)
        XCTAssertFalse(ink.showClicks)
        click(try button("切回鼠标", in: tools))
        XCTAssertFalse(ink.enabled)
        XCTAssertNil(controls.detail)
        let groups: [(NSView, [(String, RecordingInkTool)])] = [
            (tools, [("画笔", .pen), ("荧光笔", .marker), ("箭头", .arrow), ("矩形", .rectangle)]),
            (controls.details, [("激光笔", .laser), ("聚光灯", .spotlight), ("放大镜", .magnifier), ("马赛克", .mosaic),
                                ("步骤编号", .step), ("椭圆", .ellipse), ("文字", .text), ("橡皮擦", .eraser)])
        ]
        for (view, choices) in groups {
            for (title, expected) in choices {
                if view === controls.details { click(more) }
                let choice = try button(title, in: view)
                XCTAssertNotNil(choice.image, title)
                click(choice)
                XCTAssertEqual(ink.tool, expected)
                XCTAssertTrue(ink.enabled)
                XCTAssertEqual(tools.frame, frame)
                XCTAssertNil(controls.detail)
            }
        }
        XCTAssertFalse(style.isEnabled)
        XCTAssertFalse(try button("撤销上一笔", in: tools).isEnabled)
        XCTAssertFalse(try button("清空笔迹", in: tools).isEnabled)
    }

    @MainActor func testNonactivatingBarsDeliverClicksToButtonsAcrossDecorations() throws {
        _ = NSApplication.shared
        let progress = CaptureProgress(tool: .video, video: .mov)
        progress.phase = .running
        let strip = CaptureStrip(state: progress, togglePause: {}, end: {}, discard: {})
        let ink = RecordingInkController(frame: CGRect(x: 0, y: 0, width: 720, height: 480), output: RecordingInkOutput())
        defer { ink.close() }
        let controls = RecordingControls(strip: strip, ink: ink)
        for menu in [true, false] {
            controls.refresh(menu: menu, expanded: true, above: menu, toolsOpen: true)
            for row in [controls.main, controls.tools, controls.details, controls.style, controls.capsule] {
                let panel = NSPanel(contentRect: row.bounds, styleMask: [.borderless, .nonactivatingPanel],
                                    backing: .buffered, defer: false)
                panel.isReleasedWhenClosed = false
                panel.contentView = row
                defer { panel.contentView = nil; panel.close() }
                row.layoutSubtreeIfNeeded()
                let items = row.subviews.filter { ($0 is NSButton || $0 is NSSwitch) && !$0.isHidden }
                for (index, button) in items.enumerated() {
                    XCTAssertTrue(row.bounds.contains(button.frame))
                    XCTAssertTrue(items.dropFirst(index + 1).allSatisfy { !$0.frame.intersects(button.frame) })
                    let center = CGPoint(x: button.frame.midX, y: button.frame.midY)
                    XCTAssertTrue(row.hitTest(center) === button, "\(button.toolTip ?? "") intercepted")
                }
                if row === controls.capsule {
                    for height: CGFloat in [22, 27, 38] {
                        panel.setContentSize(CGSize(width: 82, height: height))
                        for child in row.subviews where !child.isHidden {
                            XCTAssertTrue(row.bounds.contains(child.frame))
                            XCTAssertTrue(row.hitTest(child.frame.centerPointForRecording) === row)
                        }
                    }
                }
            }
        }
    }
}

private extension CGRect {
    var centerPointForRecording: CGPoint { CGPoint(x: midX, y: midY) }
}

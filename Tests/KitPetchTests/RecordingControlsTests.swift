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

    @MainActor func testMarkerPaletteWidthsAreIndependentAndAffectOnlyNewStrokes() throws {
        _ = NSApplication.shared
        let progress = CaptureProgress(tool: .video, video: .mp4)
        progress.phase = .running
        let strip = CaptureStrip(state: progress, togglePause: {}, end: {}, discard: {})
        let bounds = CGRect(x: 0, y: 0, width: 120, height: 120)
        let ink = RecordingInkController(frame: bounds, output: RecordingInkOutput())
        defer { ink.close() }
        let controls = RecordingControls(strip: strip, ink: ink)
        let tools = controls.tools
        controls.onChange = { [weak controls] in
            controls?.refresh(menu: false, expanded: true, above: true, toolsOpen: true)
        }
        click(try button("荧光笔", in: tools))
        XCTAssertNil(controls.detail)
        click(try button("颜色与粗细", in: tools))
        XCTAssertEqual(controls.detail, .style)
        var history = RecordingInkHistory(bounds: bounds)
        let widths: [CGFloat] = [9.6, 16.8, 28.8]
        for (index, name) in ["细", "中", "粗"].enumerated() {
            click(try button("笔迹粗细 · \(name)", in: controls.style))
            XCTAssertTrue(ink.enabled)
            XCTAssertEqual(ink.tool, .marker)
            XCTAssertEqual(controls.detail, .style)
            let y = 20 + index * 40
            history.begin(ink.tool, at: CGPoint(x: 10, y: y), color: ink.color.cgColor,
                          weight: ink.weight, lifetime: ink.lifetime, now: 0)
            history.move(to: CGPoint(x: 100, y: y), now: 0.1)
            history.finish(at: 0.2)
        }
        click(try button("蓝色", in: controls.style))
        XCTAssertEqual(ink.weight, 6)
        click(try button("笔迹粗细 · 细", in: controls.style))
        XCTAssertEqual(ink.weight, 2)
        XCTAssertEqual(try XCTUnwrap(ink.color.usingColorSpace(.sRGB)).blueComponent, 1, accuracy: 0.001)
        XCTAssertFalse(try button("新笔迹保留时间 · 5 秒", in: tools).isHidden)
        click(try button("画笔", in: tools))
        XCTAssertEqual(ink.weight, 3.5)
        click(try button("颜色与粗细", in: tools))
        click(try button("笔迹粗细 · 粗", in: controls.style))
        click(try button("荧光笔", in: tools))
        XCTAssertEqual(ink.weight, 2)
        click(try button("画笔", in: tools))
        XCTAssertEqual(ink.weight, 6)

        // The three earlier strokes must retain distinct widths even after
        // another palette change. Measure a cross-section in the rendered image.
        let scene = history.drawing(at: 0.3)
        let context = try XCTUnwrap(CGContext(data: nil, width: 120, height: 120, bitsPerComponent: 8,
            bytesPerRow: 480, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        scene.draw(in: context, source: nil)
        context.flush()
        let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        for (i, expected) in widths.enumerated() {
            let band = (i * 40)..<(i * 40 + 40)
            let height = band.filter { pixels[(119 - $0) * 480 + 60 * 4 + 3] > 48 }.count
            XCTAssertEqual(CGFloat(height), expected, accuracy: 1)
        }
    }

    @MainActor func testMarkerAndPenShareOneColorAndWidthPaletteWithoutInlineWidths() throws {
        _ = NSApplication.shared
        let progress = CaptureProgress(tool: .video, video: .mov)
        progress.phase = .running
        let strip = CaptureStrip(state: progress, togglePause: {}, end: {}, discard: {})
        let ink = RecordingInkController(frame: CGRect(x: 0, y: 0, width: 640, height: 480), output: RecordingInkOutput())
        defer { ink.close() }
        let controls = RecordingControls(strip: strip, ink: ink)
        let tools = controls.tools, style = controls.style
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 442, height: 172))
        let panel = NSPanel(contentRect: host.bounds, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.contentView = host
        defer { panel.close() }
        host.addSubview(tools)
        host.addSubview(style)
        style.setFrameOrigin(CGPoint(x: 0, y: 60))
        controls.onChange = { [weak controls] in
            controls?.refresh(menu: true, expanded: true, above: false, toolsOpen: true)
        }
        let colors = ["红色", "橙色", "绿色", "蓝色", "紫色", "白色"]
        let widths = ["细", "中", "粗"].map { "笔迹粗细 · \($0)" }
        let initialColor = try button("颜色与粗细", in: tools).frame
        let initialDuration = try button("新笔迹保留时间 · 5 秒", in: tools).frame
        for (seconds, title) in [(10, "10 秒"), (0, "常驻")] {
            ink.lifetime = TimeInterval(seconds)
            for name in ["荧光笔", "画笔"] {
                click(try button(name, in: tools))
                XCTAssertNil(controls.detail)
                let color = try button("颜色与粗细", in: tools)
                XCTAssertEqual(color.frame, initialColor)
                click(color)
                host.layoutSubtreeIfNeeded()
                XCTAssertEqual(controls.detail, .style)
                XCTAssertEqual(style.accessibilityLabel(), "颜色与粗细")
                XCTAssertEqual(style.frame.size, CGSize(width: 236, height: 96))
                let labels = style.subviews.compactMap { $0 as? NSButton }.filter { !$0.isHidden }
                    .compactMap { $0.accessibilityLabel() }
                XCTAssertEqual(labels.sorted(), (colors + widths).sorted())
                let toolbar = tools.subviews.compactMap { $0 as? NSButton }.filter { !$0.isHidden }
                XCTAssertFalse(toolbar.contains { ($0.accessibilityLabel() ?? "").contains("粗细 ·") })
                XCTAssertEqual(tools.frame.size, CGSize(width: 442, height: 48))
                let duration = try button("新笔迹保留时间 · \(title)", in: tools)
                XCTAssertEqual(duration.frame, initialDuration)
                XCTAssertFalse(duration.isHidden)
                XCTAssertTrue(duration.isEnabled)
                XCTAssertNotNil(duration.action)
                XCTAssertEqual(ink.lifetime, TimeInterval(seconds))
                checkHitTargets(tools)
                checkHitTargets(style)
            }
        }
    }

    @MainActor private func checkHitTargets(_ row: NSView) {
        let items = row.subviews.filter { ($0 is NSButton || $0 is NSSwitch) && !$0.isHidden }
        for (index, button) in items.enumerated() {
            XCTAssertTrue(row.bounds.contains(button.frame))
            XCTAssertTrue(items.dropFirst(index + 1).allSatisfy { !$0.frame.intersects(button.frame) })
            let center = row.convert(button.frame.centerPointForRecording, to: row.superview)
            XCTAssertTrue(row.hitTest(center) === button, "\(button.toolTip ?? "") intercepted")
        }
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
                checkHitTargets(row)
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

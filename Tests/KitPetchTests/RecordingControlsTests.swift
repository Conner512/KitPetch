import AppKit
import XCTest
@testable import KitPetch

final class RecordingControlsTests: XCTestCase {
    private func label(_ key: String) -> String { RecordingStrings.text(key) }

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
        XCTAssertEqual(capsule.accessibilityLabel(), label("expand"))
        click(capsule)
        controls.refresh(menu: true, expanded: true, above: false)
        click(try button(label("cancel"), in: main))
        progress.phase = .running
        progress.elapsed = 211
        for view in [main, capsule] {
            XCTAssertTrue(view.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue == "03:31" })
        }
        click(try button(label("annotate"), in: main))
        click(try button(label("pause"), in: main))
        XCTAssertEqual(progress.phase, .paused)
        XCTAssertFalse(try button(label("annotate"), in: main).isEnabled)
        click(try button(label("fold"), in: main))
        click(capsule)
        click(try button(label("resume"), in: main))
        XCTAssertEqual(progress.phase, .running)
        controls.refresh(menu: false, expanded: true, above: true)
        XCTAssertEqual(main.frame.size, RecordingControls.mainSize(menu: false))
        XCTAssertTrue(try button(label("fold"), in: main).isHidden)
        click(try button(label("stop"), in: main))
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
        let more = try button(label("more"), in: tools)
        let style = try button(label("style"), in: tools)
        click(try button(label("pen"), in: tools))
        XCTAssertTrue(ink.enabled)
        click(more)
        XCTAssertEqual(controls.detail, .more)
        click(style)
        XCTAssertEqual(controls.detail, .style)
        click(try button(label("blue"), in: controls.style))
        click(try button(RecordingStrings.text("width", label("thick")), in: controls.style))
        XCTAssertEqual(ink.weight, 6)
        XCTAssertEqual(try XCTUnwrap(ink.color.usingColorSpace(.sRGB)).blueComponent, 1, accuracy: 0.001)
        XCTAssertEqual(ink.lifetime, 0)
        XCTAssertNotNil(try button(RecordingStrings.text("duration", label("permanent")), in: tools).image)
        click(more)
        XCTAssertEqual(controls.detail, .more)
        let keys = try button(label("keys"), in: controls.details)
        XCTAssertEqual(keys.isEnabled, RecordingInkController.canShowKeys)
        XCTAssertFalse(ink.showKeys)
        let highlight = try button(label("clicks"), in: controls.details)
        click(highlight)
        XCTAssertTrue(ink.showClicks)
        click(highlight)
        XCTAssertFalse(ink.showClicks)
        click(try button(label("pointer"), in: tools))
        XCTAssertFalse(ink.enabled)
        XCTAssertNil(controls.detail)
        let groups: [(NSView, [RecordingInkTool])] = [
            (tools, [.pen, .marker, .eraser, .arrow, .rectangle]),
            (controls.details, [.laser, .spotlight, .magnifier, .mosaic,
                                .step, .ellipse, .text])
        ]
        for (view, choices) in groups {
            for expected in choices {
                let title = label(expected.rawValue)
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
        XCTAssertTrue(style.isEnabled)
        XCTAssertFalse(try button(label("undo"), in: tools).isEnabled)
        XCTAssertFalse(try button(label("clear"), in: tools).isEnabled)
    }

    @MainActor func testEraserSharesOptionsSlotWithoutCoveringControlsOrChangingStrokeSettings() throws {
        _ = NSApplication.shared
        let progress = CaptureProgress(tool: .video, video: .mp4)
        progress.phase = .running
        let strip = CaptureStrip(state: progress, togglePause: {}, end: {}, discard: {})
        let ink = RecordingInkController(frame: CGRect(x: 0, y: 0, width: 480, height: 270), output: RecordingInkOutput())
        defer { ink.close() }
        let controls = RecordingControls(strip: strip, ink: ink)
        let tools = controls.tools
        let panel = NSPanel(contentRect: tools.bounds, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.contentView = tools
        defer { panel.close() }
        controls.onChange = { [weak controls] in
            controls?.refresh(menu: false, expanded: true, above: true, toolsOpen: true)
        }
        let eraser = try button(label("eraser"), in: tools)
        let sizes = try RecordingEraserSize.allCases.map {
            try button(RecordingStrings.text("eraserSize", $0.rawValue), in: tools)
        }
        let color = try button(label("style"), in: tools)
        let timer = try button(RecordingStrings.text("duration", label("permanent")), in: tools)
        let undo = try button(label("undo"), in: tools)
        let undoFrame = undo.frame
        let original = tools.frame
        click(try button(label("marker"), in: tools))
        click(color)
        click(try button(RecordingStrings.text("width", label("thick")), in: controls.style))
        ink.lifetime = 10
        XCTAssertTrue(sizes.allSatisfy(\.isHidden))
        click(eraser)
        XCTAssertNil(controls.detail)
        XCTAssertTrue(color.isHidden && timer.isHidden)
        XCTAssertEqual(sizes[1].accessibilityValue() as? Bool, true)
        checkHitTargets(tools)
        var preview: CGFloat = 0
        for (index, size) in RecordingEraserSize.allCases.enumerated() {
            let button = sizes[index]
            let diameter = try XCTUnwrap(button.image).size.width
            XCTAssertGreaterThan(diameter, preview)
            preview = diameter
            XCTAssertTrue(button.title.isEmpty)
            XCTAssertEqual(button.toolTip, button.accessibilityLabel())
            XCTAssertEqual(button.frame.width, 32)
            click(button)
            XCTAssertEqual(ink.eraserSize, size)
            XCTAssertEqual(sizes.filter { ($0.accessibilityValue() as? Bool) == true }, [button])
            XCTAssertEqual(undo.frame, undoFrame)
            XCTAssertEqual(tools.frame, original)
        }
        click(try button(label("pointer"), in: tools))
        XCTAssertTrue(sizes.allSatisfy(\.isHidden))
        XCTAssertFalse(color.isHidden || timer.isHidden)
        click(try button(label("marker"), in: tools))
        XCTAssertEqual(ink.weight, 6)
        XCTAssertEqual(ink.lifetime, 10)
        XCTAssertEqual(timer.title, "10s")
        checkHitTargets(tools)
        click(eraser)
        XCTAssertEqual(ink.eraserSize, .extraLarge)
        click(try button(label("more"), in: tools))
        click(sizes[0])
        XCTAssertNil(controls.detail)
        XCTAssertEqual(ink.eraserSize, .small)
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
        click(try button(label("marker"), in: tools))
        XCTAssertNil(controls.detail)
        click(try button(label("style"), in: tools))
        XCTAssertEqual(controls.detail, .style)
        var history = RecordingInkHistory(bounds: bounds)
        let widths: [CGFloat] = [9.6, 16.8, 28.8]
        for (index, name) in [label("thin"), label("medium"), label("thick")].enumerated() {
            click(try button(RecordingStrings.text("width", name), in: controls.style))
            XCTAssertTrue(ink.enabled)
            XCTAssertEqual(ink.tool, .marker)
            XCTAssertEqual(controls.detail, .style)
            let y = 20 + index * 40
            history.begin(ink.tool, at: CGPoint(x: 10, y: y), color: ink.color.cgColor,
                          weight: ink.weight, lifetime: ink.lifetime, now: 0)
            history.move(to: CGPoint(x: 100, y: y), now: 0.1)
            history.finish(at: 0.2)
        }
        click(try button(label("blue"), in: controls.style))
        XCTAssertEqual(ink.weight, 6)
        click(try button(RecordingStrings.text("width", label("thin")), in: controls.style))
        XCTAssertEqual(ink.weight, 2)
        XCTAssertEqual(try XCTUnwrap(ink.color.usingColorSpace(.sRGB)).blueComponent, 1, accuracy: 0.001)
        XCTAssertFalse(try button(RecordingStrings.text("duration", label("permanent")), in: tools).isHidden)
        click(try button(label("pen"), in: tools))
        XCTAssertEqual(ink.weight, 3.5)
        click(try button(label("style"), in: tools))
        click(try button(RecordingStrings.text("width", label("thick")), in: controls.style))
        click(try button(label("marker"), in: tools))
        XCTAssertEqual(ink.weight, 2)
        click(try button(label("pen"), in: tools))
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
        let host = NSView(frame: CGRect(x: 0, y: 0, width: RecordingControls.toolsSize.width, height: 172))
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
        let colors = ["red", "orange", "green", "blue", "purple", "white"].map(label)
        let widths = [label("thin"), label("medium"), label("thick")].map { RecordingStrings.text("width", $0) }
        let initialColor = try button(label("style"), in: tools).frame
        let initialDuration = try button(RecordingStrings.text("duration", label("permanent")), in: tools).frame
        for (seconds, title) in [(10, RecordingStrings.text("seconds", 10)), (0, label("permanent"))] {
            ink.lifetime = TimeInterval(seconds)
            for name in [label("marker"), label("pen")] {
                click(try button(name, in: tools))
                XCTAssertNil(controls.detail)
                let color = try button(label("style"), in: tools)
                XCTAssertEqual(color.frame, initialColor)
                click(color)
                host.layoutSubtreeIfNeeded()
                XCTAssertEqual(controls.detail, .style)
                XCTAssertEqual(style.accessibilityLabel(), label("style"))
                XCTAssertEqual(style.frame.size, CGSize(width: 236, height: 96))
                let labels = style.subviews.compactMap { $0 as? NSButton }.filter { !$0.isHidden }
                    .compactMap { $0.accessibilityLabel() }
                XCTAssertEqual(labels.sorted(), (colors + widths).sorted())
                let toolbar = tools.subviews.compactMap { $0 as? NSButton }.filter { !$0.isHidden }
                XCTAssertFalse(toolbar.contains { widths.contains($0.accessibilityLabel() ?? "") })
                XCTAssertEqual(tools.frame.size, RecordingControls.toolsSize)
                let duration = try button(RecordingStrings.text("duration", title), in: tools)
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

    @MainActor func testRecordingControlsUseIconsAndDurationChoicesStayLanguageIndependent() throws {
        _ = NSApplication.shared
        let progress = CaptureProgress(tool: .video, video: .mp4)
        let strip = CaptureStrip(state: progress, togglePause: {}, end: {}, discard: {})
        let ink = RecordingInkController(frame: CGRect(x: 0, y: 0, width: 480, height: 270), output: RecordingInkOutput())
        defer { ink.close() }
        let controls = RecordingControls(strip: strip, ink: ink)
        controls.onChange = { [weak controls] in
            controls?.refresh(menu: true, expanded: true, above: false, toolsOpen: true)
        }

        for phase in [CapturePhase.starting, .running, .paused, .saving, .running] {
            progress.phase = phase
            controls.onChange?()
            for row in [controls.main, controls.tools, controls.style, controls.details] {
                for button in row.subviews.compactMap({ $0 as? NSButton }) where !button.isHidden {
                    XCTAssertFalse((button.accessibilityLabel() ?? "").isEmpty)
                    XCTAssertFalse((button.toolTip ?? "").isEmpty)
                    XCTAssertTrue(button.title.isEmpty || button.title == "∞")
                    XCTAssertTrue(button.image != nil || !button.subviews.isEmpty)
                }
                for field in row.subviews.compactMap({ $0 as? NSTextField }) where !field.isHidden {
                    XCTAssertEqual(field.stringValue, "00:00")
                }
            }
        }
        for toggle in controls.details.subviews.compactMap({ $0 as? NSSwitch }) {
            XCTAssertFalse((toggle.accessibilityLabel() ?? "").isEmpty)
        }
        let duration = try button(RecordingStrings.text("duration", label("permanent")), in: controls.tools)
        XCTAssertEqual(duration.title, "∞")
        let menu = controls.lifetimeMenu()
        XCTAssertEqual(menu.items.map(\.title), ["∞", "3s", "5s", "10s"])
        XCTAssertEqual(menu.items.map(\.state), [.on, .off, .off, .off])
        for index in [1, 2, 3, 0] {
            let item = menu.items[index]
            menu.performActionForItem(at: index)
            XCTAssertEqual(ink.lifetime, TimeInterval(item.tag))
            XCTAssertEqual(duration.title, item.title)
            XCTAssertEqual(duration.accessibilityLabel(), item.accessibilityLabel())
            XCTAssertEqual(controls.lifetimeMenu().items.filter { $0.state == .on }.map(\.tag), [item.tag])
        }
    }

    func testLocalizedRecordingHintsAndAccessibleNames() {
        XCTAssertEqual(RecordingStrings.text("marker", language: "zh-Hans"), "荧光笔")
        XCTAssertEqual(RecordingStrings.text("marker", language: "en-US"), "Highlighter")
        XCTAssertEqual(RecordingStrings.text("seconds", language: "zh-CN", 10), "10 秒")
        XCTAssertEqual(RecordingStrings.text("seconds", language: "en", 10), "10 seconds")
        XCTAssertEqual(RecordingStrings.text("eraserSize", language: "zh-Hans", 8), "橡皮擦直径 · 8 磅")
        XCTAssertEqual(RecordingStrings.text("eraserSize", language: "en", 32), "Eraser diameter · 32 pt")
        for tool in RecordingInkTool.allCases {
            let zh = RecordingStrings.text(tool.rawValue, language: "zh-Hans")
            let en = RecordingStrings.text(tool.rawValue, language: "en")
            XCTAssertNotEqual(zh, en)
            XCTAssertNotEqual(zh, tool.rawValue)
            XCTAssertNotEqual(en, tool.rawValue)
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

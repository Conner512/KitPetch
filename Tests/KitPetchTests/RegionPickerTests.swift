import AppKit
import XCTest
@testable import KitPetch

final class RegionPickerTests: XCTestCase {
    private let retina = RegionGeometry(bounds: CGRect(x: 0, y: 0, width: 1440, height: 900), scale: 2)
    private let box = CGRect(x: 150, y: 200, width: 480, height: 300)

    func testReverseDragAlignsToBackingPixelsAndStopsAtDisplayEdge() {
        let result = retina.drag(.select, from: CGPoint(x: 810.65, y: 501.99),
                                 to: CGPoint(x: -45, y: 80.32), original: .zero)
        XCTAssertEqual(result, CGRect(x: 0, y: 80.5, width: 810.5, height: 421.5))
        XCTAssertTrue(retina.valid(result))
        XCTAssertFalse(retina.valid(CGRect(x: 10, y: 5, width: 15, height: 200)))
    }

    func testHandlesAndEdgesTakePriorityOverMovingOrStartingOver() {
        for edge in RegionGeometry.Handle.allCases {
            XCTAssertEqual(retina.action(at: edge.point(in: box), in: box), .resize(edge))
        }
        XCTAssertEqual(retina.action(at: CGPoint(x: 152, y: 302), in: box), .resize(.left))
        XCTAssertEqual(retina.action(at: CGPoint(x: 516, y: 498), in: box), .resize(.top))
        XCTAssertEqual(retina.action(at: CGPoint(x: 430, y: 241), in: box), .move)
        XCTAssertEqual(retina.action(at: CGPoint(x: 10, y: 3), in: box), .select)
        XCTAssertEqual(retina.action(at: CGPoint(x: 430, y: 241), in: nil), .select)
    }

    func testResizeKeepsOppositeCornerAndMinimumSize() {
        let larger = retina.drag(.resize(.topRight), from: .zero,
                                 to: CGPoint(x: 9999, y: 9999), original: box)
        XCTAssertEqual(larger, CGRect(x: 150, y: 200, width: 1290, height: 700))
        let smaller = retina.drag(.resize(.bottomLeft), from: .zero,
                                  to: CGPoint(x: 9999, y: 9999), original: box)
        XCTAssertEqual(smaller, CGRect(x: 598, y: 468, width: 32, height: 32))
        XCTAssertTrue(retina.valid(smaller))
    }

    func testMoveStaysInsideLocalBoundsWithoutScaling() {
        let moved = retina.drag(.move, from: CGPoint(x: 310, y: 250),
                                to: CGPoint(x: 2440, y: -500), original: box)
        XCTAssertEqual(moved, CGRect(x: 960, y: 0, width: 480, height: 300))
    }

    func testPixelEntryAnchorsTopLeftAndSlidesIntoBoundsIfNeeded() {
        XCTAssertEqual(retina.sized(box, width: "801", height: "511"),
                       CGRect(x: 150, y: 244.5, width: 400.5, height: 255.5))
        XCTAssertEqual(retina.sized(box, width: "2880", height: "1800"), retina.bounds)
        for invalid in ["", "-99", "0", "63", "2881", "640.5", "abc", "9999999999999999999999"] {
            XCTAssertNil(retina.sized(box, width: invalid, height: "300"))
        }
        let standard = RegionGeometry(bounds: retina.bounds, scale: 1)
        XCTAssertEqual(standard.sized(box, width: "480", height: "300"), box)
    }

    @MainActor func testControlsFitAndClearingDeactivatesConfirmation() throws {
        _ = NSApplication.shared
        for width in [360, 480, 860] {
            let bounds = CGRect(x: 0, y: 0, width: width, height: 552)
            let surface = RegionSelectionView(size: bounds.size, visible: bounds, scale: 2,
                                              state: CaptureProgress(tool: .scroll, video: .mp4))
            let controls = surface.bar
            XCTAssertTrue(controls.superview === surface)
            XCTAssertTrue(bounds.contains(controls.frame))
            var results: [CGRect] = []
            surface.onConfirm = { rect, mode in XCTAssertEqual(mode, .manualScroll); results.append(rect) }
            for frame in [bounds, CGRect(x: 10, y: 0, width: 125.5, height: 90)] {
                surface.setSelection(frame)
                XCTAssertTrue(bounds.contains(controls.frame))
                surface.confirmSelection()
                surface.clear()
                surface.confirmSelection()
            }
            XCTAssertEqual(results, [bounds, CGRect(x: 10, y: 0, width: 125.5, height: 90)])
        }
    }

    @MainActor func testRecordingPickerMatchesScrollGuideAndKeepsTheRequestedRect() throws {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 740, height: 400)
        for scale: CGFloat in [1, 2] {
            for rect in [bounds, bounds.insetBy(dx: 44 + 1 / scale, dy: 60)] {
                func draw(_ tool: CaptureTool, _ format: RecordingFormat = .mp4) throws -> Data {
                    let view = RegionSelectionView(size: bounds.size, visible: bounds, scale: scale,
                                                   state: CaptureProgress(tool: tool, video: format))
                    view.setSelection(rect)
                    var submitted: CGRect?
                    view.onConfirm = { area, _ in submitted = area }
                    view.confirmSelection()
                    XCTAssertEqual(submitted, rect)
                    let cg = try XCTUnwrap(CGContext(data: nil, width: Int(bounds.width * scale),
                        height: Int(bounds.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                    cg.scaleBy(x: scale, y: scale)
                    NSGraphicsContext.saveGraphicsState()
                    defer { NSGraphicsContext.restoreGraphicsState() }
                    NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: false)
                    // Draw just the guide and handles, excluding each tool's different toolbar.
                    view.draw(bounds)
                    return try XCTUnwrap(cg.makeImage()?.dataProvider?.data) as Data
                }
                let reference = try draw(.scroll)
                XCTAssertEqual(try draw(.video, .gif), reference)
                XCTAssertEqual(try draw(.video), reference)
            }
        }
    }

    @MainActor func testDirectScrollButtonsAndRecordingStart() throws {
        _ = NSApplication.shared
        func buttons(in view: NSView) -> [NSButton] {
            if let button = view as? NSButton { return [button] }
            return view.subviews.flatMap { buttons(in: $0) }
        }
        for (tool, format) in [(CaptureTool.scroll, RecordingFormat.mp4), (.video, .gif), (.video, .mp4), (.video, .mov)] {
            for width in [360, 480, 560, 690, 860] {
                let bounds = CGRect(x: 0, y: 0, width: width, height: 540)
                let state = CaptureProgress(tool: tool, video: format)
                let view = RegionSelectionView(size: bounds.size, visible: bounds, scale: 2, state: state, labels: .init(language: "zh-Hans"))
                let bar = view.bar
                XCTAssertTrue(bar.superview === view)
                let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = view
                defer { window.close() }
                let commands = buttons(in: view)
                let actions = commands.filter { ["手动滚动", "自动滚动", "开始录制", "下一步"].contains($0.title) }
                XCTAssertEqual(actions.map(\.title), tool == .scroll ? ["手动滚动", "自动滚动"] : ["开始录制"])
                XCTAssertTrue(actions.allSatisfy { !$0.isEnabled })
                var submitted = [RegionAction]()
                let selected = CGRect(x: 20, y: 30, width: 272.5, height: 310.5)
                view.onConfirm = { rect, mode in
                    XCTAssertEqual(rect, selected)
                    submitted.append(mode)
                }
                view.setSelection(selected)
                view.layoutSubtreeIfNeeded()
                XCTAssertTrue(bounds.contains(bar.frame), "\(width) \(bar.frame)")
                if let recording = view.recordingToolbar {
                    checkRows(recording)
                }
                if tool != .scroll {
                    view.pressReturn()
                    XCTAssertTrue(submitted.isEmpty, "Return on a size input must not start recording")
                }
                for button in actions {
                    XCTAssertFalse(button.isHiddenOrHasHiddenAncestor)
                    XCTAssertTrue(button.isEnabled)
                    XCTAssertTrue(bar.bounds.contains(button.convert(button.bounds, to: bar)))
                    button.performClick(nil)
                }
                XCTAssertEqual(submitted, tool == .scroll ? [.manualScroll, .automaticScroll] : [.startRecording])
                view.clear()
                XCTAssertTrue(actions.allSatisfy { !$0.isEnabled })
            }
        }
    }

    @MainActor func testRecordingToolbarTransfersWithoutMovingAndTogglesInPlace() throws {
        _ = NSApplication.shared
        func children(_ view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap(children) }
        for output in RecordingFormat.allCases {
            for width: CGFloat in [360, 480, 642, 690, 860] {
                let bounds = CGRect(x: 0, y: 0, width: width, height: 540)
                let visible = CGRect(x: 0, y: 0, width: width, height: bounds.height - 24)
                let state = CaptureProgress(tool: .video, video: .mov)
                let view = RegionSelectionView(size: bounds.size, visible: visible, scale: 2, state: state, labels: .init(language: "zh-Hans"))
                let toolbar = try XCTUnwrap(view.recordingToolbar)
                let root = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
                root.isReleasedWhenClosed = false
                defer { root.close() }
                root.contentView = view
                view.setSelection(CGRect(x: 20, y: 30, width: 272.5, height: 310.5))
                view.layoutSubtreeIfNeeded()
                let segments = children(toolbar).compactMap { $0 as? NSSegmentedControl }
                XCTAssertEqual(segments.count, 1)
                let format = try XCTUnwrap(segments.first)
                XCTAssertEqual((0..<format.segmentCount).map { format.label(forSegment: $0) }, ["GIF", "MP4", "MOV"])
                XCTAssertEqual(format.label(forSegment: format.selectedSegment), "MOV")
                format.selectedSegment = try XCTUnwrap(RecordingFormat.allCases.firstIndex(of: output))
                _ = format.sendAction(format.action, to: format.target)
                XCTAssertEqual(state.format, output)
                view.layoutSubtreeIfNeeded()
                checkRows(toolbar)
                let texts = children(toolbar).compactMap { ($0 as? NSTextField)?.stringValue }
                XCTAssertTrue(texts.contains(output == .gif ? "最长 00:30" : "最长 10:00"))
                let position = toolbar.frame.offsetBy(dx: -1920, dy: 300)
                toolbar.transfer(to: CGPoint(x: -1920, y: 300), pixels: CGSize(width: 545, height: 621))
                XCTAssertEqual(position, toolbar.position)
                XCTAssertFalse(format.isEnabled)
                format.selectedSegment = output == .gif ? 1 : 0
                _ = format.sendAction(format.action, to: format.target)
                XCTAssertEqual(state.format, output)
                root.contentView = nil
                var toggles = 0, stops = 0
                state.phase = .starting
                let commands = CaptureStrip(state: state, togglePause: {
                    toggles += 1
                    state.phase = state.phase == .running ? .paused : .running
                }, end: { stops += 1 }, discard: {})
                let available = visible.offsetBy(dx: -1920, dy: 300)
                let floating = CaptureHUD().recordingPanel(toolbar, visible: available)
                toolbar.bind(commands, animated: false)
                defer { floating.close() }
                let host = try XCTUnwrap(floating.contentView)
                XCTAssertTrue(available.contains(position))
                XCTAssertFalse(floating.isVisible)
                XCTAssertFalse(floating.hidesOnDeactivate)
                XCTAssertFalse(floating.ignoresMouseEvents)
                XCTAssertTrue(floating.styleMask.contains(.nonactivatingPanel))
                XCTAssertTrue(toolbar.superview === host)
                XCTAssertTrue(toolbar.window === floating)
                XCTAssertFalse(host is NSVisualEffectView)
                func button(_ name: String) throws -> NSButton {
                    host.layoutSubtreeIfNeeded()
                    XCTAssertEqual(floating.frame, position)
                    XCTAssertEqual(host.bounds, CGRect(origin: .zero, size: position.size))
                    XCTAssertEqual(toolbar.frame, host.bounds)
                    let buttons = children(toolbar).compactMap { $0 as? NSButton }
                    let button = try XCTUnwrap(buttons.first { $0.title == name })
                    XCTAssertFalse(button.isHiddenOrHasHiddenAncestor)
                    XCTAssertTrue(button.isEnabled)
                    XCTAssertTrue(toolbar.bounds.contains(button.convert(button.bounds, to: toolbar)))
                    let center = CGPoint(x: button.bounds.midX, y: button.bounds.midY)
                    let hit = try XCTUnwrap(host.hitTest(button.convert(center, to: host.superview)))
                    XCTAssertTrue(hit === button || hit.isDescendant(of: button), "\(name) hidden behind \(hit)")
                    var ancestor = button.superview
                    while let parent = ancestor {
                        XCTAssertNil((parent as? NSVisualEffectView)?.maskImage)
                        if parent === host { break }
                        ancestor = parent.superview
                    }
                    checkRows(toolbar)
                    return button
                }
                _ = try button("取消")
                state.phase = .running
                state.elapsed = 15
                _ = try button("结束录制")
                try button("暂停录制").performClick(nil)
                XCTAssertEqual(state.phase, .paused)
                try button("继续录制").performClick(nil)
                XCTAssertEqual(state.phase, .running)
                XCTAssertEqual(toggles, 2)
                state.phase = .paused
                try button("结束录制").performClick(nil)
                XCTAssertEqual(stops, 1)
                state.phase = .saving
                XCTAssertFalse(children(toolbar).contains { ($0 as? NSButton)?.title == "开始录制" })
            }
        }
    }

    @MainActor func testRecordingPanelRemainsReachableWhenVisibleAreaChanges() throws {
        _ = NSApplication.shared
        let display = CGRect(x: -1440, y: -110, width: 1440, height: 900)
        let local = CGRect(origin: .zero, size: display.size)
        let usable = display.insetBy(dx: 90, dy: 80)
        for format in RecordingFormat.allCases {
            let state = CaptureProgress(tool: .video, video: format)
            let picker = RegionSelectionView(size: local.size, visible: local, scale: 2, state: state)
            picker.setSelection(CGRect(x: 0, y: 106, width: 500, height: 540))
            let bar = try XCTUnwrap(picker.recordingToolbar)
            bar.transfer(to: display.origin, pixels: CGSize(width: 1000, height: 1080))
            XCTAssertFalse(usable.contains(bar.position))
            let commands = CaptureStrip(state: state, togglePause: {}, end: {}, discard: {})
            state.phase = .starting
            let panel = CaptureHUD().recordingPanel(bar, visible: usable)
            bar.bind(commands, animated: false)
            defer { panel.close() }
            state.phase = .running
            panel.contentView?.layoutSubtreeIfNeeded()
            XCTAssertTrue(usable.contains(panel.frame))
            XCTAssertGreaterThan(panel.level.rawValue, NSWindow.Level.statusBar.rawValue)
            XCTAssertTrue(panel.isFloatingPanel)
            XCTAssertEqual(bar.frame.origin, .zero)
            XCTAssertEqual(bar.frame.size, panel.frame.size)
            checkRows(bar)
        }
    }

    @MainActor private func checkRows(_ toolbar: RecordingToolbar) {
        let rows = toolbar.content.subviews.compactMap { $0 as? NSStackView }
        XCTAssertEqual(rows.count, 3)
        for (i, row) in rows.enumerated() {
            XCTAssertTrue(toolbar.bounds.contains(row.frame), "\(toolbar.bounds) \(row.frame)")
            for other in rows.dropFirst(i + 1) {
                XCTAssertFalse(row.frame.intersects(other.frame), "\(toolbar.bounds) \(row.frame) | \(other.frame)")
            }
        }
    }

    @MainActor func testRegionProof() throws {
        try renderPicker(tool: .area, name: "AreaSelection")
        try renderPicker(tool: .scroll, name: "RegionPicker")
        try renderPicker(tool: .video, name: "RecordingSelection")
    }

    @MainActor private func renderPicker(tool: CaptureTool, name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"], !path.isEmpty else {
            throw XCTSkip("Set KITPETCH_LAYOUT_DIR to export the region picker.")
        }
        _ = NSApplication.shared
        let frame = CGRect(x: 0, y: 0, width: 860, height: 552)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.backgroundColor = .clear
        window.isOpaque = false
        defer { window.close() }
        let surface = RegionSelectionView(size: frame.size, visible: frame, scale: 2,
                                          state: CaptureProgress(tool: tool, video: .mp4))
        window.contentView = surface
        surface.setSelection(CGRect(x: 106, y: 126, width: 648, height: 360))
        surface.layoutSubtreeIfNeeded()
        let overlay = try XCTUnwrap(surface.bitmapImageRepForCachingDisplay(in: frame))
        surface.cacheDisplay(in: frame, to: overlay)

        // Composite the actual offscreen view over a local sample, never the user's desktop.
        let proof = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 860, pixelsHigh: 552,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: proof))
        NSGradient(starting: .systemIndigo, ending: .systemTeal)?.draw(in: frame, angle: -30)
        DesignFixture.schedule().draw(in: CGRect(x: 106, y: 126, width: 648, height: 360))
        let layer = NSImage(size: frame.size)
        layer.addRepresentation(overlay)
        layer.draw(in: frame, from: .zero, operation: .sourceOver, fraction: 1)
        let png = try XCTUnwrap(proof.representation(using: .png, properties: [:]))
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try png.write(to: directory.appendingPathComponent(name + ".png"), options: .atomic)
    }

    @MainActor func testRecordingStatesProof() throws {
        guard let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"], !path.isEmpty else {
            throw XCTSkip("Set KITPETCH_LAYOUT_DIR to export the recording toolbar.")
        }
        _ = NSApplication.shared
        let canvas = CGRect(x: 0, y: 0, width: 730, height: 394)
        let proof = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1460, pixelsHigh: 788,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        proof.size = canvas.size
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: proof))
        NSGradient(starting: .systemIndigo, ending: .systemTeal)?.draw(in: canvas, angle: -30)
        for (i, phase) in [CapturePhase.selecting, .running, .paused, .running].enumerated() {
            let state = CaptureProgress(tool: .video, video: i > 1 ? .gif : .mov)
            let window = NSWindow(contentRect: canvas, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let view = RegionSelectionView(size: canvas.size, visible: canvas, scale: 2, state: state)
            window.contentView = view
            view.setSelection(CGRect(x: 45, y: 90, width: 640, height: 280))
            let toolbar = try XCTUnwrap(view.recordingToolbar)
            var floating: NSPanel?
            defer { floating?.close() }
            if phase != .selecting {
                toolbar.transfer(to: .zero, pixels: CGSize(width: 1280, height: 560))
                let strip = CaptureStrip(state: state, togglePause: {}, end: {}, discard: {})
                floating = CaptureHUD().recordingPanel(toolbar, visible: canvas)
                toolbar.bind(strip, animated: false)
                state.phase = phase
                state.elapsed = i == 1 ? 65 : i == 2 ? 4 : 12
            }
            (floating?.contentView ?? view).layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil,
                pixelsWide: Int(toolbar.bounds.width) * 2, pixelsHigh: Int(toolbar.bounds.height) * 2,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            bitmap.size = toolbar.bounds.size
            let presented = floating?.contentView ?? toolbar
            presented.cacheDisplay(in: presented.bounds, to: bitmap)
            let image = NSImage(size: bitmap.size)
            image.addRepresentation(bitmap)
            image.draw(at: NSPoint(x: 55, y: 295 - 85 * i), from: .zero, operation: .sourceOver, fraction: 1)
        }
        let png = try XCTUnwrap(proof.representation(using: .png, properties: [:]))
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try png.write(to: directory.appendingPathComponent("RecordingControls.png"), options: .atomic)
    }
}

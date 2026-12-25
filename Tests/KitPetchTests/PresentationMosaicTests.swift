import AppKit
import XCTest
@testable import KitPetch

@MainActor
final class PresentationMosaicTests: XCTestCase {
    private let frame = CGRect(x: -50320, y: -30400, width: 680, height: 420)

    private func gesture(on canvas: NSView, in rect: CGRect) throws {
        let window = try XCTUnwrap(canvas.window)
        func event(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y), modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        canvas.mouseDown(with: try event(.leftMouseDown, rect.minX, rect.minY))
        canvas.mouseDragged(with: try event(.leftMouseDragged, rect.maxX, rect.maxY))
        canvas.mouseUp(with: try event(.leftMouseUp, rect.maxX, rect.maxY))
    }

    private func color(on canvas: NSView, at point: CGPoint) throws -> NSColor {
        let rep = try XCTUnwrap(canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds))
        canvas.cacheDisplay(in: canvas.bounds, to: rep)
        let x = Int(point.x * CGFloat(rep.pixelsWide) / canvas.bounds.width)
        let y = Int((canvas.bounds.height - point.y) * CGFloat(rep.pixelsHigh) / canvas.bounds.height)
        return try XCTUnwrap(rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
    }

    private func tile() throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        return try XCTUnwrap(context.makeImage())
    }

    func testPointerScrollingMovingWindowAndEscape() async throws {
        _ = NSApplication.shared
        // Both windows belong to the test. Exercise real AppKit geometry without
        // reading desktop pixels, registering hot keys or posting global input.
        let page = NSView(frame: CGRect(x: 0, y: 0, width: 360, height: 750))
        let text = NSTextField(labelWithString: "DEMO-042")
        text.frame = CGRect(x: 64, y: 165, width: 100, height: 24)
        page.addSubview(text)
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 360, height: 240))
        scroll.documentView = page
        let base = NSPanel(contentRect: CGRect(origin: frame.origin, size: scroll.frame.size).offsetBy(dx: 24, dy: 90),
                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        base.isReleasedWhenClosed = false
        base.contentView = scroll
        defer { base.close() }
        func textBox() -> CGRect {
            base.convertToScreen(page.convert(text.frame, to: nil)).offsetBy(dx: -frame.minX, dy: -frame.minY)
        }
        let tile = try tile()
        var calls = 0
        let pixels = PresentationPixels(allowed: { true }) { _ in calls += 1; return tile }
        let ink = RecordingInkController(frame: frame, output: nil, pixels: pixels)
        ink.show()
        defer { ink.close() }
        let panel = try XCTUnwrap(NSApp.windows.first { $0.frame == frame && $0 is CaptureOverlayPanel })
        let canvas = try XCTUnwrap(panel.contentView)
        let original = textBox()
        let center = CGPoint(x: original.midX, y: original.midY)
        XCTAssertTrue(canvas.bounds.contains(original))
        ink.tool = .mosaic
        ink.enabled = true
        try gesture(on: canvas, in: original)
        for _ in 0..<100 where pixels.images.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(pixels.images.isEmpty)
        XCTAssertGreaterThan(try color(on: canvas, at: center).redComponent, 0.9)
        ink.enabled = false
        let before = calls
        func checkPointer(_ action: String) throws {
            XCTAssertTrue(panel.ignoresMouseEvents && !panel.canBecomeKey, action)
            XCTAssertTrue(pixels.images.isEmpty, action)
            XCTAssertEqual(calls, before, action)
            let cover = try color(on: canvas, at: center)
            XCTAssertEqual(cover.alphaComponent, 1, accuracy: 0.01, action)
            XCTAssertLessThan(cover.redComponent, 0.5, action)
            // The old position stays opaque even though the moved text is
            // visible. Check the actual overlay at the new position as well.
            let current = textBox()
            if !original.intersects(current) {
                let moved = CGPoint(x: current.midX, y: current.midY)
                XCTAssertEqual(try color(on: canvas, at: moved).alphaComponent, 0, accuracy: 0.01, action)
            }
            XCTAssertTrue(canvas.subviews.contains { !$0.isHidden && $0.accessibilityLabel() ==
                RecordingStrings.text("presentationMosaicWarning") }, action)
        }
        try checkPointer("switch to pointer")
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 70))
        scroll.reflectScrolledClipView(scroll.contentView)
        XCTAssertFalse(original.intersects(textBox()))
        XCTAssertTrue(canvas.bounds.contains(textBox()))
        try checkPointer("scroll")
        scroll.contentView.scroll(to: .zero)
        XCTAssertEqual(textBox(), original)
        base.setFrameOrigin(CGPoint(x: base.frame.minX + 180, y: base.frame.minY))
        XCTAssertFalse(original.intersects(textBox()))
        XCTAssertTrue(canvas.bounds.contains(textBox()))
        try checkPointer("move window")
        ink.onExit = { [weak ink] in ink?.close() }
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53))
        canvas.keyDown(with: escape)
        XCTAssertFalse(panel.isVisible || ink.canClear || ink.canUndo || ink.canRedo)
        XCTAssertTrue(canvas.subviews.isEmpty && pixels.images.isEmpty)
    }

    func testWarningSurvivesToolSwitchAndTracksVisibleHistory() async throws {
        _ = NSApplication.shared
        let tile = try tile()
        var calls = 0
        let pixels = PresentationPixels(allowed: { true }) { _ in calls += 1; return tile }
        let ink = RecordingInkController(frame: frame, output: nil, pixels: pixels)
        ink.show()
        defer { ink.close() }
        let panel = try XCTUnwrap(NSApp.windows.first { $0.frame == frame && $0 is CaptureOverlayPanel })
        let canvas = try XCTUnwrap(panel.contentView)
        let bars = RecordingControls(strip: nil, ink: ink)
        bars.onChange = { [weak bars] in bars?.refresh(menu: true, expanded: true, above: false, toolsOpen: true) }
        let message = RecordingStrings.text("presentationMosaicWarning")
        func warning() -> NSView? {
            canvas.subviews.first { !$0.isHidden && $0.accessibilityLabel() == message }
        }
        func button(_ key: String, _ row: NSView) throws -> NSButton {
            try XCTUnwrap(row.subviews.compactMap { $0 as? NSButton }.first {
                $0.accessibilityLabel() == RecordingStrings.text(key)
            })
        }
        func press(_ key: String, _ row: NSView) throws {
            let control = try button(key, row)
            XCTAssertTrue(control.isEnabled)
            XCTAssertTrue(control.sendAction(control.action, to: control.target))
        }
        try press("pen", bars.tools)
        try gesture(on: canvas, in: CGRect(x: 30, y: 120, width: 200, height: 72))
        XCTAssertNil(warning())
        try press("more", bars.tools)
        let mosaic = try button("mosaic", bars.details)
        XCTAssertEqual(mosaic.toolTip, message)
        XCTAssertEqual(mosaic.accessibilityHelp(), message)
        try press("mosaic", bars.details)
        let notice = try XCTUnwrap(warning())
        XCTAssertTrue(canvas.bounds.contains(notice.frame))
        let label = try XCTUnwrap(notice.subviews.compactMap { $0 as? NSTextField }.first)
        XCTAssertEqual(label.stringValue, message)
        XCTAssertGreaterThan(label.frame.height, 24)
        let font = try XCTUnwrap(label.font)
        for line in message.components(separatedBy: "\n") {
            XCTAssertGreaterThanOrEqual(label.frame.width, (line as NSString).size(withAttributes: [.font: font]).width + 4)
        }
        XCTAssertTrue(notice.bounds.contains(label.frame))
        XCTAssertIdentical(canvas.hitTest(CGPoint(x: notice.frame.midX, y: notice.frame.midY)), canvas)
        let original = notice.frame
        ink.avoidPresentationControls(panel.convertToScreen(original))
        XCTAssertFalse(original.intersects(notice.frame))
        XCTAssertTrue(canvas.bounds.contains(notice.frame))
        ink.avoidPresentationControls(.null)
        XCTAssertEqual(notice.frame, original)
        if let dir = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let rep = try XCTUnwrap(notice.bitmapImageRepForCachingDisplay(in: notice.bounds))
            notice.cacheDisplay(in: notice.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent("PresentationMosaicWarning.png"))
        }
        try press("pointer", bars.tools)
        XCTAssertNil(warning())
        try press("more", bars.tools)
        try press("mosaic", bars.details)
        let dot = CGRect(x: 250, y: 220, width: 8, height: 8)
        try gesture(on: canvas, in: dot)
        try press("pen", bars.tools)
        XCTAssertNotNil(warning())
        try press("pointer", bars.tools)
        bars.refresh(menu: true, expanded: false, above: false, toolsOpen: true)
        XCTAssertNotNil(warning())
        XCTAssertTrue(panel.ignoresMouseEvents)
        bars.refresh(menu: true, expanded: true, above: false, toolsOpen: true)
        try press("undo", bars.tools)
        XCTAssertTrue(ink.canClear) // The original pen mark is still present.
        XCTAssertNil(warning())
        try press("redo", bars.tools)
        XCTAssertNotNil(warning())
        let before = calls
        await Task.yield()
        XCTAssertEqual(before, calls)
        XCTAssertTrue(pixels.images.isEmpty)
        try press("eraser", bars.tools)
        ink.eraserSize = .extraLarge
        try gesture(on: canvas, in: dot)
        XCTAssertNil(warning())
        try press("undo", bars.tools)
        XCTAssertNotNil(warning())
        try press("clear", bars.tools)
        XCTAssertNil(warning())
        XCTAssertTrue(pixels.images.isEmpty)
        XCTAssertFalse(ink.canRedo || ink.canUndo)
    }

    func testLateMosaicSamplesCannotReappearAfterResizePointerOrExit() async throws {
        _ = NSApplication.shared
        let tile = try tile()
        var reply: CheckedContinuation<CGImage?, Never>?
        let pixels = PresentationPixels(allowed: { true }) { _ in
            await withCheckedContinuation { reply = $0 }
        }
        defer { pixels.stop(); reply?.resume(returning: nil) }
        func pending() async throws -> CheckedContinuation<CGImage?, Never> {
            for _ in 0..<200 where reply == nil { try await Task.sleep(for: .milliseconds(5)) }
            defer { reply = nil }
            return try XCTUnwrap(reply)
        }
        var history = RecordingInkHistory(bounds: CGRect(origin: .zero, size: frame.size))
        history.begin(.mosaic, at: CGPoint(x: 80, y: 120), color: CGColor(gray: 0, alpha: 1),
                      weight: 4, lifetime: 0, now: 1)
        pixels.update(history.drawing(at: 1))
        let first = try await pending()
        history.move(to: CGPoint(x: 235, y: 160), now: 2)
        pixels.update(history.drawing(at: 2))
        first.resume(returning: tile)
        let second = try await pending()
        XCTAssertTrue(pixels.images.isEmpty)
        second.resume(returning: tile)
        for _ in 0..<100 where pixels.images.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(pixels.images.isEmpty)
        history.move(to: CGPoint(x: 320, y: 190), now: 3)
        pixels.update(history.drawing(at: 3))
        XCTAssertTrue(pixels.images.isEmpty)
        pixels.stop()

        let ink = RecordingInkController(frame: frame, output: nil, pixels: pixels)
        ink.show()
        defer { ink.close() }
        let panel = try XCTUnwrap(NSApp.windows.first { $0.frame == frame && $0 is CaptureOverlayPanel })
        let canvas = try XCTUnwrap(panel.contentView)
        ink.tool = .mosaic
        ink.enabled = true
        try gesture(on: canvas, in: CGRect(x: 50, y: 120, width: 110, height: 32))
        let old = try await pending()
        ink.enabled = false
        ink.enabled = true
        let current = try await pending()
        old.resume(returning: tile)
        ink.close()
        current.resume(returning: tile)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(pixels.images.isEmpty)
        XCTAssertFalse(panel.isVisible)
        XCTAssertTrue(canvas.subviews.isEmpty)
    }

    func testWarningIsLocalizedAndRecordingKeepsItsOriginalMosaic() throws {
        _ = NSApplication.shared
        let key = "presentationMosaicWarning"
        let zh = RecordingStrings.text(key, language: "zh-Hans")
        let en = RecordingStrings.text(key, language: "en")
        for word in ["固定", "不跟随内容", "滚动", "移动窗口", "请勿用于隐私遮挡", "退出演示"] {
            XCTAssertTrue(zh.contains(word))
        }
        for word in ["fixed", "won’t follow", "scrolling", "moving a window", "privacy", "exit"] {
            XCTAssertTrue(en.lowercased().contains(word))
        }
        // The persistent notice should fit in two lines even on the
        // narrowest supported presentation screen, in both localizations.
        let font = NSFont.systemFont(ofSize: 13, weight: .medium)
        for message in [zh, en] {
            let lines = message.components(separatedBy: "\n")
            XCTAssertEqual(lines.count, 2)
            for line in lines {
                XCTAssertLessThanOrEqual((line as NSString).size(withAttributes: [.font: font]).width + 4,
                                         RecordingControls.presentationToolsSize.width - 64, line)
            }
        }
        let ink = RecordingInkController(frame: frame, output: RecordingInkOutput())
        ink.show()
        defer { ink.close() }
        let panel = try XCTUnwrap(NSApp.windows.first { $0.frame == frame && $0 is CaptureOverlayPanel })
        let canvas = try XCTUnwrap(panel.contentView)
        ink.tool = .mosaic
        ink.enabled = true
        try gesture(on: canvas, in: CGRect(x: 40, y: 100, width: 95, height: 42))
        ink.enabled = false
        XCTAssertTrue(canvas.subviews.isEmpty)
        XCTAssertTrue(ink.canClear && panel.ignoresMouseEvents)
    }
}

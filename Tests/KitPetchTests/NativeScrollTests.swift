import AppKit
import ScreenCaptureKit
import XCTest
@testable import KitPetch

final class NativeScrollTests: XCTestCase {
    private final class Page: NSView {
        override var isFlipped: Bool { true }

        override func draw(_ dirtyRect: CGRect) {
            NSColor.white.setFill()
            dirtyRect.fill()
            for index in 0..<64 {
                let y = CGFloat(index * 32 + 4)
                let name = "Document \(index + 1) · Day \((index * 37) % 31 + 1)"
                (name as NSString).draw(at: CGPoint(x: 16, y: y), withAttributes: [
                    .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.black
                ])
                NSColor.systemBlue.setFill()
                CGRect(x: 220, y: y + 4, width: CGFloat(20 + index * 53 % 170), height: 8).fill()
            }
        }
    }

    // Offscreen NSEvents don't have a WindowServer destination. Consume the
    // actual event locally and let AppKit position and clip the document.
    private final class Receiver: NSScrollView {
        override func scrollWheel(with event: NSEvent) {
            guard event.hasPreciseScrollingDeltas else { return }
            // Direct scroll(to:) in a detached window has no elastic
            // bounds correction. Clamp the receiver at the actual page end.
            guard let documentView else { return }
            let end = max(0, documentView.bounds.height - documentVisibleRect.height)
            let top = min(end, max(0, documentVisibleRect.minY - event.scrollingDeltaY))
            contentView.scroll(to: CGPoint(x: 0, y: top))
            reflectScrolledClipView(contentView)
        }
    }

    @MainActor func testPixelWheelAdvancesOffscreenDocumentAndStitches() throws {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 480, height: 360)
        let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let scroll = Receiver(frame: bounds)
        let page = Page(frame: CGRect(x: 0, y: 0, width: 480, height: 2048))
        scroll.documentView = page
        window.contentView = scroll
        scroll.layoutSubtreeIfNeeded()
        XCTAssertFalse(window.isVisible)
        let viewport = try XCTUnwrap(ScrollViewport(selection: bounds, display: bounds,
                                                   primaryTop: bounds.height, scale: 1))
        func frame() throws -> CGImage {
            let rect = scroll.documentVisibleRect
            let bitmap = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: rect))
            page.cacheDisplay(in: rect, to: bitmap)
            return try XCTUnwrap(bitmap.cgImage)
        }
        let target = try desktopTarget(id: 777, pid: Int32.max, layer: 8, bounds: bounds)
        var plan = ScrollProgress(automatic: true, now: 0)
        let stitcher = ScrollStitcher()
        let first = try frame()
        var result = stitcher.append(first)
        XCTAssertEqual(result, .appended)
        let density = CGFloat(first.height) / bounds.height
        for index in 0..<4 {
            XCTAssertEqual(plan.advance(result, count: stitcher.count, now: Double(index), finishing: false), .scroll)
            var delivered: CGEvent?
            XCTAssertTrue(plan.driver.send(viewport, to: target, post: { delivered = $0 }) {
                target.canScroll(frontPID: target.pid, visible: target, permitted: true)
            })
            let wheel = try XCTUnwrap(delivered)
            XCTAssertEqual(wheel.location, viewport.center)
            let event = try XCTUnwrap(NSEvent(cgEvent: wheel))
            XCTAssertEqual(event.type, .scrollWheel)
            XCTAssertTrue(event.hasPreciseScrollingDeltas)
            XCTAssertEqual(event.scrollingDeltaY, CGFloat(viewport.wheelDelta))
            let previous = scroll.documentVisibleRect.minY
            scroll.scrollWheel(with: event)
            let next = scroll.documentVisibleRect.minY
            XCTAssertGreaterThan(next, previous)
            XCTAssertLessThan(next - previous, bounds.height / 2)
            result = stitcher.append(try frame())
            XCTAssertEqual(result, .appended)
            XCTAssertEqual(stitcher.height, first.height + Int(next * density))
        }
        XCTAssertEqual(plan.advance(result, count: stitcher.count, now: 5, finishing: true), .finish(nil))
        XCTAssertEqual(stitcher.count, 5)
        XCTAssertEqual(stitcher.output()?.height, stitcher.height)
    }
}

extension NativeScrollTests {
    // Real AppKit text and scrolling at the window's backing scale. Feed the
    // wheel event to a private receiver, never to the user's active window.
    @MainActor func testAutomaticFromTopToBottomMatchesWholeDocument() async throws {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 480, height: 360)
        let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let page = Page(frame: CGRect(x: 0, y: 0, width: 480, height: 2048))
        let scroll = Receiver(frame: bounds)
        scroll.documentView = page
        window.contentView = scroll
        scroll.layoutSubtreeIfNeeded()
        XCTAssertFalse(window.isVisible)

        func snapshot(_ rect: CGRect) throws -> CGImage {
            let bitmap = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: rect))
            page.cacheDisplay(in: rect, to: bitmap)
            return try XCTUnwrap(bitmap.cgImage)
        }
        let full = try snapshot(page.bounds)
        let scale = CGFloat(full.height) / page.bounds.height
        let view = try XCTUnwrap(ScrollViewport(selection: bounds, display: bounds, primaryTop: bounds.height, scale: scale))
        let assembler = ScrollAssembler()
        var plan = ScrollProgress(automatic: true, now: 0)
        var pace = ScrollPace(viewport: view)
        var now = 0.0, height = 0, frames = 0, didFinish = false
        var current = try snapshot(scroll.documentVisibleRect)
        loop: for _ in 0..<240 {
            let (result, length, count, _) = await assembler.append(current, waitForStill: true, now: now)
            if result == .appended {
                if frames > 0 {
                    pace.observe(distance: length - height, shortStep: plan.useShortStep, bridged: count > frames + 1)
                }
                XCTAssertEqual(length, Int(scroll.documentVisibleRect.maxY * scale))
            }
            height = length
            frames = count
            let action = plan.advance(result, count: frames, now: now, finishing: false)
            if plan.blocked { return XCTFail("Unexpected stop at frame \(frames): \(plan.hint)") }
            switch action {
            case .wait: now += result == nil ? 0.075 : 0.115
            case .scroll:
                let wheel = try XCTUnwrap(plan.driver.wheelEvent(for: view, shortStep: plan.useShortStep,
                                                                  pixelLimit: pace.pixelLimit))
                scroll.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: wheel)))
                current = try snapshot(scroll.documentVisibleRect)
                await assembler.beginStep(now: now)
                now += 0.06
            case .finish(let warning):
                XCTAssertNil(warning)
                didFinish = true
                break loop
            }
        }
        XCTAssertTrue(didFinish)
        XCTAssertGreaterThan(frames, 20)
        let stitched = await assembler.output()
        let actual = try XCTUnwrap(stitched)
        XCTAssertEqual(actual.height, full.height)
        // Normalize the AppKit bitmap byte order the same way the capture worker does.
        let expected = ScrollStitcher()
        XCTAssertEqual(expected.append(full), .appended)
        XCTAssertEqual(try XCTUnwrap(actual.dataProvider?.data) as Data,
                       try XCTUnwrap(expected.output()?.dataProvider?.data) as Data)
    }
}

extension NativeScrollTests {
    /// Exercise the system overlay, including its antialiased ends. Capture
    /// only this test's own window, even if the desktop is shared or covered.
    @MainActor func testClippedAppKitScrollerOnRetinaDesktop() async throws {
        _ = NSApplication.shared
        guard #available(macOS 14.4, *), let screen = NSScreen.screens.first(where: {
            $0.backingScaleFactor == 2 && $0.visibleFrame.width >= 586 && $0.visibleFrame.height >= 390
        }) else { throw XCTSkip("需要 macOS 14.4 及以上的 2× 桌面会话。") }

        let rect = CGRect(x: 0, y: 0, width: 586, height: 390)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false, screen: screen)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: .aqua)
        window.hasShadow = false
        let scroll = NSScrollView(frame: rect)
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.scrollerKnobStyle = .dark
        let page = Page(frame: CGRect(x: 0, y: 0, width: rect.width, height: 31 * 32))
        scroll.documentView = page
        window.contentView = scroll
        window.center()
        window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(200))

        let own = try await SCShareableContent.currentProcess
        let target = try XCTUnwrap(own.windows.first { $0.windowID == window.windowNumber })
        let filter = SCContentFilter(desktopIndependentWindow: target)
        let config = SCStreamConfiguration()
        config.width = 1172
        config.height = 780
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.captureResolution = .best

        func bytes(_ stitch: ScrollStitcher) throws -> Data {
            try XCTUnwrap(stitch.output()?.dataProvider?.data) as Data
        }
        let clipped = ScrollStitcher(), control = ScrollStitcher()
        var visibleFrames = 0
        for y in [0, 97, 238, 352, 480, 602] {
            scroll.contentView.scroll(to: CGPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            if y > 0 { scroll.flashScrollers() }
            try await Task.sleep(for: .milliseconds(125))
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let frame = try XCTUnwrap(image.cropping(to: CGRect(x: 4, y: 0, width: 1154, height: 780)))
            let narrow = try XCTUnwrap(image.cropping(to: CGRect(x: 4, y: 0, width: 1128, height: 780)))
            let source = ScrollStitcher()
            XCTAssertEqual(source.append(frame), .appended)
            let input = try bytes(source)
            if (0..<780).contains(where: { input[(($0 + 1) * 1154 - 1) * 4] < 220 }) { visibleFrames += 1 }
            XCTAssertEqual(clipped.append(frame, automaticStep: true), .appended)
            XCTAssertEqual(control.append(narrow, automaticStep: true), .appended)
        }
        // Do not pass a GUI regression on a system that hid the thumb.
        try XCTSkipUnless(visibleFrames >= 2, "系统未显示可供验证的覆盖式滚动条。")
        let actual = try bytes(clipped), reference = try bytes(control)
        let rows = Int(page.frame.height) * 2
        guard clipped.height == rows, control.height == rows else { return XCTFail("拼接高度与原文不符") }
        var expected = Data()
        let margin = Data(repeating: 255, count: (1154 - 1128) * 4)
        for y in 0..<rows {
            expected.append(reference[(y * 1128 * 4)..<((y + 1) * 1128 * 4)])
            expected.append(margin)
        }
        XCTAssertEqual(actual, expected)
    }
}

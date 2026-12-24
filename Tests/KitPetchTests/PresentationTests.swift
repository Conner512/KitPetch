import AppKit
import ScreenCaptureKit
import XCTest
@testable import KitPetch

final class PresentationTests: XCTestCase {
    func testEraseRedoAcrossMarksBranchesAndExpiry() {
        var history = RecordingInkHistory(bounds: CGRect(x: 0, y: 0, width: 300, height: 200))
        func draw(_ tool: RecordingInkTool, _ y: CGFloat, lifetime: Double = 0) {
            history.begin(tool, at: CGPoint(x: 20, y: y), color: CGColor(gray: 0, alpha: 1),
                          weight: 4, lifetime: lifetime, now: 1)
            history.move(to: CGPoint(x: 200, y: y), now: 2)
            history.finish(at: 3)
        }
        draw(.pen, 20)
        draw(.marker, 60)
        history.begin(.eraser, at: CGPoint(x: 60, y: 10), color: CGColor(gray: 0, alpha: 1),
                      weight: 4, lifetime: 0, now: 4)
        history.move(to: CGPoint(x: 60, y: 70), now: 5)
        history.finish(at: 6)
        XCTAssertEqual(history.marks.map { $0.cuts.count }, [1, 1])
        history.undo(allowRedo: true)
        XCTAssertEqual(history.marks.map { $0.cuts.count }, [0, 0])
        history.undo(allowRedo: true)
        XCTAssertEqual(history.marks.count, 1)
        history.redo(at: 7)
        history.redo(at: 7)
        XCTAssertEqual(history.marks.map { $0.cuts.count }, [1, 1])
        history.undo(allowRedo: true)
        draw(.spotlight, 80)
        XCTAssertTrue(history.canRedo)
        draw(.step, 90)
        XCTAssertFalse(history.canRedo)
        history.undo(allowRedo: true)
        history.redo(at: 8)
        draw(.step, 110)
        XCTAssertEqual(history.marks.suffix(2).map(\.label), ["1", "2"])
        draw(.rectangle, 120, lifetime: 1)
        history.undo(allowRedo: true)
        history.redo(at: 15)
        XCTAssertEqual(history.marks.last?.tool, .step)
        XCTAssertFalse(history.canRedo)
    }

    @MainActor func testPixelToolsAreScopedDiscardStaleResponsesAndRespectMasks() async throws {
        _ = NSApplication.shared
        let frame = CGRect(x: 0, y: 0, width: 640, height: 360)
        var history = RecordingInkHistory(bounds: frame)
        func begin(_ tool: RecordingInkTool, x: CGFloat) {
            history.begin(tool, at: CGPoint(x: x, y: 80), color: CGColor(gray: 1, alpha: 1),
                          weight: 4, lifetime: 0, now: 1)
        }
        let tile = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        var access = false
        var calls = [PresentationPixels.Request]()
        let pixels = PresentationPixels(allowed: { access }) { request in
            calls.append(request)
            try? await Task.sleep(for: .milliseconds(5))
            return tile
        }
        defer { pixels.stop() }
        let ink = RecordingInkController(frame: frame, output: nil, pixels: pixels)
        defer { ink.close() }
        XCTAssertFalse(ink.supportsPixels)
        let bars = RecordingControls(strip: nil, ink: ink)
        let more = try XCTUnwrap(bars.tools.subviews.compactMap { $0 as? NSButton }.first {
            $0.accessibilityLabel() == RecordingStrings.text("more")
        })
        bars.onChange = { [weak bars] in bars?.refresh(menu: true, expanded: true, above: false, toolsOpen: true) }
        XCTAssertTrue(more.sendAction(more.action, to: more.target))
        let tools = bars.details.subviews.compactMap { $0 as? NSButton }.filter {
            [RecordingStrings.text("magnifier"), RecordingStrings.text("mosaic")].contains($0.accessibilityLabel() ?? "")
        }
        XCTAssertEqual(tools.count, 2)
        XCTAssertTrue(tools.allSatisfy { !$0.isEnabled && $0.toolTip == RecordingStrings.text("presentationPixels") })
        begin(.magnifier, x: 120)
        pixels.update(history.drawing(at: 2))
        await Task.yield()
        XCTAssertTrue(calls.isEmpty)
        access = true
        bars.refresh(menu: true, expanded: true, above: false, toolsOpen: true)
        XCTAssertTrue(tools.allSatisfy { $0.isEnabled })
        pixels.update(history.drawing(at: 2))
        for _ in 0..<100 where pixels.images.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let lens = try XCTUnwrap(calls.first)
        XCTAssertEqual(lens.source(in: frame.size), CGRect(x: 84, y: 244, width: 72, height: 72))
        XCTAssertEqual(pixels.images.count, 1)
        history.finish(at: 3)
        pixels.update(history.drawing(at: 4))
        XCTAssertTrue(pixels.images.isEmpty)
        begin(.mosaic, x: 100)
        history.move(to: CGPoint(x: 168, y: 122), now: 2)
        history.finish(at: 3)
        begin(.magnifier, x: 120)
        let requests = PresentationPixels.requests(history.drawing(at: 4))
        XCTAssertEqual(requests.count, 1)
        XCTAssertFalse(try XCTUnwrap(requests.first).lens)
        pixels.update(history.drawing(at: 4))
        await Task.yield()
        pixels.stop()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(pixels.images.isEmpty)
        let total = calls.count
        history = RecordingInkHistory(bounds: frame)
        for tool in [RecordingInkTool.rectangle, .pen, .spotlight, .marker, .laser] {
            begin(tool, x: 88)
            pixels.update(history.drawing(at: 2))
        }
        await Task.yield()
        XCTAssertEqual(calls.count, total)
    }

    @MainActor private func press(_ key: String, _ view: NSView) throws {
        let label = RecordingStrings.text(key)
        let button = try XCTUnwrap(([view] + view.subviews).compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == label }, key)
        XCTAssertTrue(button.isEnabled && !button.isHidden)
        XCTAssertTrue(view.window?.ignoresMouseEvents == false)
        XCTAssertTrue(button.sendAction(button.action, to: button.target))
    }

    @MainActor func testOwnInkSurfaceIsShareableButSeparateFromTargetWindow() async throws {
        _ = NSApplication.shared
        guard #available(macOS 14.4, *), let screen = NSScreen.main else {
            throw XCTSkip("Needs current-process sharing and a WindowServer desktop")
        }
        // Inspect two test-owned surfaces only. No other applications or desktop pixels.
        let frame = CGRect(x: screen.visibleFrame.midX - 160, y: screen.visibleFrame.midY - 90, width: 320, height: 180)
        let base = NSPanel(contentRect: frame, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        base.backgroundColor = .blue
        base.hasShadow = false
        base.isReleasedWhenClosed = false
        base.orderFrontRegardless()
        base.display()
        defer { base.close() }
        let ink = RecordingInkController(frame: frame, output: nil)
        ink.show()
        defer { ink.close() }
        ink.enabled = true
        ink.color = .red
        ink.weight = 10
        let window = try XCTUnwrap(NSApp.windows.first { $0 is CaptureOverlayPanel && $0.isVisible && $0.frame == frame })
        let canvas = try XCTUnwrap(window.contentView)
        func event(_ type: NSEvent.EventType, _ x: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: 90), modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        canvas.mouseDown(with: try event(.leftMouseDown, 40))
        canvas.mouseUp(with: try event(.leftMouseUp, 280))
        ink.enabled = false
        window.display()
        try await Task.sleep(for: .milliseconds(180))
        let own = try await SCShareableContent.currentProcess
        for (surface, red) in [(window, true), (base as NSWindow, false)] {
            let target = try XCTUnwrap(own.windows.first { $0.windowID == surface.windowNumber })
            let config = SCStreamConfiguration()
            config.ignoreShadowsSingleWindow = true
            CaptureRaster.configure(config, pixels: frame.size, source: nil, wideGamut: false, cursor: false)
            let shot = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: target),
                                                                 configuration: config)
            let pixel = try XCTUnwrap(NSBitmapImageRep(cgImage: shot).colorAt(x: shot.width / 2, y: shot.height / 2)?.usingColorSpace(.sRGB))
            XCTAssertGreaterThan(red ? pixel.redComponent : pixel.blueComponent, 0.8)
            XCTAssertLessThan(red ? pixel.blueComponent : pixel.redComponent, 0.3)
        }
    }

    @MainActor func testPresentationWindowsOnEveryDisplayAndInterruption() throws {
        _ = NSApplication.shared
        let screens = NSScreen.screens.filter { $0.visibleFrame.width >= 600 }
        guard !screens.isEmpty else { throw XCTSkip("Needs a WindowServer desktop") }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = HotKeys(defaults: defaults)
        defer { keys.stop() }
        for screen in screens {
            print("Presentation display", screen.frame, "scale", screen.backingScaleFactor)
            var interrupted = false
            let session = PresentationSession(screen: screen, keys: keys) { interrupted = $0 }
            defer { session.close() }
            let hud = session.hud, bars = hud.controls
            XCTAssertNil(hud.output)
            XCTAssertEqual(hud.ink.lifetime, 0)
            let windows = try [bars.main, bars.tools, bars.details, bars.style, bars.capsule].map { try XCTUnwrap($0.window) }
            let main = windows[0], tools = windows[1]
            XCTAssertEqual(main.frame.midX, screen.frame.midX, accuracy: 1)
            XCTAssertGreaterThan(main.frame.minY, tools.frame.maxY)
            XCTAssertTrue(main.isVisible && tools.isVisible)
            XCTAssertEqual(bars.main.subviews.compactMap { ($0 as? NSTextField)?.stringValue }, [RecordingStrings.text("presenting")])
            let canvas = try XCTUnwrap(NSApp.windows.first { $0 is CaptureOverlayPanel && $0.isVisible && $0.frame == screen.frame })
            let view = try XCTUnwrap(canvas.contentView)
            XCTAssertTrue(canvas.ignoresMouseEvents)
            func event(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y), modifierFlags: [],
                    timestamp: 0, windowNumber: canvas.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            for (n, tool) in ["pen", "rectangle", "arrow", "marker"].enumerated() {
                try press(tool, bars.tools)
                XCTAssertFalse(canvas.ignoresMouseEvents)
                let y = CGFloat(90 + 30 * n)
                view.mouseDown(with: try event(.leftMouseDown, 50, y))
                view.mouseDragged(with: try event(.leftMouseDragged, 200, y + 20))
                view.mouseUp(with: try event(.leftMouseUp, 200, y + 20))
            }
            try press("eraser", bars.tools)
            view.mouseDown(with: try event(.leftMouseDown, 100, 80))
            view.mouseDragged(with: try event(.leftMouseDragged, 100, 215))
            view.mouseUp(with: try event(.leftMouseUp, 100, 215))
            try press("undo", bars.tools)
            XCTAssertTrue(hud.ink.canRedo)
            try press("redo", bars.tools)
            XCTAssertFalse(hud.ink.canRedo)
            try press("more", bars.tools)
            XCTAssertTrue(windows[2].isVisible && windows[2].frame.maxY < tools.frame.minY)
            for panel in windows where panel.isVisible { XCTAssertTrue(screen.frame.contains(panel.frame)) }
            try press("spotlight", bars.details)
            view.mouseDown(with: try event(.leftMouseDown, 80, 110))
            try press("pointer", bars.tools)
            XCTAssertTrue(canvas.ignoresMouseEvents && !canvas.canBecomeKey && hud.ink.canClear)
            let hover = CGPoint(x: tools.frame.midX, y: tools.frame.midY)
            let away = CGPoint(x: screen.frame.midX, y: screen.frame.minY + 50)
            hud.checkMouse(at: 0, mouse: hover)
            hud.checkMouse(at: 50, mouse: hover)
            hud.checkMouse(at: 51, mouse: away)
            hud.checkMouse(at: 55.99, mouse: away)
            XCTAssertFalse(main.ignoresMouseEvents)
            hud.checkMouse(at: 56, mouse: away)
            XCTAssertTrue(main.ignoresMouseEvents && hud.ink.canClear)
            session.reveal()
            try press("clear", bars.tools)
            XCTAssertFalse(hud.ink.canUndo || hud.ink.canRedo)
            NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
            XCTAssertTrue(interrupted)
            session.close()
            XCTAssertTrue(canvas.ignoresMouseEvents && !canvas.isVisible)
            XCTAssertFalse(windows.contains(where: \.isVisible))
        }
    }

    @MainActor func testReentryCaptureExclusionExitAndRestartWithoutRecording() throws {
        _ = NSApplication.shared
        guard NSScreen.main != nil else { throw XCTSkip("Needs a WindowServer desktop") }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppController(defaults: defaults)
        app.prefs.completeOnboarding(history: false)
        app.onToast = { _ in }
        defer { app.stopPresentation(); app.keys.stop() }
        let changes = NSPasteboard.general.changeCount
        app.handle(.presentation)
        let session = try XCTUnwrap(app.presentationSession)
        app.handle(.presentation)
        XCTAssertIdentical(session, app.presentationSession)
        app.handle(.video)
        app.handle(.area)
        XCTAssertNil(app.advancedCapture)
        XCTAssertFalse(app.isCapturing)
        XCTAssertIdentical(session, app.presentationSession)
        let menu = NSMenu()
        app.menuNeedsUpdate(menu)
        let previous = try XCTUnwrap(menu.items.first)
        XCTAssertEqual(previous.title, RecordingStrings.text("presentationStop"))
        XCTAssertEqual(menu.items.filter { !$0.isSeparatorItem }.count, 4)
        try press("presentationStop", session.hud.controls.main)
        XCTAssertTrue(session.closed && !app.isPresenting)
        app.handle(.presentation)
        let second = try XCTUnwrap(app.presentationSession)
        XCTAssertNotIdentical(second, session)
        XCTAssertFalse(second.hud.ink.canUndo || second.hud.ink.canRedo)
        menu.performActionForItem(at: 0)
        XCTAssertTrue(app.isPresenting)
        app.menuNeedsUpdate(menu)
        menu.performActionForItem(at: 0)
        XCTAssertTrue(second.closed && !app.isPresenting)
        app.handle(.presentation)
        try XCTUnwrap(app.presentationSession).hud.ink.onExit?()
        XCTAssertFalse(app.isPresenting)
        XCTAssertEqual(NSPasteboard.general.changeCount, changes)
    }
}

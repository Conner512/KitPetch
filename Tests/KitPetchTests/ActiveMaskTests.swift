import AppKit
import XCTest
@testable import KitPetch

final class ActiveMaskTests: XCTestCase {
    func testOutsideStripsTileEachDisplayExactlyOnceWithoutEnteringSelection() {
        let left = CGRect(x: -1440, y: -320, width: 1440, height: 900)
        let right = CGRect(x: 0, y: 0, width: 1280, height: 720)
        XCTAssertEqual(ScrollOutline.outside(.null, in: left), [left])
        XCTAssertTrue(ScrollOutline.outside(left, in: left).isEmpty)
        for selection in [left, left.insetBy(dx: 45.5, dy: 88.5),
                          CGRect(x: -1440, y: -320, width: 1440, height: 250),
                          CGRect(x: -32.5, y: 548, width: 32, height: 32)] {
            XCTAssertEqual(ScrollOutline.outside(selection, in: right), [right])
            let strips = ScrollOutline.outside(selection, in: left)
            for (index, strip) in strips.enumerated() {
                XCTAssertTrue(left.contains(strip))
                XCTAssertFalse(strip.isEmpty)
                XCTAssertFalse(strip.intersects(selection))
                XCTAssertFalse(strips.dropFirst(index + 1).contains { $0.intersects(strip) })
            }
            XCTAssertEqual(strips.reduce(selection.width * selection.height) { $0 + $1.width * $1.height },
                           left.width * left.height)
        }
    }

    @MainActor func testMaskPanelsArePassiveBelowControlsAndLeaveWheelTargetUncovered() throws {
        _ = NSApplication.shared
        let display = CGRect(x: 0, y: 0, width: 980, height: 620)
        let neighbor = CGRect(x: -640, y: -170, width: 640, height: 480)
        let selection = display.insetBy(dx: 40, dy: 55)
        let masks = CaptureHUD().maskPanels(around: selection, on: [display, neighbor])
        defer { masks.forEach { $0.close() } }
        XCTAssertEqual(masks.count, 5)
        XCTAssertEqual(masks.last?.frame, neighbor)
        for mask in masks {
            XCTAssertFalse(mask.isVisible)
            XCTAssertFalse(mask.isOpaque)
            XCTAssertFalse(mask.hasShadow)
            XCTAssertTrue(mask.ignoresMouseEvents)
            XCTAssertTrue(mask.styleMask.contains(.nonactivatingPanel))
            XCTAssertFalse(mask.hidesOnDeactivate)
            XCTAssertLessThan(mask.level.rawValue, NSWindow.Level.statusBar.rawValue - 1)
            XCTAssertTrue(mask.frame.intersection(selection).isEmpty)
            XCTAssertEqual(mask.backgroundColor, ScrollOutline.veil)
            XCTAssertEqual(mask.backgroundColor.alphaComponent, 0.4, accuracy: 0.001)
        }
    }

    @MainActor func testMaskDoesNotMoveDownIntoRecordingBelowMenuBar() throws {
        _ = NSApplication.shared
        let displays = [CGRect(x: -1440, y: 200, width: 1440, height: 900),
                        CGRect(x: 0, y: 0, width: 1280, height: 720)]
        for screen in displays {
            let selection = CGRect(x: screen.minX + 116.5, y: screen.minY + 120,
                                   width: 598.5, height: screen.height - 189.5)
            let hud = CaptureHUD()
            let masks = hud.maskPanels(around: selection, on: displays)
            let edges = hud.outlinePanels(around: selection, on: screen, scale: 2)
            defer { (masks + edges).forEach { $0.close() } }
            let source = displays.flatMap { ScrollOutline.outside(selection, in: $0) }
            XCTAssertEqual(masks.count, source.count)
            // Even at a simulated menu bar inset the upper strip must end at
            // the top edge of the selected content, never inside the image.
            let top = try XCTUnwrap(source.first { $0.minY == selection.maxY })
            XCTAssertEqual(top.maxY, screen.maxY)
            XCTAssertTrue(top.offsetBy(dx: 0, dy: -23).intersects(selection))
            let constrained = zip(masks, source).map { mask, frame in
                mask.constrainFrameRect(frame, to: NSScreen.main)
            }
            XCTAssertEqual(constrained, source)
            for (index, rect) in constrained.enumerated() {
                XCTAssertFalse(rect.intersects(selection))
                XCTAssertFalse(constrained.dropFirst(index + 1).contains { rect.intersects($0) })
            }
            for edge in edges {
                XCTAssertEqual(edge.constrainFrameRect(edge.frame, to: NSScreen.main), edge.frame)
            }
        }
    }

    @MainActor func testActiveMaskProof() throws {
        guard let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"], !path.isEmpty else {
            throw XCTSkip("Set KITPETCH_LAYOUT_DIR to export the active mask.")
        }
        _ = NSApplication.shared
        let canvas = CGRect(x: 0, y: 0, width: 860, height: 552)
        let page = CGRect(x: 106, y: 126, width: 648, height: 360)
        let area = CGRect(x: 120, y: 140, width: 620, height: 256)
        let state = CaptureProgress(tool: .video, video: .mp4)
        let visible = CGRect(x: 0, y: 0, width: canvas.width, height: canvas.height - 24)
        let picker = RegionSelectionView(size: canvas.size, visible: visible, scale: 2, state: state)
        let window = NSWindow(contentRect: canvas, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = picker
        picker.setSelection(area)
        let toolbar = try XCTUnwrap(picker.recordingToolbar)
        toolbar.transfer(to: .zero, pixels: CaptureGeometry.pixels(area.size, scale: 2))
        let hud = CaptureHUD()
        state.phase = .starting
        let strip = CaptureStrip(state: state, togglePause: {}, end: {}, discard: {})
        let floating = hud.recordingPanel(toolbar, visible: visible)
        toolbar.bind(strip, animated: false)
        defer { floating.close() }
        let host = try XCTUnwrap(floating.contentView)
        state.phase = .running
        state.elapsed = 12
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(floating.frame, toolbar.position)
        XCTAssertFalse(floating.frame.intersects(area))
        XCTAssertEqual(toolbar.frame, host.bounds)
        let controls = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(toolbar.bounds.width) * 2,
            pixelsHigh: Int(toolbar.bounds.height) * 2, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        controls.size = toolbar.bounds.size
        host.cacheDisplay(in: host.bounds, to: controls)
        // Verify both a visible backing and light controls in the floating
        // panel. A completely transparent host can still pass geometry tests.
        var dark = 0, light = 0
        for x in stride(from: 20, to: controls.pixelsWide - 20, by: 4) {
            for y in stride(from: 20, to: controls.pixelsHigh - 20, by: 4) {
                guard let c = controls.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                      c.alphaComponent > 0.45 else { continue }
                if c.redComponent < 0.35 { dark += 1 }
                if c.redComponent > 0.85 { light += 1 }
            }
        }
        XCTAssertGreaterThan(dark, 1500)
        XCTAssertGreaterThan(light, 180)

        // Composite the actual hidden panels over a synthetic page only.
        let masks = hud.maskPanels(around: area, on: [canvas])
        let edges = hud.outlinePanels(around: area, on: canvas, scale: 2)
        defer { (masks + edges).forEach { $0.close() } }
        let proof = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1720, pixelsHigh: 1104,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        proof.size = canvas.size
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let graphics = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: proof))
        NSGraphicsContext.current = graphics
        NSGradient(starting: .systemIndigo, ending: .systemTeal)?.draw(in: canvas, angle: -30)
        DesignFixture.schedule(scale: 4).draw(in: page)
        for mask in masks {
            mask.backgroundColor.setFill()
            mask.frame.fill()
        }
        for edge in edges {
            let view = try XCTUnwrap(edge.contentView)
            graphics.cgContext.saveGState()
            graphics.cgContext.clip(to: edge.frame)
            graphics.cgContext.translateBy(x: edge.frame.minX, y: edge.frame.minY)
            view.draw(view.bounds)
            graphics.cgContext.restoreGState()
        }
        let image = NSImage(size: toolbar.bounds.size)
        image.addRepresentation(controls)
        image.draw(in: floating.frame)
        let png = try XCTUnwrap(proof.representation(using: .png, properties: [:]))
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try png.write(to: directory.appendingPathComponent("ActiveMask.png"), options: .atomic)
    }
}

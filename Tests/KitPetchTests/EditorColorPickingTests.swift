import SwiftUI
import XCTest
@testable import KitPetch

/// All input is synthetic. The copied value goes to a closure, never to
/// a pasteboard, and no mouse or keyboard events are posted to the system.
@MainActor
final class EditorColorPickingTests: XCTestCase {
    private func fixture() throws -> NSImage {
        let ctx = try XCTUnwrap(ShotBackground.bitmap(CGSize(width: 1280, height: 800),
                                                       space: CGColorSpace(name: CGColorSpace.sRGB)))
        func fill(_ rgb: UInt32, _ rect: CGRect) {
            ctx.setFillColor(CGColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                                     blue: CGFloat(rgb & 255) / 255, alpha: 1))
            ctx.fill(rect)
        }
        let palettes: [[UInt32]] = [
            [0x183854, 0x187A87, 0x419D94, 0xA1D5CC],
            [0x554496, 0x9B81DD, 0xF2F1EE, 0xF3C087],
            [0x183C91, 0x2563EB, 0x65A4F3, 0xC3E6FF]
        ]
        fill(0xFFFFFF, CGRect(x: 0, y: 0, width: 1280, height: 800))
        for (row, colors) in palettes.enumerated() {
            for (column, rgb) in colors.enumerated() {
                let frame = CGRect(x: 36 + 306 * column, y: 36 + 248 * row, width: 290, height: 232)
                ctx.saveGState()
                ctx.addPath(CGPath(roundedRect: frame, cornerWidth: 24, cornerHeight: 24, transform: nil))
                ctx.clip()
                fill(rgb, frame)
                ctx.restoreGState()
            }
        }
        ctx.clear(CGRect(x: 2, y: 2, width: 8, height: 8))
        return StillFormat.image(try XCTUnwrap(ctx.makeImage()), logicalSize: CGSize(width: 640, height: 400))
    }

    private func mouse(_ type: NSEvent.EventType, at point: CGPoint, in surface: EditorSurface) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: surface.convert(point, to: nil), modifierFlags: [],
                                         timestamp: 0, windowNumber: 0, context: nil,
                                         eventNumber: 0, clickCount: 1, pressure: 1))
    }

    private func escape(_ surface: EditorSurface) throws {
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                              timestamp: 0, windowNumber: 0, context: nil,
                                              characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                              isARepeat: false, keyCode: 53))
        surface.keyDown(with: key)
    }

    func testPickerKeepsSelectionAndUndoInTheHostedEditor() async throws {
        _ = NSApplication.shared
        var copies: [String] = []
        var dirtyChanges: [Bool] = []
        let image = try fixture()
        let size = CGSize(width: 1060, height: 720)
        let view = ImageEditorView(image: image,
                                   output: { _, _ in XCTFail("Unexpected image export"); return false },
                                   cancel: { XCTFail("Esc should only cancel colour picking") },
                                   copyOnly: { _ in true }, onDirty: { dirtyChanges.append($0) },
                                   copyColor: { copies.append($0); return true })
        let host = NSHostingView(rootView: view.ignoresSafeArea(.container, edges: .top))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.integrateContentWithTitlebar()
        host.sizingOptions = []
        window.contentView = host
        window.setContentSize(size)
        func refresh() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(90))
            host.layoutSubtreeIfNeeded()
        }
        func find(_ node: NSView) -> EditorSurface? {
            if let surface = node as? EditorSurface { return surface }
            for child in node.subviews { if let surface = find(child) { return surface } }
            return nil
        }
        try await refresh()
        let surface = try XCTUnwrap(find(host))
        let stage = try XCTUnwrap(surface.stage)
        let mark = EditorMark(kind: .rect, a: CGPoint(x: 100, y: 100), b: CGPoint(x: 220, y: 205),
                              ink: .orange, weight: 5)
        stage.document.put(mark)
        stage.selected = mark.id
        try await refresh()
        let old = stage.document.state
        let original = try XCTUnwrap(stage.document.flattened()?.outputPNG())
        let frame = surface.contentFrame
        // Near the rounded corner, so the magnified preview includes both
        // the purple swatch and the background on the far side of its edge.
        let target = CGPoint(x: frame.width * 351.5 / 1280, y: frame.height * 506.5 / 800)
        let dirty = dirtyChanges

        if NSScreen.screens.isEmpty {
            // Hit the real eyedropper inside this private, headless window.
            window.orderFrontRegardless()
            try await refresh()
            let picker = try XCTUnwrap(ImageEditorLayout(size: size).controlPoint(.pickColor))
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: picker,
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
        } else {
            stage.colorPicking.wrappedValue = true
        }
        try await refresh()
        XCTAssertNotNil(surface.colorTracking)
        surface.mouseMoved(with: try mouse(.mouseMoved, at: target, in: surface))
        let lens = surface.colorLoupe
        XCTAssertEqual(lens.sample?.hex, "#9B81DD")
        XCTAssertTrue(lens.superview === surface.superview)
        XCTAssertFalse(lens.frame.contains(surface.convert(target, to: surface.superview)))
        XCTAssertNil(lens.hitTest(.zero))
        if let dir = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] {
            let root = URL(fileURLWithPath: dir)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: root.appendingPathComponent("EditorColorPicker.png"))
        }
        try escape(surface)
        try await refresh()
        XCTAssertTrue(copies.isEmpty)
        XCTAssertNil(lens.superview)
        XCTAssertFalse(stage.colorPicking.wrappedValue)
        stage.colorPicking.wrappedValue = true
        try await refresh()
        surface.mouseDown(with: try mouse(.leftMouseDown, at: CGPoint(x: -1, y: 0), in: surface))
        XCTAssertTrue(copies.isEmpty)
        XCTAssertTrue(stage.colorPicking.wrappedValue)
        let clear = CGPoint(x: 5 * frame.width / 1280, y: 5 * frame.height / 800)
        surface.mouseDown(with: try mouse(.leftMouseDown, at: clear, in: surface))
        XCTAssertTrue(copies.isEmpty)
        XCTAssertTrue(stage.colorPicking.wrappedValue)
        surface.mouseDown(with: try mouse(.leftMouseDown, at: target, in: surface))
        surface.mouseUp(with: try mouse(.leftMouseUp, at: target, in: surface))
        try await refresh()
        XCTAssertEqual(copies, ["#9B81DD"])
        XCTAssertFalse(stage.colorPicking.wrappedValue)
        XCTAssertNil(surface.colorTracking)
        XCTAssertNil(surface.colorLoupe.superview)
        XCTAssertEqual(stage.document.state, old)
        XCTAssertEqual(stage.selected, mark.id)
        XCTAssertEqual(stage.document.flattened()?.outputPNG(), original)
        XCTAssertEqual(dirtyChanges, dirty)
        XCTAssertTrue(stage.document.canUndo)
        XCTAssertFalse(stage.document.canRedo)
        stage.document.undo()
        XCTAssertFalse(stage.document.canUndo)
        XCTAssertTrue(stage.document.canRedo)
    }

    func testRetinaViewportClickTracksScrolledAndZoomedContent() throws {
        _ = NSApplication.shared
        var doc = EditorDocument(image: try fixture())
        doc.crop(to: CGRect(x: 16, y: 12, width: 1200, height: 750))
        doc.setBackground(.init(style: .solid(0xFF0000), padding: 30, cornerRadius: 10))
        let viewport = EditorViewport(frame: CGRect(x: 0, y: 0, width: 560, height: 320))
        var picking = true
        var copies: [String] = []
        var zoom: CGFloat?
        let stage = EditorCanvas(document: .constant(doc), selected: .constant(nil), brush: .init(tool: .pen),
                                 zoom: Binding(get: { zoom }, set: { zoom = $0 }), displayScale: 2,
                                 colorPicking: Binding(get: { picking }, set: { picking = $0 }),
                                 didPickColor: { if let value = $0 { copies.append(value) } },
                                 editText: { _ in XCTFail() })
        let surface = viewport.surface
        for scale: CGFloat in [0.4, 1, 2, 4] {
            zoom = scale
            picking = true
            viewport.update(stage)
            viewport.layoutSubtreeIfNeeded()
            let frame = surface.contentFrame
            let point = CGPoint(x: frame.minX + (500.5 - 16) * frame.width / 1200,
                                y: frame.minY + (600.5 - 12) * frame.height / 750)
            let origin = surface.convert(point, to: viewport.documentView)
            let clip = viewport.contentView
            clip.scroll(to: CGPoint(x: max(0, origin.x - clip.bounds.width / 2),
                                    y: max(0, origin.y - clip.bounds.height / 2)))
            viewport.reflectScrolledClipView(clip)
            surface.mouseMoved(with: try mouse(.mouseMoved, at: point, in: surface))
            XCTAssertEqual(surface.colorLoupe.sample?.pixel, CGPoint(x: 500, y: 600))
            XCTAssertEqual(surface.colorLoupe.sample?.hex, "#2563EB")
            surface.mouseDown(with: try mouse(.leftMouseDown, at: point, in: surface))
            XCTAssertFalse(picking)
            viewport.update(stage)
        }
        XCTAssertEqual(copies, Array(repeating: "#2563EB", count: 4))
    }
}

import SwiftUI
import XCTest
@testable import KitPetch

final class EditorTextBorderTests: XCTestCase {
    @MainActor func testBorderIsOptionalPerTextMarkAndIncludedInExportAndUndo() throws {
        _ = NSApplication.shared
        let context = try XCTUnwrap(CGContext(data: nil, width: 640, height: 240, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let pixels = try XCTUnwrap(context.makeImage())
        var doc = EditorDocument(image: NSImage(cgImage: pixels, size: CGSize(width: 320, height: 120)))
        var brush = EditorBrush(tool: .text, ink: .red, fontSize: 20)
        var plain = try XCTUnwrap(brush.mark(at: CGPoint(x: 50, y: 185), scale: doc.scale))
        XCTAssertFalse(plain.textBorder)
        plain.kind = .text("文字")
        doc.put(plain)
        brush.textBorder = true
        var framed = try XCTUnwrap(brush.mark(at: CGPoint(x: 350, y: 185), scale: doc.scale))
        framed.kind = .text("文字\nABC")
        XCTAssertNotNil(framed.borderStyle)
        doc.put(framed)
        brush.tool = .rect
        XCTAssertFalse(try XCTUnwrap(brush.mark(at: .zero, scale: 1)).textBorder)

        let edge = CGPoint(x: framed.bounds.minX + 1, y: framed.bounds.midY)
        XCTAssertTrue(framed.contains(edge, tolerance: 0))
        func edgePixel() throws -> NSColor {
            let png = try XCTUnwrap(doc.flattened()?.outputPNG())
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: png))
            return try XCTUnwrap(bitmap.colorAt(x: Int(edge.x), y: bitmap.pixelsHigh - 1 - Int(edge.y))?.usingColorSpace(.sRGB))
        }
        XCTAssertGreaterThan(try edgePixel().redComponent, 0.85)
        XCTAssertGreaterThan(try edgePixel().alphaComponent, 0.95)
        var changed = framed
        changed.ink = .blue
        doc.put(changed)
        XCTAssertGreaterThan(try edgePixel().blueComponent, 0.85)
        changed.textBorder = false
        doc.put(changed)
        XCTAssertFalse(changed.contains(edge, tolerance: 0))
        XCTAssertEqual(try edgePixel().alphaComponent, 0)
        doc.undo()
        XCTAssertGreaterThan(try edgePixel().alphaComponent, 0.95)
        doc.undo()
        XCTAssertEqual(doc.state.marks, [plain, framed])
        doc.redo()
        doc.redo()
        XCTAssertEqual(doc.state.marks, [plain, changed])
    }

    @MainActor func testBorderReservesRoomForWrappingAndClampsToCroppedEdges() throws {
        _ = NSApplication.shared
        var mark = try XCTUnwrap(EditorBrush(tool: .text, fontSize: 20).mark(at: .zero, scale: 2))
        mark.kind = .text("标签文字")
        let original = mark.bounds
        let crop = CGRect(x: 80, y: 50, width: original.width + 1, height: 260)
        mark.a = CGPoint(x: crop.maxX, y: crop.minY)
        mark.textBorder = true
        mark.fitLabel(in: crop)
        let wrapped = try XCTUnwrap(mark.label?.string)
        XCTAssertTrue(wrapped.contains("\n"))
        XCTAssertEqual(wrapped.replacingOccurrences(of: "\n", with: ""), "标签文字")
        XCTAssertTrue(crop.insetBy(dx: -0.01, dy: -0.01).contains(mark.bounds))
        mark.a = CGPoint(x: crop.minX, y: crop.maxY)
        mark.fitLabel(in: crop)
        XCTAssertEqual(mark.bounds.minX, crop.minX, accuracy: 0.01)
        XCTAssertEqual(mark.bounds.maxY, crop.maxY, accuracy: 0.01)
        XCTAssertEqual(mark.kind, .text("标签文字"))
        mark.textBorder = false
        mark.fitLabel(in: crop)
        XCTAssertEqual(mark.label?.string, "标签文字")
    }

    @MainActor func testToggleDuringInlineEditPreservesCaretAndMatchesCommittedPosition() throws {
        _ = NSApplication.shared
        var doc = EditorDocument(image: DesignFixture.note())
        doc.crop(to: CGRect(x: 100, y: 100, width: 600, height: 280))
        var draft = EditorBrush(tool: .text).mark(at: CGPoint(x: 100, y: 380), scale: 2)
        draft?.kind = .text("KitPetch")
        let canvas = EditorCanvas(document: .constant(doc), selected: .constant(nil), brush: EditorBrush(tool: .text),
                                  textDraft: Binding(get: { draft }, set: { draft = $0 }), editText: { _ in })
        let surface = EditorSurface(frame: CGRect(x: 0, y: 0, width: 300, height: 140))
        surface.stage = canvas
        surface.syncInlineText()
        let input = try XCTUnwrap(surface.inlineText?.input)
        let selection = NSRange(location: 3, length: 1)
        input.setSelectedRange(selection)
        for enabled in [true, false] {
            draft?.textBorder = enabled
            var committed = try XCTUnwrap(draft)
            committed.fitLabel(in: doc.state.crop)
            for zoom: CGFloat in [0.5, 1.5] {
                surface.setFrameSize(CGSize(width: 600 * zoom, height: 280 * zoom))
                surface.syncInlineText()
                XCTAssertTrue(surface.inlineText?.input === input)
                XCTAssertEqual(input.selectedRange(), selection)
                let top = input.convert(CGPoint.zero, to: surface)
                XCTAssertEqual(top.x, (committed.a.x - 100) * zoom, accuracy: 0.1)
                XCTAssertEqual(top.y, (committed.a.y - 100) * zoom, accuracy: 0.1)
                XCTAssertEqual(input.textContainer?.size.width, committed.availableTextWidth(in: doc.state.crop))
            }
        }
    }

    @MainActor func testExistingTextCanDisableBorderAndUndoAsOneEdit() async throws {
        _ = NSApplication.shared
        let size = CGSize(width: 760, height: 670)
        let editor = ImageEditorView(image: DesignFixture.schedule(scale: 3),
                                    output: { _, _ in false }, cancel: {}, copyOnly: { _ in true })
        let host = NSHostingView(rootView: editor.ignoresSafeArea(.container, edges: .top))
        host.sizingOptions = []
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.integrateContentWithTitlebar()
        window.contentView = host
        window.setContentSize(size)
        func refresh() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
        }
        func descend(_ node: NSView) -> [NSView] { [node] + node.subviews.flatMap(descend) }
        func snapshot(_ name: String) throws {
            guard let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] else { return }
            let root = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: root.appendingPathComponent(name + ".png"))
        }
        try await refresh()
        let surface = try XCTUnwrap(descend(host).compactMap { $0 as? EditorSurface }.first)
        let stage = try XCTUnwrap(surface.stage)
        var mark = try XCTUnwrap(EditorBrush(tool: .text, fontSize: 14, textBorder: true)
            .mark(at: CGPoint(x: 690, y: 380), scale: 3))
        mark.kind = .text("已完成")
        stage.editText(mark)
        try await refresh()
        try snapshot("EditorWithBorderLive")
        surface.finishInlineText(true)
        try await refresh()
        XCTAssertEqual(stage.document.state.marks, [mark])
        XCTAssertEqual(stage.selected, mark.id)
        try snapshot("EditorWithBorderSelected")
        stage.editText(mark)
        try await refresh()
        stage.textDraft.wrappedValue?.textBorder = false
        try await refresh()
        XCTAssertTrue(stage.document.state.marks.first?.textBorder == true)
        surface.finishInlineText(true)
        try await refresh()
        XCTAssertFalse(try XCTUnwrap(stage.document.state.marks.first).textBorder)
        stage.document.undo()
        XCTAssertEqual(stage.document.state.marks, [mark])
    }
}

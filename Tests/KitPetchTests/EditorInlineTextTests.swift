import SwiftUI
import XCTest
@testable import KitPetch

final class EditorInlineTextTests: XCTestCase {
    @MainActor func testInlineTextCompositionEditingAndSingleUndo() async throws {
        _ = NSApplication.shared
        let frame = CGRect(x: 0, y: 0, width: 1060, height: 720)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.integrateContentWithTitlebar()
        let editor = ImageEditorView(image: DesignFixture.schedule(scale: 3),
                                     output: { _, _ in XCTFail("Editing a label should not export"); return false },
                                     cancel: { XCTFail("Escape should cancel only the label") })
        let host = NSHostingView(rootView: editor.ignoresSafeArea(.container, edges: .top))
        host.sizingOptions = []
        window.contentView = host
        window.setContentSize(frame.size)
        func refresh() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(85))
            host.layoutSubtreeIfNeeded()
        }
        func findSurface(_ node: NSView) -> EditorSurface? {
            if let surface = node as? EditorSurface { return surface }
            for child in node.subviews {
                if let surface = findSurface(child) { return surface }
            }
            return nil
        }
        try await refresh()
        let surface = try XCTUnwrap(findSurface(host))
        func click(x: CGFloat, y: CGFloat, count: Int = 1) throws {
            let image = surface.contentFrame
            let point = CGPoint(x: image.minX + x * image.width, y: image.minY + y * image.height)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown,
                location: surface.convert(point, to: nil), modifierFlags: [], timestamp: 0, windowNumber: 0,
                context: nil, eventNumber: 1, clickCount: count, pressure: 1))
            surface.mouseDown(with: event)
        }
        surface.stage?.brush = EditorBrush(tool: .text, ink: .red, fontSize: 18)
        try click(x: 0.69, y: 0.68)
        try await refresh()
        let field = try XCTUnwrap(surface.inlineText?.input)
        XCTAssertTrue(window.firstResponder === field)
        XCTAssertNil(window.attachedSheet)
        XCTAssertEqual(field.insertionPointColor, EditorInk.red.color)
        let replacing = NSRange(location: NSNotFound, length: 0)
        field.setMarkedText("yiwan", selectedRange: NSRange(location: 5, length: 0), replacementRange: replacing)
        try await refresh()
        XCTAssertTrue(field.hasMarkedText())
        field.insertText("已完成", replacementRange: replacing)
        try await refresh()
        XCTAssertEqual(surface.stage?.textDraft.wrappedValue?.label?.string, "已完成")
        XCTAssertEqual(surface.stage?.document.canUndo, false)
        XCTAssertTrue(surface.stage?.document.state.marks.isEmpty == true)
        if let dir = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] {
            let url = URL(fileURLWithPath: dir)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: url.appendingPathComponent("EditorInlineText.png"))
        }
        try click(x: 0.2, y: 0.3)
        try await refresh()
        XCTAssertNil(surface.inlineText)
        let saved = try XCTUnwrap(surface.stage?.document.state.marks.first)
        XCTAssertEqual(saved.kind, .text("已完成"))
        try click(x: 0.72, y: 0.62, count: 2)
        try await refresh()
        let editing = try XCTUnwrap(surface.inlineText?.input)
        XCTAssertEqual(editing.string, "已完成")
        editing.insertText("旧", replacementRange: replacing)
        editing.cancelOperation(nil)
        try await refresh()
        XCTAssertEqual(surface.stage?.document.state.marks, [saved])
        XCTAssertNil(surface.inlineText)
        surface.stage?.document.undo()
        try await refresh()
        XCTAssertEqual(surface.stage?.document.canUndo, false)
        XCTAssertEqual(surface.stage?.document.state.marks.count, 0)
    }

    @MainActor func testCropZoomAndStyleKeepInputAttachedWithoutLosingSelection() throws {
        _ = NSApplication.shared
        var doc = EditorDocument(image: DesignFixture.note())
        doc.crop(to: CGRect(x: 100, y: 100, width: 600, height: 280))
        var draft = EditorBrush(tool: .text).mark(at: CGPoint(x: 210, y: 330), scale: 2)
        draft?.kind = .text("第一行\nLine 2")
        let canvas = EditorCanvas(document: .constant(doc), selected: .constant(nil), brush: EditorBrush(tool: .text),
                                  textDraft: Binding(get: { draft }, set: { draft = $0 }), editText: { _ in })
        let surface = EditorSurface(frame: CGRect(x: 0, y: 0, width: 300, height: 140))
        surface.stage = canvas
        surface.syncInlineText()
        let input = try XCTUnwrap(surface.inlineText?.input)
        let selection = NSRange(location: 1, length: 2)
        input.setSelectedRange(selection)
        func checkPosition(scale: CGFloat) {
            let top = input.convert(NSPoint.zero, to: surface)
            XCTAssertEqual(top.x, 110 * scale, accuracy: 0.1)
            XCTAssertEqual(top.y, 230 * scale, accuracy: 0.1)
        }
        checkPosition(scale: 0.5)
        draft?.ink = .purple
        draft?.weight = 32
        surface.setFrameSize(CGSize(width: 900, height: 420))
        surface.syncInlineText()
        checkPosition(scale: 1.5)
        XCTAssertTrue(surface.inlineText?.input === input)
        XCTAssertEqual(input.selectedRange(), selection)
        XCTAssertEqual(input.insertionPointColor, EditorInk.purple.color)
        XCTAssertEqual(input.font?.pointSize, 32)
        XCTAssertEqual(input.string, "第一行\nLine 2")
        draft?.a = CGPoint(x: 699, y: 101)
        surface.syncInlineText()
        let top = input.convert(NSPoint.zero, to: surface)
        let extent = try XCTUnwrap(draft?.bounds.size)
        XCTAssertLessThanOrEqual(top.x + extent.width * 1.5, surface.contentFrame.maxX + 1)
        XCTAssertGreaterThanOrEqual(top.y - extent.height * 1.5, surface.contentFrame.minY - 1)
    }

    @MainActor func testWrapKeepsExplicitBreaksAndCompleteCharacters() throws {
        _ = NSApplication.shared
        let original = "中文与英文\nKitPetch 跨行输入\n\n测试 🎧 结束"
        var mark = try XCTUnwrap(EditorBrush(tool: .text).mark(at: .zero, scale: 1))
        mark.kind = .text(original)
        mark.wrapTextIfNeeded(in: CGRect(x: 0, y: 0, width: 1000, height: 500))
        XCTAssertEqual(mark.kind, .text(original))
        mark.wrapTextIfNeeded(in: CGRect(x: 0, y: 0, width: 120, height: 500))
        let wrapped = try XCTUnwrap(mark.label?.string)
        XCTAssertNotEqual(wrapped, original)
        XCTAssertEqual(wrapped.replacingOccurrences(of: "\n", with: ""), original.replacingOccurrences(of: "\n", with: ""))
        XCTAssertTrue(wrapped.contains("\n\n测试"))
        XCTAssertLessThanOrEqual(mark.bounds.width, 121)
    }
}

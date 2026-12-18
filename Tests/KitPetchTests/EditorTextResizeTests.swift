import SwiftUI
import XCTest
@testable import KitPetch

/// Dispatch events to the local canvas only. The drafting view, comparison
/// panes and regular editor share the same source-pixel text geometry.
@MainActor
final class EditorTextResizeTests: XCTestCase {
    private func makeSurface(_ text: String, bordered: Bool = false, scale: CGFloat = 1) throws -> EditorSurface {
        _ = NSApplication.shared
        var document = EditorDocument(image: DesignFixture.note())
        var selected: UUID?
        let brush = EditorBrush(tool: .text, ink: .red, fontSize: 22, textBorder: bordered)
        var draft = try XCTUnwrap(brush.mark(at: CGPoint(x: 120, y: 302), scale: 1))
        draft.kind = .text(text)
        var editing: EditorMark? = draft
        let crop = document.state.crop
        let surface = EditorSurface(frame: CGRect(x: 0, y: 0, width: crop.width * scale, height: crop.height * scale))
        surface.stage = EditorCanvas(document: Binding(get: { document }, set: { document = $0 }),
            selected: Binding(get: { selected }, set: { selected = $0 }), brush: brush,
            textDraft: Binding(get: { editing }, set: { editing = $0 }), finishText: { commit in
                if commit, var draft = editing {
                    draft.fitLabel(in: crop)
                    document.put(draft)
                    selected = draft.id
                }
                editing = nil
            }, editText: { editing = $0; selected = nil })
        surface.syncInlineText()
        return surface
    }

    private func mouse(_ type: NSEvent.EventType, _ p: CGPoint, clicks: Int = 1) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1))
    }

    private func drag(_ surface: EditorSurface, from a: CGPoint, by d: CGPoint) throws {
        let b = CGPoint(x: a.x + d.x, y: a.y + d.y)
        surface.mouseDown(with: try mouse(.leftMouseDown, a))
        surface.mouseDragged(with: try mouse(.leftMouseDragged, b))
        surface.mouseUp(with: try mouse(.leftMouseUp, b))
    }

    func testTypingResizePreservesCaretWrapsAndReopensOriginalStringAtSeveralZoomLevels() throws {
        let text = "出差安排和确认事项\nKitPetch 文字标注"
        for zoom: CGFloat in [0.5, 1, 1.75] {
            let view = try makeSurface(text, scale: zoom)
            let stage = try XCTUnwrap(view.stage)
            let box = try XCTUnwrap(view.inlineText)
            let initial = try XCTUnwrap(box.selection?.outline?.boundingBox)
            let edge = CGPoint(x: initial.maxX, y: initial.midY)
            let caret = NSRange(location: 2, length: 2)
            box.input.setSelectedRange(caret)
            XCTAssertTrue(view.hitTest(edge) === view)
            XCTAssertEqual(view.cursor(at: edge), .resizeLeftRight)
            try drag(view, from: edge, by: CGPoint(x: -65 * zoom, y: 0))
            XCTAssertTrue(view.inlineText === box)
            XCTAssertEqual(box.input.selectedRange(), caret)
            XCTAssertEqual(box.input.string, text)
            XCTAssertTrue(stage.document.state.marks.isEmpty)
            let resized = try XCTUnwrap(stage.textDraft.wrappedValue)
            XCTAssertEqual(resized.kind, .text(text))
            XCTAssertEqual(resized.weight, 22)
            XCTAssertGreaterThan(try XCTUnwrap(resized.wrappedText?.split(separator: "\n").count), 2)
            let width = try XCTUnwrap(resized.textBox?.width)
            XCTAssertEqual(width, (initial.width - 8) / zoom - 65, accuracy: 0.01)
            XCTAssertEqual(box.input.textContainer?.size.width, width)
            let live = box.sourceFrame
            view.finishInlineText(true)
            let result = try XCTUnwrap(stage.document.state.marks.first)
            XCTAssertEqual(result.textBox, resized.textBox)
            XCTAssertEqual(live.width, result.bounds.width, accuracy: 1)
            XCTAssertEqual(live.height, result.bounds.height, accuracy: 1)
            let center = CGPoint(x: result.bounds.midX * zoom, y: result.bounds.midY * zoom)
            view.mouseDown(with: try mouse(.leftMouseDown, center, clicks: 2))
            view.syncInlineText()
            let input = try XCTUnwrap(view.inlineText?.input)
            XCTAssertEqual(input.string, text)
            XCTAssertEqual(input.textContainer?.size.width, width)
            view.finishInlineText(false)
            stage.document.undo()
            XCTAssertTrue(stage.document.state.marks.isEmpty)
        }
    }

    func testSelectedTextResizesAtAllEdgesAndCornersWithOppositeEdgeAnchored() throws {
        let view = try makeSurface("标注", bordered: true)
        let stage = try XCTUnwrap(view.stage)
        view.finishInlineText(true)
        let original = try XCTUnwrap(stage.document.state.marks.first)
        let rect = original.bounds
        let corners = EditorSelection(original, crop: stage.document.state.crop, frame: view.bounds, canvas: view.bounds)
        let edges = [CGPoint(x: rect.minX, y: rect.midY), CGPoint(x: rect.maxX, y: rect.midY),
                     CGPoint(x: rect.midX, y: rect.minY), CGPoint(x: rect.midX, y: rect.maxY)]
        for (index, point) in (corners.handles + edges).enumerated() {
            XCTAssertEqual(corners.handle(at: point), index)
            let dx: CGFloat = point.x == rect.midX ? 0 : (point.x == rect.minX ? -21 : 21)
            let dy: CGFloat = point.y == rect.midY ? 0 : (point.y == rect.minY ? -32 : 32)
            try drag(view, from: point, by: CGPoint(x: dx, y: dy))
            let next = try XCTUnwrap(stage.document.state.marks.first)
            XCTAssertEqual(next.bounds.width, rect.width + abs(dx), accuracy: 0.01)
            XCTAssertEqual(next.bounds.height, rect.height + abs(dy), accuracy: 0.01)
            XCTAssertEqual(next.bounds.minX, rect.minX + min(0, dx), accuracy: 0.01)
            XCTAssertEqual(next.bounds.minY, rect.minY + min(0, dy), accuracy: 0.01)
            XCTAssertEqual(next.weight, original.weight)
            XCTAssertEqual(next.id, original.id)
            stage.document.undo()
            XCTAssertEqual(stage.document.state.marks, [original])
            stage.document.redo()
            XCTAssertEqual(stage.document.state.marks, [next])
            stage.document.undo()
        }
        stage.selected = nil
        XCTAssertEqual(view.cursor(at: edges[0]), .resizeLeftRight)
        try drag(view, from: edges[0], by: CGPoint(x: -999, y: 0))
        let expanded = try XCTUnwrap(stage.document.state.marks.first)
        XCTAssertEqual(expanded.bounds.minX, 0, accuracy: 0.01)
        let center = CGPoint(x: expanded.bounds.midX, y: expanded.bounds.midY)
        XCTAssertEqual(view.cursor(at: center), .openHand)
        try drag(view, from: center, by: CGPoint(x: 60, y: -60))
        let moved = try XCTUnwrap(stage.document.state.marks.first)
        XCTAssertEqual(moved.a.x, expanded.a.x + 60, accuracy: 0.01)
        XCTAssertEqual(moved.a.y, expanded.a.y - 60, accuracy: 0.01)
        XCTAssertEqual(moved.textBox, expanded.textBox)
    }

    func testAddingLongTextWidensNarrowBoxEnoughToFitTheCrop() throws {
        let view = try makeSurface("标记", bordered: true)
        let stage = try XCTUnwrap(view.stage)
        var draft = try XCTUnwrap(stage.textDraft.wrappedValue)
        draft.textBox = CGSize(width: 50, height: 32)
        stage.textDraft.wrappedValue = draft
        view.syncInlineText()
        let box = try XCTUnwrap(view.inlineText)
        let added = String(repeating: "本周交付记录", count: 14)
        box.input.insertText(added, replacementRange: NSRange(location: 2, length: 0))
        let live = box.sourceFrame
        XCTAssertGreaterThan(live.width, 70)
        XCTAssertTrue(stage.document.state.crop.insetBy(dx: -0.1, dy: -0.1).contains(live))
        view.finishInlineText(true)
        let mark = try XCTUnwrap(stage.document.state.marks.first)
        XCTAssertEqual(mark.kind, .text("标记" + added))
        XCTAssertEqual(mark.bounds.width, live.width, accuracy: 1)
        XCTAssertTrue(stage.document.state.crop.insetBy(dx: -0.1, dy: -0.1).contains(mark.bounds))
        XCTAssertEqual(mark.weight, 22)
    }

    func testBlueGuideOnlyInEditorAndAdditionalHeightNeverMovesExportedInk() throws {
        let view = try makeSurface("KitPetch")
        let stage = try XCTUnwrap(view.stage)
        let rect = try XCTUnwrap(view.inlineText?.selection?.outline?.boundingBox)
        let edge = CGPoint(x: rect.midX, y: rect.minY)
        XCTAssertEqual(view.cursor(at: edge), .resizeUpDown)
        func assertGuideIsBlue() throws {
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let x = Int(edge.x), y = bitmap.pixelsHigh - 1 - Int(edge.y)
            let samples = (-2...2).compactMap { bitmap.colorAt(x: x, y: y + $0)?.usingColorSpace(.sRGB) }
            XCTAssertTrue(samples.contains { $0.blueComponent > $0.redComponent + 0.14 })
        }
        try assertGuideIsBlue()
        view.finishInlineText(true)
        try assertGuideIsBlue()
        let before = try XCTUnwrap(stage.document.flattened()?.outputPNG())
        let original = try XCTUnwrap(stage.document.state.marks.first)
        try drag(view, from: edge, by: CGPoint(x: 0, y: -60))
        let expanded = try XCTUnwrap(stage.document.state.marks.first)
        XCTAssertEqual(expanded.bounds.height, original.bounds.height + 60, accuracy: 0.1)
        XCTAssertEqual(before, stage.document.flattened()?.outputPNG())
        var bordered = expanded
        bordered.textBorder = true
        bordered.fitLabel(in: stage.document.state.crop)
        stage.document.put(bordered)
        XCTAssertNotEqual(before, stage.document.flattened()?.outputPNG())
        XCTAssertGreaterThan(bordered.bounds.height, expanded.bounds.height)
    }
}

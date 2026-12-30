import SwiftUI
import XCTest
@testable import KitPetch

/// Exercise the real canvas without posting events to the user's desktop.
@MainActor
final class EditorInteractionTests: XCTestCase {
    private func surface(_ tool: EditorTool) -> EditorSurface {
        _ = NSApplication.shared
        var doc = EditorDocument(image: DesignFixture.note())
        var selected: UUID?
        var draft: EditorMark?
        let view = EditorSurface(frame: doc.state.crop)
        view.stage = EditorCanvas(document: Binding(get: { doc }, set: { doc = $0 }),
                                  selected: Binding(get: { selected }, set: { selected = $0 }),
                                  brush: EditorBrush(tool: tool),
                                  textDraft: Binding(get: { draft }, set: { draft = $0 }),
                                  finishText: { _ in draft = nil }, editText: { draft = $0 })
        return view
    }

    private func mouse(_ type: NSEvent.EventType, _ p: CGPoint, clicks: Int = 1,
                       modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: p, modifierFlags: modifiers, timestamp: 0,
                                         windowNumber: 0, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1))
    }

    private func drag(_ view: EditorSurface, _ a: CGPoint, _ b: CGPoint) throws {
        view.mouseDown(with: try mouse(.leftMouseDown, a))
        view.mouseDragged(with: try mouse(.leftMouseDragged, b))
        view.mouseUp(with: try mouse(.leftMouseUp, b))
    }

    func testStraightHighlighterAndMaskDoNotDisplaceEachOther() throws {
        let view = surface(.highlighter)
        let stage = try XCTUnwrap(view.stage)
        let start = CGPoint(x: 60, y: 70)
        let mask = EditorMark(kind: .solid, a: start, b: CGPoint(x: 90, y: 100), ink: .black, weight: 1)
        stage.document.put(mask)
        stage.selected = mask.id
        let end = CGPoint(x: 260, y: 88)
        view.mouseDown(with: try mouse(.leftMouseDown, start, modifiers: [.shift]))
        view.mouseDragged(with: try mouse(.leftMouseDragged, CGPoint(x: 90, y: 120)))
        view.mouseUp(with: try mouse(.leftMouseUp, end))
        let line = try XCTUnwrap(stage.document.state.marks.last)
        XCTAssertEqual(line.kind, .highlighter([]))
        XCTAssertEqual(line.b.y, start.y, accuracy: 0.01)
        XCTAssertEqual(line.b.x, end.x, accuracy: 0.01)
        XCTAssertEqual(stage.document.state.marks, [mask, line])
        view.stage?.brush.tool = .mask
        try drag(view, CGPoint(x: 150, y: 70), CGPoint(x: 190, y: 110))
        XCTAssertEqual(stage.document.state.marks.count, 3)
        XCTAssertEqual(Array(stage.document.state.marks.prefix(2)), [mask, line])
        XCTAssertTrue(stage.document.state.marks.last?.isMask == true)
    }

    func testRegionResizesMovesAndSupportsOptionOverlappingDrag() throws {
        let view = surface(.highlight)
        let stage = try XCTUnwrap(view.stage)
        try drag(view, CGPoint(x: 40, y: 50), CGPoint(x: 200, y: 150))
        let first = try XCTUnwrap(stage.document.state.marks.first)
        XCTAssertTrue(first.isSpotlight)
        try drag(view, CGPoint(x: 203, y: 153), CGPoint(x: 253, y: 173))
        try drag(view, CGPoint(x: 120, y: 100), CGPoint(x: 130, y: 105))
        let moved = try XCTUnwrap(stage.document.state.marks.first)
        XCTAssertEqual(moved.id, first.id)
        XCTAssertEqual(moved.bounds, CGRect(x: 50, y: 55, width: 210, height: 120))
        let end = CGPoint(x: 320, y: 215)
        view.mouseDown(with: try mouse(.leftMouseDown, CGPoint(x: 170, y: 110), modifiers: [.option]))
        view.mouseDragged(with: try mouse(.leftMouseDragged, end))
        view.mouseUp(with: try mouse(.leftMouseUp, end))
        XCTAssertEqual(stage.document.state.marks.count, 2)
        stage.document.undo()
        XCTAssertEqual(stage.document.state.marks, [moved])
        stage.document.redo()
        XCTAssertEqual(stage.document.state.marks.count, 2)
    }

    func testFirstDragInNewScreenshotEditorDrawsAnOutlineRectangle() async throws {
        _ = NSApplication.shared
        let frame = CGRect(x: 0, y: 0, width: 1060, height: 720)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let editor = ImageEditorView(image: DesignFixture.note(), output: { _, _ in false }, cancel: {})
        let host = NSHostingView(rootView: editor)
        host.sizingOptions = []
        window.contentView = host
        window.setContentSize(frame.size)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        host.layoutSubtreeIfNeeded()
        func findSurface(_ node: NSView) -> EditorSurface? {
            if let surface = node as? EditorSurface { return surface }
            for child in node.subviews { if let surface = findSurface(child) { return surface } }
            return nil
        }
        let canvas = try XCTUnwrap(findSurface(host))
        let stage = try XCTUnwrap(canvas.stage)
        XCTAssertEqual(stage.brush.tool, .rect)
        let crop = stage.document.state.crop
        let box = canvas.contentFrame.insetBy(dx: canvas.contentFrame.width / 4, dy: canvas.contentFrame.height / 4)
        try drag(canvas, canvas.convert(box.origin, to: nil),
                 canvas.convert(CGPoint(x: box.maxX, y: box.maxY), to: nil))
        let mark = try XCTUnwrap(stage.document.state.marks.first)
        XCTAssertEqual(mark.kind, .rect)
        XCTAssertFalse(mark.contains(CGPoint(x: mark.bounds.midX, y: mark.bounds.midY), tolerance: 0))
        XCTAssertEqual(stage.document.state.crop, crop)
        XCTAssertEqual(stage.selected, mark.id)
    }

    func testDragBottomEdgeWithRectangleToolAndKeepDrawingInside() throws {
        let view = surface(.rect)
        let stage = try XCTUnwrap(view.stage)
        try drag(view, CGPoint(x: 40, y: 50), CGPoint(x: 310, y: 255))
        let original = try XCTUnwrap(stage.document.state.marks.first)
        let edge = CGPoint(x: 208, y: 52), end = CGPoint(x: 260, y: 37)
        XCTAssertEqual(view.cursor(at: edge), .openHand)
        view.mouseDown(with: try mouse(.leftMouseDown, edge))
        XCTAssertEqual(view.cursor(at: edge), .closedHand)
        view.mouseDragged(with: try mouse(.leftMouseDragged, end))
        XCTAssertEqual(view.cursor(at: end), .closedHand)
        XCTAssertEqual(stage.document.state.marks, [original])
        view.mouseUp(with: try mouse(.leftMouseUp, end))
        XCTAssertEqual(view.cursor(at: end), .openHand)
        XCTAssertEqual(stage.selected, original.id)
        XCTAssertEqual(stage.document.state.marks.count, 1)
        XCTAssertEqual(stage.document.state.marks.first?.bounds, original.bounds.offsetBy(dx: 52, dy: -15))
        XCTAssertEqual(view.stage?.brush.tool, .rect)
        let inside = CGPoint(x: 125, y: 100)
        XCTAssertEqual(view.cursor(at: inside), .crosshair)
        try drag(view, inside, CGPoint(x: 193, y: 160))
        XCTAssertEqual(stage.document.state.marks.count, 2)
        stage.document.undo()
        stage.document.undo()
        XCTAssertEqual(stage.document.state.marks, [original])
    }

    func testMaskGuidanceExplainsOptionDragInBothLanguages() {
        for (language, name, hand) in [("zh-Hans", "遮盖", "手形"), ("en", "Mask", "hand")] {
            XCTAssertEqual(RecordingStrings.text("mask.name", table: "Editor", language: language), name)
            let hint = RecordingStrings.text("mask.hint", table: "Editor", language: language)
            XCTAssertTrue(hint.contains(hand))
            XCTAssertTrue(hint.contains("⌥"))
            let footer = RecordingStrings.text("mask.overlayHint", table: "Editor", language: language)
            XCTAssertTrue(footer.contains("⌥"))
            // In the 760 pt editor, leave room between the centered drag target and the pin button.
            XCTAssertLessThan((footer as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12)]).width, 240)
        }
    }

    func testMaskDrawsInsideHollowRectangleButMovesItWithinStrokeTolerance() throws {
        let view = surface(.mask)
        let stage = try XCTUnwrap(view.stage)
        let rect = EditorMark(kind: .rect, a: CGPoint(x: 40, y: 60), b: CGPoint(x: 320, y: 220),
                              ink: .red, weight: 3)
        stage.document.put(rect)
        let start = CGPoint(x: 120, y: 76)
        XCTAssertEqual(view.cursor(at: start), .crosshair)
        try drag(view, start, CGPoint(x: 160, y: 116))
        XCTAssertEqual(stage.document.state.marks.map(\.kind), [.rect, .solid])
        XCTAssertEqual(stage.document.state.marks.first, rect)
        stage.document.undo()
        stage.selected = nil

        // The same image point at 1/4 scale is now just 4 view points inside the stroke.
        view.setFrameSize(CGSize(width: view.bounds.width / 4, height: view.bounds.height / 4))
        let nearEdge = CGPoint(x: start.x / 4, y: start.y / 4)
        XCTAssertEqual(view.cursor(at: nearEdge), .openHand)
        try drag(view, nearEdge, CGPoint(x: nearEdge.x + 10, y: nearEdge.y + 10))
        var moved = rect
        moved.move(by: CGPoint(x: 40, y: 40))
        XCTAssertEqual(stage.document.state.marks, [moved])
        XCTAssertEqual(stage.selected, moved.id)
        XCTAssertEqual(view.stage?.brush.tool, .mask)
    }

    func testMaskOptionDragOverFilledRectangleDoesNotRequireReselectingTool() throws {
        let view = surface(.mask)
        let stage = try XCTUnwrap(view.stage)
        let rect = EditorMark(kind: .filledRect, a: CGPoint(x: 40, y: 60), b: CGPoint(x: 320, y: 220),
                              ink: .red, weight: 3)
        stage.document.put(rect)
        let start = CGPoint(x: 160, y: 120), end = CGPoint(x: 180, y: 140)
        XCTAssertEqual(view.cursor(at: start), .openHand)
        try drag(view, start, end)
        var moved = rect
        moved.move(by: CGPoint(x: 20, y: 20))
        XCTAssertEqual(stage.document.state.marks, [moved])
        XCTAssertEqual(stage.selected, moved.id)
        XCTAssertEqual(view.cursor(at: end, modifiers: .option), .crosshair)
        view.mouseDown(with: try mouse(.leftMouseDown, end, modifiers: .option))
        view.mouseDragged(with: try mouse(.leftMouseDragged, start))
        view.mouseUp(with: try mouse(.leftMouseUp, start))
        XCTAssertEqual(stage.document.state.marks.map(\.kind), [.filledRect, .solid])
        XCTAssertEqual(stage.document.state.marks.first, moved)
        stage.document.undo()
        XCTAssertEqual(stage.document.state.marks, [moved])
        stage.document.redo()
        XCTAssertEqual(stage.document.state.marks.map(\.kind), [.filledRect, .solid])
    }

    func testSelectedCornerResizesBackwardsRectangleAtMultipleZoomLevels() throws {
        let view = surface(.rect)
        let stage = try XCTUnwrap(view.stage)
        try drag(view, CGPoint(x: 310, y: 280), CGPoint(x: 50, y: 120))
        let original = try XCTUnwrap(stage.document.state.marks.first)
        for scale: CGFloat in [0.25, 1, 2] {
            let crop = stage.document.state.crop
            view.setFrameSize(CGSize(width: crop.width * scale, height: crop.height * scale))
            let guide = EditorSelection(original, crop: crop, frame: view.contentFrame, canvas: view.bounds)
            let handle = guide.handles[2]
            XCTAssertEqual(guide.handle(at: CGPoint(x: handle.x - 5, y: handle.y)), 2)
            XCTAssertNotEqual(view.cursor(at: handle), .openHand)
            try drag(view, handle, CGPoint(x: handle.x + 32 * scale, y: handle.y))
            XCTAssertEqual(stage.document.state.marks.count, 1)
            XCTAssertEqual(stage.document.state.marks.first?.bounds, CGRect(x: 50, y: 120, width: 292, height: 160))
            stage.document.undo()
        }
    }

    func testMoveAcrossToolsIncludingTextDoubleClickAndNoNewBadge() throws {
        let view = surface(.number)
        let stage = try XCTUnwrap(view.stage)
        for kind in [EditorMark.Kind.text("拖动文字"), .line, .arrow, .ellipse, .pen([]), .number(1),
                     .filledRect, .solid, .mosaic, .blur] {
            let a = CGPoint(x: 60, y: 120)
            let mark = EditorMark(kind: kind, a: a, b: CGPoint(x: 260, y: 200), ink: .orange, weight: 20)
            stage.document.put(mark)
            stage.selected = nil
            var grab = CGPoint(x: 160, y: 160)
            switch kind {
            case .text: grab = CGPoint(x: 72, y: 110)
            case .number: grab = a
            case .ellipse: grab.y = 120
            default: break
            }
            let end = CGPoint(x: grab.x, y: grab.y + 40)
            XCTAssertEqual(view.cursor(at: grab), .openHand)
            try drag(view, grab, end)
            var moved = mark
            moved.move(by: CGPoint(x: 0, y: 40))
            XCTAssertEqual(stage.document.state.marks, [moved])
            XCTAssertEqual(view.stage?.brush.tool, .number)
            if case .text = kind {
                view.mouseDown(with: try mouse(.leftMouseDown, end, clicks: 2))
                XCTAssertEqual(stage.textDraft.wrappedValue, moved)
                XCTAssertFalse(view.isDraggingMark)
                view.mouseDown(with: try mouse(.leftMouseDown, .zero))
                XCTAssertNil(stage.textDraft.wrappedValue)
            }
            stage.document.undo()
            stage.document.undo()
            XCTAssertFalse(stage.document.canUndo)
        }
    }

    func testPhotoCanMoveAndStillAcceptAnnotationsAndCrop() throws {
        let view = surface(.text)
        let stage = try XCTUnwrap(view.stage)
        let photo = EditorPhoto(pixels: try XCTUnwrap(stage.document.original))
        stage.selected = try stage.document.insert([photo], placement: .overlay)
        let rect = try XCTUnwrap(stage.document.state.photos.first?.bounds)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let end = CGPoint(x: center.x + 12, y: center.y)
        try drag(view, center, end)
        XCTAssertEqual(stage.document.state.photos.first?.bounds, rect.offsetBy(dx: 12, dy: 0))
        XCTAssertNil(stage.textDraft.wrappedValue)
        stage.selected = nil
        XCTAssertEqual(view.cursor(at: end), .iBeam)
        let edge = CGPoint(x: rect.minX + 12, y: rect.midY)
        XCTAssertEqual(view.cursor(at: edge), .openHand)
        view.stage?.brush.tool = .pen
        try drag(view, center, end)
        XCTAssertEqual(stage.document.state.marks.last?.kind, .pen([]))
        view.stage?.brush.tool = .crop
        XCTAssertEqual(view.cursor(at: center), .crosshair)
        try drag(view, center, CGPoint(x: center.x + 80, y: center.y + 90))
        XCTAssertEqual(stage.document.state.crop.size, CGSize(width: 80, height: 90))
        XCTAssertEqual(stage.document.state.marks.count, 2)
    }

    func testOptionAtMouseDownAllowsDrawingOverFilledMarks() throws {
        let view = surface(.filledRect)
        let stage = try XCTUnwrap(view.stage)
        try drag(view, CGPoint(x: 50, y: 70), CGPoint(x: 250, y: 200))
        let original = try XCTUnwrap(stage.document.state.marks.first)
        let start = CGPoint(x: 100, y: 100)
        view.stage?.brush.tool = .arrow
        XCTAssertEqual(view.cursor(at: start), .openHand)
        XCTAssertEqual(view.cursor(at: start, modifiers: .option), .crosshair)
        view.mouseDown(with: try mouse(.leftMouseDown, start, modifiers: .option))
        view.mouseUp(with: try mouse(.leftMouseUp, CGPoint(x: 180, y: 160)))
        XCTAssertEqual(stage.document.state.marks.count, 2)
        XCTAssertEqual(stage.document.state.marks.first, original)
        XCTAssertEqual(stage.document.state.marks.last?.kind, .arrow)
    }

    func testSelectionPaintsOnlyOnCanvasAndPickerBypassesIt() throws {
        let view = surface(.rect)
        let stage = try XCTUnwrap(view.stage)
        try drag(view, CGPoint(x: 42, y: 207), CGPoint(x: 442, y: 275))
        let selected = stage.selected
        let result = try XCTUnwrap(stage.document.flattened()?.outputPNG())
        func preview() throws -> Data {
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        }
        let active = try preview()
        if let dir = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] {
            let url = URL(fileURLWithPath: dir)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try active.write(to: url.appendingPathComponent("EditorSelection.png"))
        }
        stage.selected = nil
        let idle = try preview()
        XCTAssertNotEqual(active, idle)
        XCTAssertEqual(stage.document.flattened()?.outputPNG(), result)
        stage.selected = selected
        view.stage?.colorPicking = .constant(true)
        XCTAssertEqual(view.cursor(at: CGPoint(x: 195, y: 207)), .crosshair)
        XCTAssertEqual(try preview(), idle)
    }
}

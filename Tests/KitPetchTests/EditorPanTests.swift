import SwiftUI
import XCTest
@testable import KitPetch

/// Deliver events directly to an offscreen editor. No input is posted to the desktop.
@MainActor
final class EditorPanTests: XCTestCase {
    private func viewport(_ tool: EditorTool, zoom: CGFloat = 2) -> EditorViewport {
        _ = NSApplication.shared
        let view = EditorViewport(frame: CGRect(x: 0, y: 0, width: 640, height: 440))
        var doc = EditorDocument(image: DesignFixture.note())
        var selected: UUID?
        view.update(EditorCanvas(document: Binding(get: { doc }, set: { doc = $0 }),
                                 selected: Binding(get: { selected }, set: { selected = $0 }),
                                 brush: EditorBrush(tool: tool), zoom: .constant(zoom), fit: 0.4,
                                 displayScale: 1, editText: { _ in XCTFail("Unexpected text edit") }))
        view.layoutSubtreeIfNeeded()
        return view
    }

    private func mouse(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                         windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    private func space(_ type: NSEvent.EventType) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0,
                                       windowNumber: 0, context: nil, characters: " ", charactersIgnoringModifiers: " ",
                                       isARepeat: false, keyCode: 49))
    }

    private func drag(_ surface: EditorSurface, from a: CGPoint, to b: CGPoint) throws {
        surface.mouseDown(with: try mouse(.leftMouseDown, a))
        surface.mouseDragged(with: try mouse(.leftMouseDragged, b))
        surface.mouseUp(with: try mouse(.leftMouseUp, b))
    }

    func testSelectDragsBlankCanvasInWindowPointsAndClampsBothAxes() throws {
        let view = viewport(.select)
        let surface = view.surface
        let start = CGPoint(x: 240, y: 180)
        let initial = view.contentView.bounds
        surface.mouseDown(with: try mouse(.leftMouseDown, start))
        surface.mouseDragged(with: try mouse(.leftMouseDragged, CGPoint(x: 268, y: 220)))
        XCTAssertEqual(view.contentView.bounds, initial.offsetBy(dx: -28, dy: -40))
        let end = CGPoint(x: 300, y: 150)
        surface.mouseDragged(with: try mouse(.leftMouseDragged, end))
        surface.mouseUp(with: try mouse(.leftMouseUp, end))
        XCTAssertEqual(view.contentView.bounds, initial.offsetBy(dx: -60, dy: 30))
        try drag(surface, from: start, to: CGPoint(x: 4000, y: 4000))
        XCTAssertEqual(view.contentView.bounds.origin, .zero)
        try drag(surface, from: start, to: CGPoint(x: -4000, y: -4000))
        let page = try XCTUnwrap(view.documentView)
        XCTAssertEqual(view.contentView.bounds.maxX, page.bounds.maxX)
        XCTAssertEqual(view.contentView.bounds.maxY, page.bounds.maxY)
        let stage = try XCTUnwrap(surface.stage)
        XCTAssertFalse(stage.document.canUndo)
        XCTAssertTrue(stage.document.state.marks.isEmpty)
        XCTAssertEqual(stage.zoom.wrappedValue, 2)
    }

    func testSpaceTemporarilyPansAcrossToolsAndReleasesBackToDrawing() throws {
        let start = CGPoint(x: 200, y: 180), end = CGPoint(x: 320, y: 240)
        for tool in EditorTool.allCases where tool != .select {
            let view = viewport(tool)
            let surface = view.surface
            let initial = view.contentView.bounds
            let stage = try XCTUnwrap(surface.stage)
            let crop = stage.document.state.crop
            surface.keyDown(with: try space(.keyDown))
            try drag(surface, from: start, to: end)
            surface.keyUp(with: try space(.keyUp))
            XCTAssertEqual(view.contentView.bounds, initial.offsetBy(dx: -120, dy: -60), tool.rawValue)
            XCTAssertEqual(surface.stage?.brush.tool, tool)
            XCTAssertEqual(stage.document.state.crop, crop)
            XCTAssertFalse(stage.document.canUndo, tool.rawValue)
            if tool == .rect {
                try drag(surface, from: start, to: end)
                XCTAssertEqual(stage.document.state.marks.map(\.kind), [.rect])
                XCTAssertEqual(view.contentView.bounds, initial.offsetBy(dx: -120, dy: -60))
            }
        }
    }

    func testMiddleButtonPansAndReleasesWithoutChangingTool() throws {
        let view = viewport(.arrow)
        let surface = view.surface
        let initial = view.contentView.bounds
        func middle(_ type: CGEventType, _ x: CGFloat) throws -> NSEvent {
            let point = CGPoint(x: x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - 180)
            let input = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: type,
                                              mouseCursorPosition: point, mouseButton: .center))
            let event = try XCTUnwrap(NSEvent(cgEvent: input))
            XCTAssertEqual(event.buttonNumber, 2)
            return event
        }
        surface.otherMouseDown(with: try middle(.otherMouseDown, 320))
        surface.otherMouseDragged(with: try middle(.otherMouseDragged, 240))
        surface.otherMouseUp(with: try middle(.otherMouseUp, 240))
        XCTAssertEqual(view.contentView.bounds, initial.offsetBy(dx: 80, dy: 0))
        let stage = try XCTUnwrap(surface.stage)
        XCTAssertFalse(stage.document.canUndo)
        XCTAssertEqual(stage.brush.tool, .arrow)
        try drag(surface, from: CGPoint(x: 240, y: 180), to: CGPoint(x: 300, y: 220))
        XCTAssertEqual(stage.document.state.marks.map(\.kind), [.arrow])
    }

    func testSelectedMarkWinsOrdinaryDragButSpacePanPreservesRedo() throws {
        let view = viewport(.select)
        let surface = view.surface
        let stage = try XCTUnwrap(surface.stage)
        let initial = view.contentView.bounds
        let crop = stage.document.state.crop
        let mark = EditorMark(kind: .filledRect, a: CGPoint(x: crop.midX - 50, y: crop.midY - 40),
                              b: CGPoint(x: crop.midX + 50, y: crop.midY + 40), ink: .red, weight: 3)
        stage.document.put(mark)
        stage.selected = mark.id
        let start = surface.convert(CGPoint(x: surface.bounds.midX, y: surface.bounds.midY), to: nil)
        let end = CGPoint(x: start.x + 40, y: start.y + 20)
        try drag(surface, from: start, to: end)
        XCTAssertEqual(view.contentView.bounds, initial)
        var moved = mark
        moved.move(by: CGPoint(x: 20, y: 10))
        XCTAssertEqual(stage.document.state.marks, [moved])
        stage.document.undo()
        XCTAssertEqual(stage.document.state.marks, [mark])
        surface.keyDown(with: try space(.keyDown))
        try drag(surface, from: start, to: end)
        surface.keyUp(with: try space(.keyUp))
        XCTAssertEqual(view.contentView.bounds, initial.offsetBy(dx: -40, dy: -20))
        XCTAssertEqual(stage.document.state.marks, [mark])
        XCTAssertTrue(stage.document.canRedo)
        stage.document.redo()
        XCTAssertEqual(stage.document.state.marks, [moved])
    }

    func testFittedCanvasStaysCentered() throws {
        let view = viewport(.select, zoom: 0.4)
        try drag(view.surface, from: CGPoint(x: 270, y: 200), to: CGPoint(x: 330, y: 240))
        XCTAssertEqual(view.contentView.bounds.origin, .zero)
        XCTAssertFalse(try XCTUnwrap(view.surface.stage).document.canUndo)
    }

    func testPanCursorReleaseAndReversingAtEdge() throws {
        let view = viewport(.rect)
        let surface = view.surface
        let start = CGPoint(x: 300, y: 190)
        let center = CGPoint(x: surface.bounds.midX, y: surface.bounds.midY)
        XCTAssertEqual(surface.cursor(at: center), .crosshair)
        surface.keyDown(with: try space(.keyDown))
        XCTAssertEqual(surface.cursor(at: center), .openHand)
        surface.mouseDown(with: try mouse(.leftMouseDown, start))
        XCTAssertEqual(surface.cursor(at: center), .closedHand)
        surface.keyUp(with: try space(.keyUp))
        surface.mouseDragged(with: try mouse(.leftMouseDragged, CGPoint(x: 1500, y: 1200)))
        XCTAssertEqual(view.contentView.bounds.origin, .zero)
        let end = CGPoint(x: 1490, y: 1195)
        surface.mouseDragged(with: try mouse(.leftMouseDragged, end))
        surface.mouseUp(with: try mouse(.leftMouseUp, end))
        XCTAssertEqual(view.contentView.bounds.origin, CGPoint(x: 10, y: 5))
        XCTAssertEqual(surface.cursor(at: center), .crosshair)
        XCTAssertFalse(try XCTUnwrap(surface.stage).document.canUndo)
    }

    func testSpaceRespectsTextColorPickingAndWindowFocus() throws {
        let view = viewport(.rect)
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = view
        let stage = try XCTUnwrap(view.surface.stage)
        let down = try space(.keyDown)
        view.surface.stage?.textDraft = .constant(EditorBrush(tool: .text).mark(at: .zero, scale: 1))
        XCTAssertFalse(view.handlePanKey(down))
        view.surface.stage = stage
        view.surface.stage?.colorPicking = .constant(true)
        XCTAssertFalse(view.handlePanKey(down))
        view.surface.stage = stage
        let field = NSTextView(frame: CGRect(x: 0, y: 0, width: 100, height: 30))
        view.addSubview(field)
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertFalse(view.handlePanKey(down))
        XCTAssertTrue(window.makeFirstResponder(view.surface))
        XCTAssertTrue(view.handlePanKey(down))
        view.surface.mouseDown(with: try mouse(.leftMouseDown, CGPoint(x: 320, y: 180)))
        XCTAssertTrue(view.isPanning)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        XCTAssertFalse(view.isPanning)
        XCTAssertFalse(view.spaceHeld)
    }

    func testOnlyOverflowingAxisMoves() throws {
        let view = viewport(.select, zoom: 0.95)
        let origin = view.contentView.bounds.origin
        XCTAssertGreaterThan(origin.x, 10)
        XCTAssertEqual(origin.y, 0)
        try drag(view.surface, from: CGPoint(x: 300, y: 200), to: CGPoint(x: 310, y: 150))
        XCTAssertEqual(view.contentView.bounds.origin, CGPoint(x: origin.x - 10, y: 0))
    }

    func testDesktopWindowHitTestingAndPanWithoutAddingMarks() async throws {
        _ = NSApplication.shared
        try XCTSkipUnless(!NSScreen.screens.isEmpty, "需要桌面窗口。")
        let view = viewport(.select)
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = view
        window.center()
        window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(100))
        view.layoutSubtreeIfNeeded()
        let initial = view.contentView.bounds
        let start = CGPoint(x: 250, y: 160), end = CGPoint(x: 310, y: 200)
        func dragInWindow() throws {
            // A background window can consume mouse down just to activate.
            // Route the drag to AppKit's hit view without taking desktop focus.
            let hit = try XCTUnwrap(window.contentView?.hitTest(start))
            XCTAssertTrue(hit === view.surface)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseDragged, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: type == .leftMouseDown ? start : end,
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                switch type {
                case .leftMouseDown: hit.mouseDown(with: event)
                case .leftMouseDragged: hit.mouseDragged(with: event)
                default: hit.mouseUp(with: event)
                }
            }
        }
        try dragInWindow()
        XCTAssertEqual(view.contentView.bounds, initial.offsetBy(dx: -60, dy: -40))
        view.surface.stage?.brush.tool = .rect
        XCTAssertTrue(window.makeFirstResponder(view.surface))
        let responder = try XCTUnwrap(window.firstResponder)
        XCTAssertTrue(responder === view.surface)
        responder.keyDown(with: try space(.keyDown))
        XCTAssertTrue(view.spaceHeld)
        try dragInWindow()
        responder.keyUp(with: try space(.keyUp))
        XCTAssertFalse(view.spaceHeld)
        XCTAssertEqual(view.contentView.bounds, initial.offsetBy(dx: -120, dy: -80))
        let stage = try XCTUnwrap(view.surface.stage)
        XCTAssertFalse(stage.document.canUndo)
        try dragInWindow()
        XCTAssertEqual(stage.document.state.marks.map(\.kind), [.rect])
        XCTAssertEqual(view.contentView.bounds, initial.offsetBy(dx: -120, dy: -80))
    }
}

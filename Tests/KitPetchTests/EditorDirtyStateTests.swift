import SwiftUI
import XCTest
@testable import KitPetch

@MainActor
final class EditorDirtyStateTests: XCTestCase {
    func testChangesTrackCurrentScreenshotInsteadOfUndoAvailability() throws {
        let original = DesignFixture.note()
        var doc = EditorDocument(image: original)
        let mark = EditorMark(kind: .line, a: CGPoint(x: 15, y: 25), b: CGPoint(x: 90, y: 70),
                              ink: .red, weight: 3)
        XCTAssertFalse(doc.isModified)
        doc.put(mark)
        XCTAssertTrue(doc.isModified)
        doc.delete(id: mark.id)
        XCTAssertTrue(doc.canUndo)
        XCTAssertFalse(doc.isModified)
        doc.undo()
        XCTAssertTrue(doc.isModified)
        doc.undo()
        XCTAssertFalse(doc.isModified)
        doc.redo()
        XCTAssertTrue(doc.isModified)
        doc.redo()
        XCTAssertFalse(doc.isModified)

        doc.crop(to: doc.state.crop.insetBy(dx: 6, dy: 6))
        XCTAssertTrue(doc.isModified)
        doc.undo()
        XCTAssertFalse(doc.isModified)
        let pixels = try XCTUnwrap(StillFormat.pixels(of: DesignFixture.schedule()))
        let overlay = try doc.insert([EditorPhoto(pixels: pixels)], placement: .overlay)
        XCTAssertTrue(doc.isModified)
        doc.delete(id: overlay)
        XCTAssertFalse(doc.isModified)
    }

    func testReturningToInitialBackgroundIgnoresUnusedControls() {
        let original = DesignFixture.note()
        let style = ShotBackground(style: .gradient(1), padding: 12)
        var doc = EditorDocument(image: original)
        doc.setBackground(style)
        XCTAssertTrue(doc.isModified)
        var off = style
        off.useSource(from: .none)
        doc.setBackground(off)
        XCTAssertFalse(doc.isModified)

        var remembered = EditorDocument(image: original, remembered: style)
        XCTAssertFalse(remembered.isModified)
        remembered.setBackground(.none)
        XCTAssertTrue(remembered.isModified)
        remembered.setBackground(style)
        XCTAssertFalse(remembered.isModified)
    }

    func testWallpaperRefreshIsNotAnEditButItsSettingsAre() throws {
        let original = DesignFixture.note()
        let first = try XCTUnwrap(StillFormat.pixels(of: original))
        let second = try XCTUnwrap(StillFormat.pixels(of: DesignFixture.schedule()))
        var doc = EditorDocument(image: original, background: .wallpaper(first))
        var refreshed = ShotBackground.wallpaper(second)
        doc.setBackground(refreshed)
        XCTAssertFalse(doc.isModified)
        refreshed.blur = 12
        doc.setBackground(refreshed)
        XCTAssertTrue(doc.isModified)
        doc.undo()
        XCTAssertFalse(doc.isModified)
    }

    func testLiveCheckSeesDraftDrawingAndUndoBeforeNextRender() async throws {
        _ = NSApplication.shared
        let frame = CGRect(x: 0, y: 0, width: 1060, height: 720)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var live: (() -> Bool)?
        var notifications = [Bool]()
        let editor = ImageEditorView(image: DesignFixture.schedule(scale: 3), output: { _, _ in
            XCTFail("Browsing and editing should not export the image")
            return false
        }, cancel: { XCTFail("Escape should only cancel the draft") },
           onDirty: { notifications.append($0) }, bindDirtyCheck: { live = $0 })
        let host = NSHostingView(rootView: editor)
        host.sizingOptions = []
        window.contentView = host
        window.setContentSize(frame.size)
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
        let check = try XCTUnwrap(live)
        let stage = try XCTUnwrap(surface.stage)
        stage.zoom.wrappedValue = 1.5
        try await refresh()
        XCTAssertFalse(check())
        XCTAssertTrue(notifications.isEmpty)

        surface.stage?.brush.tool = .text
        let click = CGPoint(x: surface.contentFrame.midX, y: surface.contentFrame.midY)
        surface.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown,
            location: surface.convert(click, to: nil), modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
        try await refresh()
        let field = try XCTUnwrap(surface.inlineText?.input)
        let insertion = NSRange(location: NSNotFound, length: 0)
        field.insertText("   ", replacementRange: insertion)
        XCTAssertFalse(check())
        try await refresh()
        XCTAssertTrue(notifications.isEmpty)
        field.insertText("标注", replacementRange: insertion)
        XCTAssertTrue(check())
        try await refresh()
        XCTAssertEqual(notifications.last, true)
        field.cancelOperation(nil)
        XCTAssertFalse(check())
        try await refresh()
        XCTAssertEqual(notifications.last, false)

        let mark = EditorMark(kind: .rect, a: CGPoint(x: 40, y: 40), b: CGPoint(x: 80, y: 60),
                              ink: .blue, weight: 3)
        stage.document.put(mark)
        XCTAssertTrue(check())
        stage.document.undo()
        XCTAssertFalse(check())
        stage.document.redo()
        XCTAssertTrue(check())
        stage.document.delete(id: mark.id)
        XCTAssertFalse(check())
    }
}

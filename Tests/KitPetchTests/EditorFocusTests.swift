import AppKit
import XCTest
@testable import KitPetch

// Simulate a delayed key-window handoff without changing the desktop's focus.
@MainActor private final class EditorFocusWindow: NSWindow {
    var onSpace = true
    var shown = true
    var minimized = false
    var key = false
    var main = false
    var simulatedSheet: NSWindow?
    var closeRequests = 0

    override var isOnActiveSpace: Bool { onSpace }
    override var isVisible: Bool { shown }
    override var isMiniaturized: Bool { minimized }
    override var isKeyWindow: Bool { key }
    override var isMainWindow: Bool { main }
    override var attachedSheet: NSWindow? { simulatedSheet }
    override func makeKey() { key = true }
    override func makeMain() { main = true }
    override func performClose(_ sender: Any?) { closeRequests += 1 }

    static func make() -> EditorFocusWindow {
        _ = NSApplication.shared
        let window = EditorFocusWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
                                       styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }
}

@MainActor
final class EditorFocusTests: XCTestCase {
    private func key(_ window: NSWindow, _ modifiers: NSEvent.ModifierFlags = .command,
                     text: String = "w", repeated: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: text, charactersIgnoringModifiers: text, isARepeat: repeated, keyCode: 13))
    }

    func testEditorReclaimsPreviousNonactivatingPreviewButNotAnotherWindow() {
        let window = EditorFocusWindow.make()
        let preview = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        preview.isReleasedWhenClosed = false
        let other = EditorFocusWindow.make()
        defer { window.close(); other.close(); preview.close() }
        AppController.finishEditorFocus(window, key: other, previousKey: preview)
        AppController.finishEditorFocus(window, key: other, previousKey: other)
        AppController.finishEditorFocus(window, key: preview, previousKey: nil)
        XCTAssertFalse(window.key || window.main)
        AppController.finishEditorFocus(window, key: preview, previousKey: preview)
        XCTAssertTrue(window.key && window.main)
        window.main = false
        AppController.finishEditorFocus(window, key: window, previousKey: preview)
        XCTAssertTrue(window.main)
    }

    func testDeferredActivationRespectsSpaceVisibilityAndSheets() {
        let window = EditorFocusWindow.make()
        defer { window.close() }
        func finish() { AppController.finishEditorFocus(window, key: nil, previousKey: nil) }
        window.shown = false
        finish()
        window.shown = true
        window.onSpace = false
        finish()
        window.onSpace = true
        window.minimized = true
        finish()
        window.minimized = false
        let sheet = EditorFocusWindow.make()
        window.simulatedSheet = sheet
        finish()
        window.simulatedSheet = nil
        sheet.close()
        XCTAssertFalse(window.main || window.key)
        finish()
        XCTAssertTrue(window.main && window.key)
    }

    func testCloseUsesNativeRequestOnceEvenWithToolbarFocusAndNoMainWindow() throws {
        let window = EditorFocusWindow.make()
        let viewport = EditorViewport(frame: .zero)
        window.contentView = viewport
        defer { window.close() }
        let close = try key(window)
        XCTAssertFalse(viewport.handleCloseKey(close, target: window))
        window.key = true
        XCTAssertFalse(window.main)
        XCTAssertTrue(viewport.handleCloseKey(close, target: window))
        XCTAssertTrue(viewport.handleCloseKey(try key(window, repeated: true), target: window))
        XCTAssertEqual(window.closeRequests, 1)
        XCTAssertTrue(window.contentView === viewport)
    }

    func testCloseLeavesTextInputSheetsOtherWindowsAndOtherShortcutsAlone() throws {
        let window = EditorFocusWindow.make()
        let other = EditorFocusWindow.make()
        defer { window.close(); other.close() }
        let viewport = EditorViewport(frame: .zero)
        window.contentView = viewport
        window.key = true
        XCTAssertFalse(viewport.handleCloseKey(try key(other), target: other))
        for flags: NSEvent.ModifierFlags in [[], [.command, .option], [.command, .shift], [.command, .control]] {
            XCTAssertFalse(viewport.handleCloseKey(try key(window, flags), target: window))
        }
        XCTAssertFalse(viewport.handleCloseKey(try key(window, text: "c"), target: window))
        window.simulatedSheet = other
        XCTAssertFalse(viewport.handleCloseKey(try key(window), target: window))
        window.simulatedSheet = nil
        let field = NSTextView(frame: .zero)
        viewport.addSubview(field)
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertFalse(viewport.handleCloseKey(try key(window), target: window))
        XCTAssertEqual(window.closeRequests, 0)
    }
}

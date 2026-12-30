import AppKit
import SwiftUI
import XCTest
@testable import KitPetch

/// Drive the same action dispatcher as the menu and hot keys. App startup,
/// global hot keys, system pasteboard and screen capture are never invoked.
@MainActor
final class InterfaceEntryTests: XCTestCase, SilentRecordingFixtures {
    private final class Display: NSScreen {
        override var frame: CGRect { CGRect(x: -1440, y: -120, width: 1440, height: 900) }
        override var visibleFrame: CGRect { frame.insetBy(dx: 0, dy: 32) }
    }

    private func session() throws -> (AppController, WorkflowBoard) {
        _ = NSApplication.shared
        try XCTSkipUnless(NSScreen.screens.isEmpty, "Synthetic panels use the isolated AppKit test session.")
        let suite = "KitPetch.UIFixture." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        var prefs = Preferences()
        prefs.completeOnboarding(history: true)
        prefs.showPreview = false
        prefs.pasteDestination = .clipboard
        prefs.save(defaults)
        let history = HistoryStore(directory: directory, days: 30)
        let board = WorkflowBoard()
        let clipboard = ClipboardService(board: board, foreground: { nil }, destination: { nil })
        let controller = AppController(defaults: defaults, store: history, clipboard: clipboard,
                                       panels: ImagePanels(availableScreens: { [] }))
        controller.onToast = { _ in }
        return (controller, board)
    }

    private func settle(_ window: NSWindow) async throws {
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(160))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func find<T: NSView>(_ type: T.Type, in root: NSView) -> T? {
        if let view = root as? T { return view }
        for child in root.subviews {
            if let view = find(type, in: child) { return view }
        }
        return nil
    }

    private func click(_ window: NSWindow, at point: CGPoint) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            window.sendEvent(event)
        }
    }

    func testPaletteAndHintStayOutOfImmediateDelayedAndStreamingCaptures() throws {
        let panels = ImagePanels(availableScreens: { [] })
        let visibility = CaptureVisibility(panels: panels, showDesktopIcons: true,
                                           assistantWindows: [2], paletteWindows: [5, 6])
        for pass in [visibility, visibility.forDelayedAcquisition()] {
            let still = CaptureWindowExceptions(previews: pass.controlWindows, desktop: nil, keptAppWindows: nil)
            let stream = CaptureWindowExceptions(previews: pass.controlWindows, desktop: nil, keptAppWindows: [2, 5, 6, 9])
            for id: CGWindowID in [2, 5, 6] {
                XCTAssertThrowsError(try pass.checkWindow(id))
                XCTAssertTrue(still.contains(id, ownWindow: true))
                XCTAssertFalse(stream.contains(id, ownWindow: true))
            }
            // A user-visible editor remains eligible in both filter modes.
            XCTAssertFalse(still.contains(9, ownWindow: true))
            XCTAssertTrue(stream.contains(9, ownWindow: true))
        }
    }

    func testSwitchingAndCancellingRealPanelsLeavesHistoryAndFavoritesIntact() async throws {
        let (controller, board) = try session()
        let display = Display()
        defer { controller.closeHistory(animated: false); controller.capturePalette.close() }
        for i in 1...15 {
            XCTAssertNotNil(controller.store.add(.text("DEMO-\(i)"), source: "Fixture"))
        }
        let first = try XCTUnwrap(controller.store.records.first)
        let favorite = try XCTUnwrap(controller.store.saveTemplate(first.id, name: "Saved"))
        let original = controller.store.records
        for _ in 0..<2 {
            controller.handle(.history, on: display)
            let panel = try XCTUnwrap(controller.panel)
            controller.historyMotion.settle(panel)
            try await settle(panel)
            XCTAssertTrue(controller.historyMotion.host(in: panel) is NSHostingView<HistoryPanelView>)
            XCTAssertTrue(display.visibleFrame.contains(panel.frame))
            controller.handle(.allInOne, on: display)
            XCTAssertNil(controller.panel)
            XCTAssertFalse(panel.isVisible)
            XCTAssertNil(panel.contentView)
            XCTAssertTrue(controller.capturePalette.isVisible)
            let strip = try XCTUnwrap(NSApp.windows.first {
                $0.isVisible && $0.title == ShortcutAction.allInOne.title
            })
            XCTAssertEqual(strip.frame, PaletteLayout(in: display.visibleFrame).frame)
            XCTAssertTrue(strip.styleMask.contains(.nonactivatingPanel))
            let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: [], timestamp: 0, windowNumber: strip.windowNumber,
                context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                isARepeat: false, keyCode: 53))
            strip.sendEvent(escape)
            XCTAssertFalse(controller.capturePalette.isVisible)
            XCTAssertFalse(strip.isVisible)
            XCTAssertFalse(controller.isCapturing)
            XCTAssertEqual(controller.store.records, original)
            XCTAssertEqual(controller.store.templateName(favorite), "Saved")
            XCTAssertEqual(board.changeCount, 0)
        }
    }

    func testHistoryPlaysInOriginalPanelAcrossRefreshAndStopsOnClose() async throws {
        let (controller, board) = try session()
        defer { controller.closeHistory(animated: false) }
        let movie = try await mp4Fixture()
        let entry = try XCTUnwrap(controller.store.addRecording(at: movie.url))
        let original = controller.store.records
        let display = Display()
        controller.handle(.history, on: display)
        let panel = try XCTUnwrap(controller.panel)
        controller.historyMotion.settle(panel)
        try await settle(panel)
        let host = try XCTUnwrap(controller.historyMotion.host(in: panel) as? NSHostingView<HistoryPanelView>)
        let layout = HistoryPanelLayout(size: host.bounds.size, header: HistoryPanelView.headerHeight)
        let play = CGPoint(x: HistoryPanelLayout.inset + layout.list.width + HistoryPanelLayout.spacing + 44,
                           y: 92)
        let session = host.rootView.playback
        XCTAssertNil(session.current)
        try click(panel, at: play)
        try await settle(panel)
        XCTAssertEqual(session.current?.id, entry.id)
        if movie.hasPoster { XCTAssertTrue(session.playing) }
        XCTAssertNil(controller.quickLook)
        XCTAssertTrue(panel.childWindows?.isEmpty ?? true)
        XCTAssertTrue(controller.panel === panel && panel.isVisible)

        // Preferences and OCR callbacks can update the live SwiftUI root.
        controller.refreshPanel()
        try await settle(panel)
        XCTAssertTrue(host.rootView.playback === session)
        XCTAssertEqual(session.current?.id, entry.id)
        XCTAssertNil(controller.quickLook)
        controller.closeHistory(animated: true)
        XCTAssertNil(session.current)
        XCTAssertNil(session.video)
        XCTAssertFalse(session.playing)

        // A delayed load or a disappearing card from the previous panel
        // must not become visible on an immediate reopen.
        controller.handle(.history, on: display)
        let reopened = try XCTUnwrap(controller.panel)
        controller.historyMotion.settle(reopened)
        try await settle(reopened)
        XCTAssertFalse(controller.historyPlayback === session)
        XCTAssertNil(controller.historyPlayback.current)
        try click(reopened, at: play)
        controller.closeHistory(animated: false)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(controller.historyPlayback.current)
        XCTAssertNil(controller.historyPlayback.video)
        XCTAssertNil(controller.quickLook)
        XCTAssertNil(controller.panel)
        XCTAssertEqual(controller.store.records, original)
        XCTAssertEqual(board.changeCount, 0)
    }

    func testHistoryEditorButtonAndMaskedCopyUseOriginalRecordOnly() async throws {
        let (controller, board) = try session()
        defer { controller.closeHistory(animated: false); controller.editor?.close() }
        let other = try XCTUnwrap(controller.store.add(.text("Keep this row"), source: "Fixture"))
        let original = try XCTUnwrap(DesignFixture.note().outputPNG())
        let imageID = try XCTUnwrap(controller.store.add(.image(original), source: "Fixture"))
        let initial = try XCTUnwrap(controller.store.record(imageID))
        controller.handle(.history, on: Display())
        let history = try XCTUnwrap(controller.panel)
        controller.historyMotion.settle(history)
        try await settle(history)
        let hosted = try XCTUnwrap(controller.historyMotion.host(in: history) as? NSHostingView<HistoryPanelView>)
        let layout = HistoryPanelLayout(size: hosted.bounds.size, header: HistoryPanelView.headerHeight)
        let button = CGPoint(x: HistoryPanelLayout.inset + layout.list.width + HistoryPanelLayout.spacing + 28,
                             y: HistoryPanelLayout.inset + 27)
        try click(history, at: button)
        try await settle(history)
        XCTAssertNil(controller.panel)
        let editor = try XCTUnwrap(controller.editor)
        XCTAssertEqual(controller.editorRecord, imageID)
        let host = try XCTUnwrap(editor.contentView)
        try await settle(editor)
        let originalHeight = try XCTUnwrap(find(EditorViewport.self, in: host)).bounds.height

        // The fourth button in the image editor header opens background controls.
        try click(editor, at: CGPoint(x: 235, y: host.bounds.height - 32))
        try await settle(editor)
        let viewport = try XCTUnwrap(find(EditorViewport.self, in: host))
        XCTAssertLessThan(viewport.bounds.height, originalHeight - 65)
        let stage = try XCTUnwrap(find(EditorSurface.self, in: host)?.stage)
        stage.document.put(EditorMark(kind: .solid, a: CGPoint(x: 54, y: 291),
                                      b: CGPoint(x: 392, y: 370), ink: .black, weight: 1))
        stage.document.setBackground(ShotBackground(style: .gradient(3), padding: 28,
                                                   cornerRadius: 12, shadow: 16, ratio: 4 / 3, alignment: 7))
        try await settle(editor)
        XCTAssertTrue(controller.editorDirty)
        XCTAssertEqual(controller.store.content(imageID), .image(original))
        XCTAssertEqual(board.changeCount, 0)
        let origin = stage.document.layout.content.origin
        // Copy Only must leave both the editor and original record intact.
        try click(editor, at: CGPoint(x: host.bounds.width - 238, y: host.bounds.height - 32))
        try await settle(editor)
        let draftPNG = try XCTUnwrap(board.pasteboardItems?.first?.data(forType: .png))
        XCTAssertTrue(controller.editor === editor)
        XCTAssertEqual(controller.store.content(imageID), .image(original))
        // Done commits exactly the same masked pixels, replacing one revision.
        try click(editor, at: CGPoint(x: host.bounds.width - 56, y: host.bounds.height - 32))
        try await settle(editor)
        let png = try XCTUnwrap(board.pasteboardItems?.first?.data(forType: .png))
        XCTAssertEqual(png, draftPNG)
        XCTAssertEqual(controller.store.content(imageID), .image(png))
        let decoded = try XCTUnwrap(NSBitmapImageRep(data: png))
        for y in stride(from: 292, through: 368, by: 4) {
            for x in stride(from: 55, through: 390, by: 3) {
                let color = try XCTUnwrap(decoded.colorAt(x: Int(origin.x) + x,
                    y: decoded.pixelsHigh - 1 - Int(origin.y) - y)?.usingColorSpace(.deviceRGB))
                XCTAssertEqual(color.alphaComponent, 1)
                XCTAssertLessThan(color.redComponent + color.greenComponent + color.blueComponent, 0.01)
            }
        }
        XCTAssertFalse(controller.store.isCurrentAndAccessible(initial))
        XCTAssertEqual(controller.store.content(other), .text("Keep this row"))
        XCTAssertEqual(controller.store.records.count, 2)
        XCTAssertNil(controller.editor)
    }
}

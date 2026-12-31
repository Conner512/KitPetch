import AppKit
import XCTest
@testable import KitPetch

/// Real editors and close delegates with a local NSAlert presenter. Route events within this
/// process, with generated clips, isolated history and a private test board.
@MainActor
final class PreviewCloseTests: XCTestCase, PreviewFixtures, SilentRecordingFixtures {
    private final class Display: NSScreen {
        // Put the synthetic preview under the offscreen cursor for hover tools.
        override var frame: CGRect {
            let p = NSEvent.mouseLocation
            return CGRect(x: p.x - 150, y: p.y - 93, width: 300, height: 800)
        }
        override var visibleFrame: CGRect { frame }
        override var backingScaleFactor: CGFloat { 2 }
        override var deviceDescription: [NSDeviceDescriptionKey: Any] { [:] }
    }

    private func session(history: Bool, panel: Bool = false) throws -> (AppController, WorkflowBoard) {
        _ = NSApplication.shared
        try XCTSkipUnless(NSScreen.screens.isEmpty, "Run in the offscreen test session only")
        return try owner(history: history, screens: panel ? [Display()] : [])
    }

    private func record(_ app: AppController, _ format: RecordingFormat = .gif,
                        excluded: Bool = false) async throws -> RecordingDraft {
        let clip = try await fixture(sandbox(), format: format)
        let source = try RecordingScratch(format: format, base: sandbox())
        try FileManager.default.copyItem(at: clip.url, to: source.url)
        let draft = app.presentRecording(source, on: nil, elapsed: 2, excluded: excluded)
        await draft.waitForPreparation()
        XCTAssertEqual(draft.info.phase, .ready)
        return draft
    }

    private func settle(_ window: NSWindow) async throws {
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(135))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView?) -> T? {
        if let result = view as? T { return result }
        for child in view?.subviews ?? [] {
            if let result = find(type, in: child) { return result }
        }
        return nil
    }

    private func click(_ window: NSWindow, x: CGFloat, y: CGFloat) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            window.sendEvent(event)
        }
    }

    private func commandW(_ window: NSWindow) throws {
        let menu = NSMenu(title: "窗口")
        let item = menu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        item.target = window
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "w", charactersIgnoringModifiers: "w", isARepeat: false, keyCode: 13))
        XCTAssertTrue(menu.performKeyEquivalent(with: event))
    }

    private func snapshot(_ window: NSWindow, _ name: String) throws {
        guard let dir = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"],
              let host = window.contentView else { return }
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
    }

    private func shortcut(_ window: NSWindow, _ text: String, _ code: UInt16) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        XCTAssertTrue(window.performKeyEquivalent(with: event))
    }

    // NSAlert.runModal requires WindowServer. Inspect the actual buttons
    // and supply only their modal response, leaving close logic intact.
    private func close(_ app: AppController, expect button: String? = nil, _ action: () throws -> Void,
                       file: StaticString = #filePath, line: UInt = #line) rethrows {
        var seen = 0
        let old = app.presentEditAlert
        defer { app.presentEditAlert = old }
        app.presentEditAlert = { alert in
            seen += 1
            XCTAssertEqual(alert.buttons.map(\.title), ["放弃修改", "取消"], file: file, line: line)
            XCTAssertTrue(alert.buttons.first?.hasDestructiveAction == true, file: file, line: line)
            XCTAssertEqual(alert.buttons.last?.keyEquivalent, "\r", file: file, line: line)
            return button == "放弃修改" ? .alertFirstButtonReturn : .alertSecondButtonReturn
        }
        try action()
        XCTAssertEqual(seen, button == nil ? 0 : 1, file: file, line: line)
    }

    func testHoverCloseButtonsAndRecordingEditFromFloatingPanel() async throws {
        let (app, board) = try session(history: true, panel: true)
        defer { app.panels.closeAllPreviews() }
        func visibleCard() throws -> NSWindow {
            try XCTUnwrap(NSApp.windows.first { $0.isVisible && String(describing: type(of: $0)) == "FloatingImagePanel" })
        }
        let id = ShotReference(id: nil)
        app.presentShot(DesignFixture.note(), reference: id, outcome: .init(copyStatus: nil), on: nil)
        let shot = try visibleCard()
        try await settle(shot)
        try close(app) { try click(shot, x: 186, y: 126) }
        XCTAssertTrue(app.panels.previewIDs.isEmpty)
        let draft = try await record(app)
        let records = app.store.records
        let movie = try visibleCard()
        try await settle(movie)
        try snapshot(movie, "CloseHover")
        try click(movie, x: 113, y: 28)
        let editor = try XCTUnwrap(draft.editor)
        try await settle(editor)
        try close(app) { try commandW(editor) }
        XCTAssertNil(draft.editor)
        try await settle(movie)
        try close(app) { try click(movie, x: 186, y: 126) }
        XCTAssertTrue(app.panels.previewIDs.isEmpty)
        XCTAssertEqual(app.store.records, records)
        XCTAssertEqual(board.changeCount, 0)
    }

    func testPrivateTrimDoneThenCloseFromFloatingCard() async throws {
        let (app, board) = try session(history: false, panel: true)
        defer { app.panels.closeAllPreviews() }
        let draft = try await record(app)
        let raw = try XCTUnwrap(draft.recordingClipboard.dragSource?.url)
        let bytes = try Data(contentsOf: raw)
        let panel = try XCTUnwrap(NSApp.windows.first {
            $0.isVisible && String(describing: type(of: $0)) == "FloatingImagePanel"
        })
        try await settle(panel)
        try click(panel, x: 113, y: 28)
        let window = try XCTUnwrap(draft.editor)
        try await settle(window)
        let frame = try XCTUnwrap(window.contentView).bounds
        try shortcut(window, "\u{f703}", 124)
        try shortcut(window, "i", 34)
        try await settle(window)
        try close(app) { try click(window, x: frame.width - 45, y: frame.height - 25) }
        XCTAssertNil(draft.editor)
        await draft.waitForPreparation()
        try await settle(panel)
        XCTAssertTrue(draft.hasUnsavedEdits)
        try close(app, expect: "取消") { try click(panel, x: 186, y: 126) }
        XCTAssertEqual(app.panels.previewIDs, [draft.reference.sessionID])
        XCTAssertTrue(draft.hasUnsavedEdits)
        close(app, expect: "放弃修改") { panel.cancelOperation(nil) }
        XCTAssertTrue(app.panels.previewIDs.isEmpty)
        XCTAssertTrue(app.store.records.isEmpty)
        XCTAssertEqual(try Data(contentsOf: raw), bytes)
        XCTAssertEqual(board.changeCount, 0)
    }

    func testShotMenuNativeCloseCancelDiscardAndImmediateUndo() async throws {
        let (app, board) = try session(history: false)
        defer { app.editor?.close(); app.panels.closeAllPreviews() }
        let id = ShotReference(id: nil)
        app.presentShot(DesignFixture.note(), reference: id, outcome: .init(copyStatus: nil), on: nil)
        func open() async throws -> NSWindow {
            let menu = try XCTUnwrap(app.panels.screenshotMenu(for: id.sessionID))
            menu.performActionForItem(at: menu.indexOfItem(withTitle: "编辑截图"))
            let window = try XCTUnwrap(app.editor)
            try await settle(window)
            return window
        }
        let first = try await open()
        XCTAssertFalse(app.editorDirty)
        close(app) { first.performClose(nil) }
        XCTAssertNil(app.editor)
        let second = try await open()
        let stage = try XCTUnwrap(find(EditorSurface.self, in: second.contentView)?.stage)
        let mark = EditorMark(kind: .rect, a: CGPoint(x: 20, y: 20), b: CGPoint(x: 80, y: 80), ink: .red, weight: 2)
        stage.document.put(mark)
        XCTAssertTrue(app.editorDirty)
        try close(app, expect: "取消") { try commandW(second) }
        XCTAssertTrue(app.editor === second)
        XCTAssertEqual(stage.document.state.marks, [mark])
        stage.document.undo()
        close(app) { second.performClose(nil) }
        XCTAssertNil(app.editor)
        let third = try await open()
        let doc = try XCTUnwrap(find(EditorSurface.self, in: third.contentView)?.stage)
        doc.document.put(mark)
        close(app, expect: "放弃修改") { third.standardWindowButton(.closeButton)?.performClick(nil) }
        XCTAssertNil(app.editor)
        XCTAssertFalse(app.editorDirty)
        XCTAssertTrue(app.store.records.isEmpty)
        XCTAssertEqual(board.changeCount, 0)
        XCTAssertEqual(app.panels.previewIDs, [id.sessionID])
    }

    func testMoviePreviewBrowseThenCloseKeepsHistoryAndSource() async throws {
        let (app, board) = try session(history: true)
        let draft = try await record(app, .mov)
        let id = draft.reference.sessionID
        let records = app.store.records
        let url = try XCTUnwrap(records.first.flatMap(app.store.managedRecordingURL))
        let original = try Data(contentsOf: url)
        app.panels.togglePlayback(id)
        app.panels.togglePlayback(id)
        XCTAssertFalse(draft.hasUnsavedEdits)
        close(app) { app.panels.dismissPreview(id, all: false) }
        XCTAssertTrue(app.panels.previewIDs.isEmpty)
        XCTAssertEqual(app.store.records, records)
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(board.changeCount, 0)
    }

    func testRecordingTrimCancelEscapeAndDiscardThroughEditor() async throws {
        let (app, board) = try session(history: true)
        defer { app.panels.closeAllPreviews() }
        let draft = try await record(app)
        let original = app.store.records
        draft.edit()
        let window = try XCTUnwrap(draft.editor)
        try await settle(window)
        let frame = try XCTUnwrap(window.contentView).bounds
        // The playhead and crop-mode switch do not edit source pixels.
        try click(window, x: 144, y: frame.height - 25)
        try await settle(window)
        try click(window, x: 144, y: frame.height - 25)
        try await settle(window)
        try shortcut(window, "\u{f703}", 124)
        XCTAssertFalse(draft.editorHasChanges)
        try shortcut(window, "i", 34)
        XCTAssertTrue(draft.editorHasChanges)
        try close(app, expect: "取消") { try shortcut(window, "\u{1b}", 53) }
        XCTAssertTrue(draft.editor === window)
        XCTAssertTrue(draft.editorHasChanges)
        try await settle(window)
        try snapshot(window, "CloseTrim")
        // The cancel button must use the same close gate as Esc and Cmd-W.
        try close(app, expect: "放弃修改") { try click(window, x: frame.width - 238, y: frame.height - 25) }
        XCTAssertNil(draft.editor)
        XCTAssertFalse(draft.hasUnsavedEdits)
        XCTAssertEqual(draft.selection, 0...2)
        XCTAssertEqual(original, app.store.records)
        XCTAssertEqual(board.changeCount, 0)
    }
    func testRecordingResizeCancelThenRestoreAndCommandW() async throws {
        let (app, _) = try session(history: true)
        defer { app.panels.closeAllPreviews() }
        let draft = try await record(app)
        draft.edit()
        let window = try XCTUnwrap(draft.editor)
        window.setContentSize(CGSize(width: 660, height: 430))
        try await settle(window)
        let bounds = try XCTUnwrap(window.contentView).bounds
        try click(window, x: 144, y: bounds.height - 25)
        try await settle(window)
        XCTAssertFalse(draft.editorHasChanges)
        XCTAssertEqual(bounds.size, CGSize(width: 660, height: 430))
        try click(window, x: 168, y: 158)
        try await settle(window)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.selectAll(nil)
        editor.insertText("48", replacementRange: editor.selectedRange())
        window.makeFirstResponder(nil)
        try await settle(window)
        try snapshot(window, "CloseCrop")
        XCTAssertTrue(draft.editorHasChanges)
        try close(app, expect: "取消") { try commandW(window) }
        XCTAssertTrue(draft.editor === window)
        guard draft.editor != nil else { return }
        try await settle(window)
        try click(window, x: bounds.midX + 126, y: 158)
        try await settle(window)
        XCTAssertFalse(draft.editorHasChanges)
        try close(app) { try commandW(window) }
        XCTAssertNil(draft.editor)
    }

    func testCloseWhilePreparingFinishesInitialHistoryAdmission() async throws {
        let (app, board) = try session(history: true)
        let clip = try await fixture(sandbox(), format: .gif)
        let source = try RecordingScratch(format: .gif, base: sandbox())
        try FileManager.default.copyItem(at: clip.url, to: source.url)
        let original = try Data(contentsOf: source.url)
        let draft = app.presentRecording(source, on: nil, elapsed: 2)
        draft.edit()
        close(app) { app.panels.dismissPreview(draft.reference.sessionID, all: false) }
        XCTAssertTrue(app.panels.previewIDs.isEmpty)
        await draft.waitForPreparation()
        for _ in 0..<20 where app.pendingRecordingUpdates > 0 { await Task.yield() }
        XCTAssertEqual(app.pendingRecordingUpdates, 0)
        XCTAssertNil(draft.editor)
        let stored = try XCTUnwrap(app.store.records.first.flatMap(app.store.managedRecordingURL))
        XCTAssertEqual(try Data(contentsOf: stored), original)
        XCTAssertEqual(board.changeCount, 0)
    }

    func testCloseDuringAppliedCutWaitsForExactHistoryRevision() async throws {
        let (app, board) = try session(history: true)
        defer { app.panels.closeAllPreviews() }
        let draft = try await record(app)
        let firstID = try XCTUnwrap(app.store.records.first?.id)
        draft.commit(0.5...1.5)
        XCTAssertFalse(draft.recordingClipboard.currentInHistory)
        app.presentEditAlert = { _ in XCTFail("Saving to history should not prompt"); return .alertSecondButtonReturn }
        let expiring = ShotReference(id: nil)
        app.presentShot(DesignFixture.note(), reference: expiring, outcome: .init(copyStatus: nil), on: nil)
        app.panels.dismissPreview(draft.reference.sessionID, all: true)
        app.panels.closePreview(matching: expiring)
        let later = ShotReference(id: nil)
        app.presentShot(DesignFixture.note(), reference: later, outcome: .init(copyStatus: nil), on: nil)
        await draft.waitForPreparation()
        for _ in 0..<20 where app.panels.previewIDs.count > 1 { await Task.yield() }
        XCTAssertEqual(app.panels.previewIDs, [later.sessionID])
        XCTAssertEqual(app.store.records.map(\.id), [firstID])
        let url = try XCTUnwrap(app.store.records.first.flatMap(app.store.managedRecordingURL))
        let cut = try await RecordingClip.load(url: url, format: .gif)
        XCTAssertEqual(cut.duration, 1, accuracy: 0.01)
        XCTAssertEqual(board.changeCount, 0)
    }

    func testAppliedHistoryEditsReopenCleanAndCloseWithoutRemovingRecord() async throws {
        let (app, _) = try session(history: true)
        let draft = try await record(app)
        draft.commit(0.5...1.5)
        await draft.waitForPreparation()
        XCTAssertTrue(draft.recordingClipboard.currentInHistory)
        XCTAssertFalse(draft.hasUnsavedEdits)
        let records = app.store.records
        let url = try XCTUnwrap(records.first.flatMap(app.store.managedRecordingURL))
        let before = try Data(contentsOf: url)
        draft.edit()
        let editor = try XCTUnwrap(draft.editor)
        try await settle(editor)
        XCTAssertFalse(draft.editorHasChanges)
        close(app) { editor.performClose(nil) }
        close(app) { app.panels.dismissPreview(draft.reference.sessionID, all: false) }
        XCTAssertTrue(app.panels.previewIDs.isEmpty)
        XCTAssertEqual(app.store.records, records)
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    func testPrivateCropResizeFailedThenSuccessfulSave() async throws {
        let (app, board) = try session(history: false)
        defer { app.panels.closeAllPreviews() }
        let draft = try await record(app)
        let id = draft.reference.sessionID
        let source = try XCTUnwrap(draft.recordingClipboard.dragSource?.url)
        let original = try Data(contentsOf: source)
        let size = try XCTUnwrap(draft.frameEdit?.sourceSize)
        let edit = RecordingFrameEdit(sourceSize: size, crop: CGRect(x: 8, y: 8, width: 64, height: 48),
                                      outputSize: CGSize(width: 32, height: 24))
        draft.commit(0...2, frameEdit: edit)
        await draft.waitForPreparation()
        XCTAssertTrue(draft.hasUnsavedEdits)
        close(app, expect: "取消") { app.panels.dismissPreview(id, all: false) }
        XCTAssertEqual(app.panels.previewIDs, [id])
        let folder = try sandbox()
        let occupied = folder.appendingPathComponent("existing.gif")
        try original.write(to: occupied)
        do {
            try await draft.export(to: occupied)
            XCTFail("Must not overwrite an existing file")
        } catch { XCTAssertTrue(draft.hasUnsavedEdits) }
        XCTAssertEqual(try Data(contentsOf: occupied), original)
        XCTAssertEqual(try Data(contentsOf: source), original)
        let saved = folder.appendingPathComponent("edited.gif")
        try await draft.export(to: saved)
        XCTAssertFalse(draft.hasUnsavedEdits)
        close(app) { app.panels.dismissPreview(id, all: false) }
        XCTAssertTrue(app.panels.previewIDs.isEmpty)
        let output = try await RecordingClip.load(url: saved, format: .gif)
        XCTAssertEqual(output.size, edit.outputSize)
        XCTAssertTrue(app.store.records.isEmpty)
        XCTAssertEqual(board.changeCount, 0)
    }

    func testStackDoesNotLeakStateAndPreservesOnlyPrivateOriginal() async throws {
        let (app, board) = try session(history: true)
        defer { app.panels.closeAllPreviews() }
        let draft = try await record(app, excluded: true)
        let original = try XCTUnwrap(draft.recordingClipboard.dragSource?.url)
        let before = try Data(contentsOf: original)
        draft.commit(0.5...1.5)
        await draft.waitForPreparation()
        XCTAssertTrue(draft.hasUnsavedEdits)
        let clean = try await record(app)
        let cleanID = clean.reference.sessionID
        let ids = app.panels.previewIDs, records = app.store.records
        close(app, expect: "取消") { app.panels.dismissPreview(cleanID, all: false, stack: true) }
        XCTAssertEqual(app.panels.previewIDs, ids)
        close(app) { app.panels.dismissPreview(cleanID, all: false) }
        XCTAssertEqual(app.panels.previewIDs, [draft.reference.sessionID])
        XCTAssertTrue(draft.hasUnsavedEdits)
        let still = ShotReference(id: nil)
        app.presentShot(DesignFixture.note(), reference: still, outcome: .init(copyStatus: nil), on: nil)
        close(app, expect: "放弃修改") { app.panels.dismissPreview(still.sessionID, all: true) }
        XCTAssertTrue(app.panels.previewIDs.isEmpty)
        XCTAssertEqual(app.store.records, records)
        XCTAssertEqual(try Data(contentsOf: original), before)
        XCTAssertEqual(board.changeCount, 0)
    }

    func testUneditedExcludedOriginalStaysPrivateUntilSessionCleanup() async throws {
        let (app, board) = try session(history: true)
        defer { app.panels.closeAllPreviews() }
        let draft = try await record(app, .mov, excluded: true)
        let raw = try XCTUnwrap(draft.recordingClipboard.dragSource?.url)
        let bytes = try Data(contentsOf: raw)
        close(app) { app.panels.dismissPreview(draft.reference.sessionID, all: false) }
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertTrue(app.panels.previewIDs.isEmpty)
        XCTAssertEqual(try Data(contentsOf: raw), bytes)
        XCTAssertTrue(app.store.records.isEmpty)
        XCTAssertTrue(app.panels.recent.choices(for: app).isEmpty)
        XCTAssertEqual(board.changeCount, 0)
        app.panels.closeAllPreviews()
        XCTAssertFalse(FileManager.default.fileExists(atPath: raw.path))
    }

    func testCloseAllProtectsOpenRecordingEditorUnderCleanScreenshot() async throws {
        let (app, _) = try session(history: true)
        defer { app.panels.closeAllPreviews() }
        let draft = try await record(app)
        let records = app.store.records
        draft.edit()
        let window = try XCTUnwrap(draft.editor)
        try await settle(window)
        try shortcut(window, "\u{f703}", 124)
        try shortcut(window, "i", 34)
        let still = ShotReference(id: nil)
        app.presentShot(DesignFixture.note(), reference: still, outcome: .init(copyStatus: nil), on: nil)
        close(app, expect: "取消") { app.panels.dismissPreview(still.sessionID, all: true) }
        XCTAssertTrue(draft.editor === window)
        XCTAssertTrue(draft.editorHasChanges)
        XCTAssertEqual(app.panels.previewIDs, [still.sessionID, draft.reference.sessionID])
        close(app, expect: "放弃修改") { app.panels.dismissPreview(still.sessionID, all: true) }
        XCTAssertNil(draft.editor)
        XCTAssertTrue(app.panels.previewIDs.isEmpty)
        XCTAssertEqual(app.store.records, records)
    }

    func testReturnToOriginalTrimAndSizeIsCleanWithoutHistory() async throws {
        let (app, _) = try session(history: false)
        defer { app.panels.closeAllPreviews() }
        let draft = try await record(app)
        let original = try XCTUnwrap(draft.frameEdit)
        let size = RecordingFrameEdit(sourceSize: original.sourceSize, outputSize: CGSize(width: 48, height: 32))
        draft.commit(0...2, frameEdit: size)
        XCTAssertTrue(draft.hasUnsavedEdits)
        draft.commit(0.5...1.5, frameEdit: original)
        XCTAssertTrue(draft.hasUnsavedEdits)
        draft.commit(0...2)
        XCTAssertFalse(draft.hasUnsavedEdits)
        close(app) { app.panels.dismissPreview(draft.reference.sessionID, all: false) }
        XCTAssertTrue(app.panels.previewIDs.isEmpty)
    }
}

import AppKit
import XCTest
@testable import KitPetch

@MainActor
final class CaptureEditorPreservationTests: XCTestCase, SilentRecordingFixtures {
    private func editing(limit: Int = 1) throws -> (AppController, WorkflowBoard, UUID) {
        let suite = "KitPetch.EditorCapture." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        var prefs = Preferences()
        prefs.completeOnboarding(history: true)
        prefs.autoCopy = true
        prefs.autoSave = false
        prefs.comparison.enabled = false
        prefs.save(defaults)
        let store = HistoryStore(directory: try sandbox(), days: 1, recordLimit: limit)
        let board = WorkflowBoard()
        let clipboard = ClipboardService(board: board, foreground: { nil }, destination: { nil })
        let app = AppController(defaults: defaults, store: store, clipboard: clipboard,
                                panels: ImagePanels(availableScreens: { [] }))
        app.onToast = { _ in }
        let png = try XCTUnwrap(DesignFixture.note().outputPNG())
        let id = try XCTUnwrap(store.add(.image(png), source: "KitPetch"))
        app.editorReference = ShotReference(id: id)
        app.editorDirty = true
        return (app, board, id)
    }

    func testFullHistoryStillCopiesAndPreviewsNewShotWithoutEvictingUnfinishedEdit() async throws {
        let (app, board, id) = try editing()
        defer { app.panels.closeAllPreviews() }
        let next = DesignFixture.schedule()
        let png = try XCTUnwrap(next.outputPNG())
        let before = app.store.records
        app.receive(next, on: nil, restriction: nil)
        XCTAssertEqual(board.pasteboardItems?.first?.data(forType: .png), png)
        XCTAssertEqual(app.store.records, before)
        let preview = try XCTUnwrap(app.panels.previewIDs.first)
        let drag = try XCTUnwrap(app.panels.beginDrag(for: preview))
        let file = try XCTUnwrap(drag.attachment?.url)
        XCTAssertEqual(try Data(contentsOf: file), png)
        drag.finish([])

        app.editorDirty = false
        app.receive(next, on: nil, restriction: nil)
        XCTAssertFalse(app.store.accessible(id))
        XCTAssertEqual(app.store.records.count, 1)
    }

    func testProtectionAllowsHistoryWithSpaceAndDoesNotPreventDeletion() async throws {
        let (app, _, id) = try editing(limit: 2)
        defer { app.panels.closeAllPreviews() }
        app.receive(DesignFixture.schedule(), on: nil, restriction: nil)
        XCTAssertEqual(app.store.records.count, 2)
        XCTAssertTrue(app.store.accessible(id))
        app.store.delete(id)
        XCTAssertFalse(app.store.accessible(id))
        XCTAssertNil(app.protectedEditorRecord)
    }

    func testFullHistoryKeepsRecordingDraggableAndExportableDuringUnfinishedEdit() async throws {
        let (app, _, _) = try editing()
        defer { app.panels.closeAllPreviews() }
        let before = app.store.records
        let clip = try await fixture(sandbox(), format: .gif)
        let source = try RecordingScratch(format: .gif, base: sandbox())
        try FileManager.default.copyItem(at: clip.url, to: source.url)
        let draft = app.presentRecording(source, on: nil, elapsed: 2)
        await draft.waitForPreparation()
        XCTAssertEqual(draft.info.phase, .ready)
        XCTAssertFalse(draft.recordingClipboard.hasHistory)
        XCTAssertEqual(draft.dragAttachment()?.url, source.url)
        XCTAssertEqual(app.store.records, before)

        let destination = try sandbox().appendingPathComponent("Export.gif")
        try await draft.export(to: destination)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(app.store.records, before)
    }
}

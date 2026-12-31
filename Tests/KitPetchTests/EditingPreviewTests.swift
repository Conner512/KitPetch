import AppKit
import XCTest
@testable import KitPetch

final class EditingPreviewTests: XCTestCase {
    @MainActor private func add(_ panels: ImagePanels, _ ref: ShotReference,
                                record: ClipRecord? = nil, pending: Bool = false, seconds: Int = 0,
                                slot: ImagePanels.EditSlot? = nil) {
        panels.preview(DesignFixture.note(), on: nil, outcome: .init(copyStatus: pending ? nil : .recorded),
                       seconds: seconds, reference: ref, record: record, replacing: slot,
                       drag: { nil }, action: { _ in false })
    }

    @MainActor func testDimmedCardBringsBackOnlyItsOwnEditorWithoutExportingOrRetiring() {
        let panels = ImagePanels(availableScreens: { [] })
        let ref = ShotReference(id: nil), other = ShotReference(id: nil)
        panels.preview(DesignFixture.note(), on: nil, outcome: .init(copyStatus: nil),
                       seconds: 0, reference: ref, record: nil, drag: {
            XCTFail("The original may not be dragged while editing")
            return nil
        }, action: { _ in
            XCTFail("Restoring must not reload the source or invoke a preview action")
            return false
        })
        add(panels, other)
        var restores = 0
        XCTAssertTrue(panels.beginEditing(ref) { record in
            XCTAssertNil(record)
            restores += 1
        })
        panels.restoreEditingPreview(other.sessionID)
        panels.suspendForCapture()
        panels.restoreEditingPreview(ref.sessionID)
        panels.finishCapture()
        XCTAssertEqual(restores, 0)
        panels.restoreEditingPreview(ref.sessionID)
        panels.restoreEditingPreview(ref.sessionID)
        XCTAssertEqual(restores, 2)
        XCTAssertTrue(panels.hasPendingPreview)
        XCTAssertEqual(panels.editingPreviewID, ref.sessionID)
        XCTAssertEqual(panels.previewIDs, [other.sessionID, ref.sessionID])
        panels.endEditing(ref)
        panels.restoreEditingPreview(ref.sessionID)
        XCTAssertEqual(restores, 2)
    }

    @MainActor func testLateFocusCannotRaiseAnotherEditorOrReviveDismissedCard() {
        let panels = ImagePanels(availableScreens: { [] })
        let old = ShotReference(id: nil), active = ShotReference(id: nil)
        add(panels, old)
        add(panels, active)
        var restored = [UUID]()
        panels.beginEditing(old) { _ in restored.append(old.sessionID) }
        panels.beginEditing(active) { _ in restored.append(active.sessionID) }
        panels.restoreEditingPreview(old.sessionID)
        panels.restoreEditingPreview(active.sessionID)
        panels.closeAllPreviews()
        panels.restoreEditingPreview(active.sessionID)
        XCTAssertEqual(restored, [active.sessionID])
        XCTAssertTrue(panels.previewIDs.isEmpty)
    }

    @MainActor func testRestoringOffscreenEditorPreservesDocumentAndUnsavedState() async throws {
        _ = NSApplication.shared
        // This exercises the real editor's focus path. Never raise a window
        // over the user's desktop when testing on a Mac with a display.
        try XCTSkipUnless(NSScreen.screens.isEmpty, "有真实显示器时跳过，避免测试窗口干扰当前桌面。")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = HistoryStore(directory: directory, days: 30)
        let controller = AppController(defaults: defaults, store: store)
        controller.prefs.autoCopy = false
        controller.prefs.autoSave = false
        controller.prefs.showPreview = true
        let image = DesignFixture.note()
        let original = ShotReference(id: nil)
        controller.panels.preview(image, on: nil, outcome: .init(copyStatus: nil), seconds: 0,
                                  reference: original, record: nil,
                                  drag: { XCTFail(); return nil },
                                  action: { _ in XCTFail(); return false })
        XCTAssertTrue(controller.edit(image, reference: original, needsOutput: true))
        let window = try XCTUnwrap(controller.editor)
        let host = try XCTUnwrap(window.contentView)
        window.orderOut(nil)
        XCTAssertFalse(controller.editorDirty)
        XCTAssertTrue(controller.editorNeedsOutput)
        XCTAssertFalse(controller.readyForUpdateRestart)
        controller.panels.restoreEditingPreview(original.sessionID)
        XCTAssertTrue(controller.editor === window)
        XCTAssertTrue(window.contentView === host)
        XCTAssertFalse(controller.editorDirty)
        XCTAssertEqual(controller.panels.editingPreviewID, original.sessionID)
        XCTAssertTrue(store.records.isEmpty)
        XCTAssertEqual(window.level, .normal)
        window.performClose(nil)
        XCTAssertFalse(controller.editorNeedsOutput)
        XCTAssertNil(controller.panels.editingPreviewID)
    }

    @MainActor func testEditingRetainsPendingCardAndCancellingRestoresIt() {
        let panels = ImagePanels(availableScreens: { [] })
        let ref = ShotReference(id: nil)
        let other = ShotReference(id: nil)
        add(panels, ref, pending: true)
        panels.beginEditing(ref)
        add(panels, other)
        panels.suspendForCapture()
        panels.finishCapture()
        XCTAssertEqual(panels.previewIDs, [other.sessionID, ref.sessionID])
        XCTAssertEqual(panels.editingPreviewID, ref.sessionID)
        panels.dismissPreview(other.sessionID, all: false)
        XCTAssertEqual(panels.previewIDs, [ref.sessionID])
        panels.endEditing(ref)
        XCTAssertNil(panels.editingPreviewID)
        XCTAssertEqual(panels.previewIDs, [ref.sessionID])
        XCTAssertTrue(panels.hasPendingPreview)
    }

    @MainActor func testSuccessReplacesMiddleSlotWithoutDuplicatingOrReorderingSiblings() throws {
        let panels = ImagePanels(availableScreens: { [] })
        let oldest = ShotReference(id: nil), ref = ShotReference(id: nil), newest = ShotReference(id: nil)
        add(panels, oldest)
        add(panels, ref, pending: true)
        panels.beginEditing(ref)
        add(panels, newest)
        let slot = try XCTUnwrap(panels.previewSlot(matching: ref))
        panels.closePreview(matching: ref)
        panels.endEditing(ref)
        var completed = ref
        completed.recordID = UUID()
        add(panels, completed, slot: slot)
        XCTAssertEqual(panels.previewIDs, [newest.sessionID, completed.sessionID, oldest.sessionID])
        XCTAssertFalse(panels.hasPendingPreview)
        XCTAssertNil(panels.editingPreviewID)
    }

    @MainActor func testHistoryCanFindMatchingCardAndDeletedRecordDoesNotComeBack() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HistoryStore(directory: directory, days: 30)
        let png = try XCTUnwrap(DesignFixture.note().outputPNG())
        let id = try XCTUnwrap(store.add(.image(png), source: "Preview Test"))
        let capture = ShotReference(id: id), history = ShotReference(id: id)
        let panels = ImagePanels(availableScreens: { [] })
        let original = try XCTUnwrap(store.records.first)
        add(panels, capture, record: original)
        var restored: [ClipRecord?] = []
        panels.beginEditing(history) { restored.append($0) }
        panels.restoreEditingPreview(history.sessionID)
        XCTAssertTrue(restored.isEmpty)
        panels.restoreEditingPreview(capture.sessionID)
        XCTAssertEqual(restored, [original])
        XCTAssertEqual(panels.editingPreviewID, capture.sessionID)
        XCTAssertNotNil(panels.previewSlot(matching: history))
        store.clear()
        panels.removeInvalidPreviews(store.isCurrentAndAccessible)
        panels.restoreEditingPreview(capture.sessionID)
        XCTAssertEqual(restored, [original])
        panels.endEditing(history)
        XCTAssertTrue(panels.previewIDs.isEmpty)
        XCTAssertNil(panels.editingPreviewID)
    }

    @MainActor func testCloseAllDuringEditDoesNotRestoreDiscardedCardsOnCancel() {
        let panels = ImagePanels(availableScreens: { [] })
        let ref = ShotReference(id: nil), other = ShotReference(id: nil)
        add(panels, ref)
        add(panels, other)
        panels.beginEditing(ref)
        panels.dismissPreview(other.sessionID, all: true)
        panels.endEditing(ref)
        XCTAssertTrue(panels.previewIDs.isEmpty)
        XCTAssertNil(panels.editingPreviewID)
    }

    @MainActor func testExpiredSiblingDuringSaveDoesNotDisplaceEditedResult() throws {
        let panels = ImagePanels(availableScreens: { [] })
        let back = ShotReference(id: nil), oldest = ShotReference(id: nil)
        let ref = ShotReference(id: nil), next = ShotReference(id: nil), last = ShotReference(id: nil)
        for item in [oldest, back, ref, next] { add(panels, item) }
        panels.beginEditing(ref)
        let slot = try XCTUnwrap(panels.previewSlot(matching: ref))
        panels.dismissPreview(back.sessionID, all: false)
        add(panels, last)
        panels.closePreview(matching: ref)
        add(panels, ref, slot: slot)
        XCTAssertEqual(panels.previewIDs, [last.sessionID, next.sessionID, ref.sessionID, oldest.sessionID])
    }

    @MainActor func testSwitchingEditorsIgnoresLateCloseOfPreviousEditor() {
        let panels = ImagePanels(availableScreens: { [] })
        let first = ShotReference(id: nil), second = ShotReference(id: nil)
        add(panels, first)
        add(panels, second)
        XCTAssertTrue(panels.beginEditing(first))
        XCTAssertTrue(panels.beginEditing(second))
        panels.endEditing(first)
        XCTAssertEqual(panels.editingPreviewID, second.sessionID)
        panels.endEditing(second)
        XCTAssertNil(panels.editingPreviewID)
        XCTAssertEqual(panels.previewIDs, [second.sessionID, first.sessionID])
    }

    @MainActor func testEditorPausesOnlyItsOwnTimerUntilItCloses() async throws {
        let panels = ImagePanels(availableScreens: { [] })
        let ref = ShotReference(id: nil), sibling = ShotReference(id: nil)
        add(panels, ref, seconds: 1)
        add(panels, sibling, seconds: 1)
        panels.beginEditing(ref)
        panels.changeDuration(to: 1)
        try await Task.sleep(for: .milliseconds(1230))
        XCTAssertEqual(panels.previewIDs, [ref.sessionID])
        XCTAssertEqual(panels.editingPreviewID, ref.sessionID)
        panels.endEditing(ref)
        try await Task.sleep(for: .milliseconds(1240))
        XCTAssertTrue(panels.previewIDs.isEmpty)
    }
}

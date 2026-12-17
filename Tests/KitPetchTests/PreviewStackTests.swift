import AppKit
import XCTest
@testable import KitPetch

final class PreviewStackTests: XCTestCase {
    func testStackKeepsNewestSlotsAndCapsRenderedOverflowEdges() {
        for left in [true, false] {
            for height in [CGFloat(506), 560] {
                let screen = CGRect(x: -1440, y: 960, width: 1440, height: height)
                let slots = CapturePreviewLayout.placements(count: 800, in: screen, onLeft: left)
                XCTAssertEqual(slots.map(\.depth), [0,0,0,1,2,3])
                XCTAssertEqual(slots.map(\.stackCount), [0,0,798,0,0,0])
                XCTAssertTrue(slots.allSatisfy { screen.contains($0.frame) && $0.frame.size == CGSize(width: 210, height: 150) })
                XCTAssertEqual(slots.first?.frame, CapturePreviewLayout.frame(in: screen, onLeft: left))
                XCTAssertEqual(slots[1].frame.minY - slots[0].frame.maxY, 10)
                XCTAssertEqual(slots[2].frame.minY - slots[1].frame.maxY, 10)
                XCTAssertTrue(slots[2].frame != slots[3].frame)
                XCTAssertTrue(CapturePreviewLayout.placements(count: 3, in: screen, onLeft: left)
                    .allSatisfy { $0.depth == 0 && $0.stackCount == 0 })
            }
        }
        XCTAssertEqual(CapturePreviewLayout.placements(count: 0, in: .zero, onLeft: true), [])
    }

    @MainActor @discardableResult
    private func insert(_ panels: ImagePanels, _ ref: ShotReference = ShotReference(id: nil),
                        record: ClipRecord? = nil, pending: Bool = false, seconds: Int = 0) -> ShotReference {
        panels.preview(DesignFixture.note(), on: nil, outcome: .init(copyStatus: pending ? nil : .recorded),
                       seconds: seconds, reference: ref, record: record, drag: { NSItemProvider() },
                       action: { _ in false })
        return ref
    }

    @MainActor func testCycleOneStackThenCloseOneAndCloseAll() {
        let panels = ImagePanels(availableScreens: { [] })
        let ids = (0..<5).map { _ in insert(panels, pending: true).sessionID }
        XCTAssertEqual(panels.previewIDs, ids.reversed())
        panels.cycleStack(from: ids[2])
        XCTAssertEqual(panels.previewIDs, [ids[4],ids[3],ids[1],ids[0],ids[2]])
        panels.dismissPreview(ids[1], all: false)
        XCTAssertEqual(panels.previewIDs, [ids[4],ids[3],ids[0],ids[2]])
        panels.dismissPreview(ids[3], all: true)
        XCTAssertTrue(panels.previewIDs.isEmpty)
        XCTAssertFalse(panels.hasPendingPreview)
    }

    @MainActor func testEditedResultDoesNotReplaceOtherCaptures() {
        let panels = ImagePanels(availableScreens: { [] })
        let older = insert(panels, pending: true)
        let recent = insert(panels)
        panels.closePreview(matching: older)
        XCTAssertEqual(panels.previewIDs, [recent.sessionID])
        let newest = insert(panels)
        insert(panels, older)
        insert(panels, older)
        XCTAssertEqual(panels.previewIDs, [older.sessionID, newest.sessionID, recent.sessionID])
    }

    @MainActor func testClearInvalidatesHistoryButRetainsIndependentPendingImage() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let store = HistoryStore(directory: path, days: 30)
        let png = try XCTUnwrap(DesignFixture.note().outputPNG())
        let id = try XCTUnwrap(store.add(.image(png), source: "Stack"))
        let panels = ImagePanels(availableScreens: { [] })
        let pending = insert(panels, pending: true)
        insert(panels, ShotReference(id: id), record: try XCTUnwrap(store.records.first))
        panels.removeInvalidPreviews(store.isCurrentAndAccessible)
        XCTAssertEqual(panels.previewIDs.count, 2)
        store.clear()
        panels.removeInvalidPreviews(store.isCurrentAndAccessible)
        XCTAssertEqual(panels.previewIDs, [pending.sessionID])
        XCTAssertTrue(panels.hasPendingPreview)
    }

    @MainActor func testCapturePausesTimersAndOnlyCompletedImageExpires() async throws {
        let panels = ImagePanels(availableScreens: { [] })
        let pending = insert(panels, pending: true, seconds: 1)
        let copied = insert(panels, seconds: 1)
        panels.suspendForCapture()
        try await Task.sleep(for: .milliseconds(1120))
        XCTAssertEqual(panels.previewIDs, [copied.sessionID, pending.sessionID])
        panels.finishCapture()
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertEqual(panels.previewIDs, [pending.sessionID])
    }
}

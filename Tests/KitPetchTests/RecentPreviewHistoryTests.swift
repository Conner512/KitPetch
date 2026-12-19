import AppKit
import XCTest
@testable import KitPetch

@MainActor
final class RecentPreviewHistoryTests: XCTestCase, PreviewFixtures, SilentRecordingFixtures {
    private func png(_ value: Int) throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 32, bitsPerPixel: 32))
        try XCTUnwrap(bitmap.bitmapData).initialize(repeating: UInt8(value), count: 8 * 32)
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    func testRecentSevenDaysIncludeMoreThanTwentyAndExactMidnightAcrossLaunch() throws {
        let directory = try sandbox()
        let (app, _) = try owner(history: true)
        let firstDay = RecentPreviewHistory.firstDay()
        var time = firstDay.addingTimeInterval(-1)
        let writer = HistoryStore(directory: directory, days: 30, now: { time })
        let recent = app.panels.recent
        let earlier = try XCTUnwrap(writer.add(.image(try png(1)), source: "KitPetch"))
        for index in 0..<26 {
            time = firstDay.addingTimeInterval(TimeInterval(index))
            _ = try XCTUnwrap(writer.add(.image(try png(index + 2)), source: "KitPetch"))
        }
        app.store = HistoryStore(directory: directory, days: 30)
        let first = recent.allChoices(for: app)
        XCTAssertEqual(first.count, 26)
        XCTAssertEqual(first.last?.reference.capturedAt, firstDay)
        XCTAssertEqual(first.map(\.reference.capturedAt), first.map(\.reference.capturedAt).sorted(by: >))
        XCTAssertEqual(first.map(\.id), recent.allChoices(for: app).map(\.id))
        XCTAssertEqual(recent.choices(for: app).map(\.id), Array(first.prefix(5)).map(\.id))
        XCTAssertFalse(first.contains { $0.record?.id == earlier })
        for item in first.prefix(7) { app.store.delete(try XCTUnwrap(item.record?.id)) }
        app.validateOpenRecords()
        let backfilled = recent.allChoices(for: app)
        XCTAssertEqual(backfilled.count, 20)
        XCTAssertEqual(backfilled.last?.record?.id, earlier)
    }

    func testSessionCanSelectBeyondTwentyAndRestoresOnlyChosenItems() async throws {
        let (app, board) = try owner(history: true)
        defer { app.panels.closeAllPreviews() }
        let recent = app.panels.recent
        for index in 0..<25 {
            let data = try png(index + 1)
            let id = try XCTUnwrap(app.store.add(.image(data), source: "KitPetch"))
            let date = Date().addingTimeInterval(-TimeInterval(index))
            recent.remember(ShotReference(id: id, capturedAt: date), record: app.store.record(id))
        }
        let snapshot = recent.allChoices(for: app)
        XCTAssertEqual(snapshot.count, 25)
        guard snapshot.count == 25 else { return }
        let chosen = [snapshot[5], snapshot[18], snapshot[24]]
        let records = app.store.records
        let generation = board.changeCount
        await recent.restore(chosen, in: app)
        await recent.restore(chosen, in: app)
        XCTAssertEqual(app.panels.previewIDs, chosen.map(\.reference.sessionID))
        XCTAssertEqual(recent.allChoices(for: app).count, 22)
        XCTAssertEqual(records, app.store.records)
        XCTAssertEqual(board.changeCount, generation)
    }

    func testReopenImportsOnlyOwnedCapturesAndRechecksEditsAndFiles() async throws {
        let directory = try sandbox()
        let (app, board) = try owner(history: true)
        defer { app.panels.closeAllPreviews() }
        let writer = HistoryStore(directory: directory, days: 30)
        let screenshot = try XCTUnwrap(writer.add(.image(try png(10)), source: "KitPetch"))
        _ = try XCTUnwrap(writer.add(.image(try png(11)), source: "其他截图软件"))
        _ = try XCTUnwrap(writer.add(.text("文本"), source: "KitPetch"))
        let movie = try await fixture(sandbox(), format: .gif)
        let managed = try XCTUnwrap(writer.addRecording(at: movie.url))
        _ = try XCTUnwrap(writer.addRecording(at: movie.url, saved: true))
        _ = try XCTUnwrap(writer.add(.files([directory.appendingPathComponent("file.mov")]), source: "KitPetch"))
        app.store = HistoryStore(directory: directory, days: 30)
        // Current-session copies without a corresponding preview are not
        // synthesized by re-scanning live clipboard rows.
        _ = try XCTUnwrap(app.store.add(.image(try png(12)), source: "KitPetch"))
        let recent = app.panels.recent
        let options = recent.allChoices(for: app)
        XCTAssertEqual(options.compactMap { $0.record?.id }, [managed.id, screenshot])
        let image = try XCTUnwrap(options.last)
        XCTAssertEqual(image.reference.capturedAt, app.store.record(screenshot)?.date)
        let records = app.store.records
        let generation = board.changeCount
        app.editorReference = ShotReference(id: screenshot)
        XCTAssertEqual(recent.allChoices(for: app).map(\.format), [.gif])
        await recent.restore([image], in: app)
        XCTAssertTrue(app.panels.previewIDs.isEmpty)
        app.editorReference = nil
        await recent.restore(options, in: app)
        XCTAssertEqual(app.panels.previewIDs, [managed.id, screenshot])
        XCTAssertTrue(recent.allChoices(for: app).isEmpty)
        app.panels.closeAllPreviews()
        XCTAssertEqual(records, app.store.records)
        XCTAssertEqual(board.changeCount, generation)
        XCTAssertTrue(app.store.replaceImage(id: screenshot, png: try png(13)))
        try Data("different file".utf8).write(to: managed.url, options: .atomic)
        app.validateOpenRecords()
        await recent.restore(options, in: app)
        XCTAssertTrue(app.panels.previewIDs.isEmpty)
        XCTAssertTrue(recent.allChoices(for: app).isEmpty)
    }

    func testDeleteOrClearCannotRepopulateStartupHistory() async throws {
        let directory = try sandbox()
        let writer = HistoryStore(directory: directory, days: 30)
        for index in 1...3 { _ = try XCTUnwrap(writer.add(.image(try png(index)), source: "KitPetch")) }
        let (app, _) = try owner(history: true)
        app.store = HistoryStore(directory: directory, days: 30)
        let recent = app.panels.recent
        let previous = recent.allChoices(for: app)
        XCTAssertEqual(previous.count, 3)
        recent.forget(try XCTUnwrap(previous.first?.reference))
        XCTAssertEqual(recent.allChoices(for: app).count, 2)
        XCTAssertTrue(app.store.clear())
        app.validateOpenRecords()
        XCTAssertTrue(app.store.startupPreviewRecords.isEmpty)
        XCTAssertTrue(recent.allChoices(for: app).isEmpty)
        await recent.restore(previous, in: app)
        XCTAssertTrue(app.panels.previewIDs.isEmpty)
    }
}

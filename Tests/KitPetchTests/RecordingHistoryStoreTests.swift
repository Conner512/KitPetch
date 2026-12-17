import Foundation
import SQLite3
import XCTest
@testable import KitPetch

final class RecordingHistoryStoreTests: XCTestCase {
    private let files = FileManager.default
    private var directory: URL!
    private var database: URL { directory.appendingPathComponent("history.sqlite") }

    override func setUpWithError() throws {
        directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try files.removeItem(at: directory)
    }

    private func file(_ name: String, count: Int = 4096) throws -> URL {
        let url = directory.appendingPathComponent(name, isDirectory: false)
        try Data(repeating: 0xA3, count: count).write(to: url)
        return url
    }

    func testRecordingOutlivesDraftAndDeduplicatesAsOneFileWithoutDroppingOwnership() throws {
        let store = HistoryStore(directory: directory, days: 30)
        let draft = try file("临时文件.mp4")
        let entry = try XCTUnwrap(store.addRecording(at: draft))
        let first = try XCTUnwrap(store.records.first)
        XCTAssertEqual(first.source, "KitPetch")
        XCTAssertTrue(first.isFile)
        XCTAssertEqual(first.id, entry.id)
        XCTAssertTrue(store.ownsRecording(first.id))
        XCTAssertNotEqual(entry.url, draft)
        XCTAssertEqual(entry.url.pathExtension, "mp4")
        XCTAssertTrue(entry.url.lastPathComponent.hasPrefix("KitPetch "))
        XCTAssertEqual(store.managedRecordingURL(for: first), entry.url)
        XCTAssertEqual(store.content(entry.id), .files([entry.url]))
        let folder = entry.url.deletingLastPathComponent()
        XCTAssertEqual(try files.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try files.attributesOfItem(atPath: entry.url.path)[.posixPermissions] as? Int, 0o600)
        try files.removeItem(at: draft)
        XCTAssertEqual(try Data(contentsOf: entry.url), Data(repeating: 0xA3, count: 4096))
        let bytes = try XCTUnwrap(FileReferences.encode([entry.url])).count + 4096
        XCTAssertEqual(store.diskUsage?.fileBytes, Int64(bytes))
        let dbSize = try XCTUnwrap(database.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        XCTAssertEqual(store.diskBytes, Int64(dbSize + 4096))
        XCTAssertEqual(store.add(.files([entry.url]), source: "Finder"), entry.id)
        XCTAssertNil(store.managedRecordingURL(for: first))
        let reopened = HistoryStore(directory: directory, days: 30)
        XCTAssertEqual(reopened.records.map(\.id), [entry.id])
        XCTAssertEqual(reopened.managedRecordingURL(for: try XCTUnwrap(reopened.records.first)), entry.url)
        XCTAssertEqual(reopened.diskUsage?.fileBytes, Int64(bytes))
        reopened.delete(entry.id)
        XCTAssertFalse(files.fileExists(atPath: entry.url.path))
        XCTAssertNil(reopened.addRecording(at: try file("other.mov"), replacing: entry.id))
    }

    func testEditAndSaveReplaceSameRecordAndNeverDeleteUserFiles() throws {
        let store = HistoryStore(directory: directory, days: 0)
        let draft = try file("Capture.mov")
        let original = try XCTUnwrap(store.addRecording(at: draft))
        let previous = try XCTUnwrap(store.records.first)
        let edited = try XCTUnwrap(store.addRecording(at: try file("Edited.mov", count: 100), replacing: original.id))
        XCTAssertEqual(original.id, edited.id)
        XCTAssertNotEqual(original.url, edited.url)
        XCTAssertNil(store.managedRecordingURL(for: previous))
        XCTAssertFalse(files.fileExists(atPath: original.url.path))
        let saved = try file("用户文件.mov")
        let reference = try XCTUnwrap(store.addRecording(at: saved, replacing: edited.id, saved: true))
        XCTAssertEqual(reference.id, original.id)
        XCTAssertEqual(reference.url, saved)
        XCTAssertEqual(store.records.count, 1)
        XCTAssertFalse(files.fileExists(atPath: edited.url.path))
        XCTAssertNil(store.managedRecordingURL(for: try XCTUnwrap(store.records.first)))
        XCTAssertFalse(store.ownsRecording(reference.id))
        XCTAssertEqual(store.content(original.id), .files([saved]))
        XCTAssertEqual(store.diskUsage?.fileBytes, Int64(try XCTUnwrap(FileReferences.encode([saved])).count))
        let other = try file("Finder.mp4")
        let finderID = try XCTUnwrap(store.add(.files([other]), source: "KitPetch"))
        XCTAssertNil(store.addRecording(at: draft, replacing: finderID))
        XCTAssertTrue(store.clear())
        for file in [draft, other, saved] { XCTAssertTrue(files.fileExists(atPath: file.path)) }
    }

    func testOlderClipsCanBePreviewedAndReplacedUntilExpiryThenPurgedOnRestart() throws {
        var time = Date(timeIntervalSince1970: 1_800_000_000)
        let store = HistoryStore(directory: directory, days: 1, now: { time })
        let draft = try file("draft.gif")
        let entry = try XCTUnwrap(store.addRecording(at: draft))
        let row = try XCTUnwrap(store.records.first)
        time.addTimeInterval(1)
        for index in 0..<5 { store.add(.text("item-\(index)"), source: "test") }
        XCTAssertEqual(store.content(row.id), .files([entry.url]))
        XCTAssertTrue(store.ownsRecording(row.id))
        XCTAssertEqual(store.managedRecordingURL(for: row), entry.url)
        let replacement = try XCTUnwrap(store.addRecording(at: draft, replacing: row.id))
        let edited = try XCTUnwrap(store.record(row.id))
        XCTAssertEqual(replacement.id, row.id)
        XCTAssertNil(store.managedRecordingURL(for: row))
        XCTAssertFalse(files.fileExists(atPath: entry.url.path))
        XCTAssertEqual(store.managedRecordingURL(for: edited), replacement.url)
        time.addTimeInterval(1)
        let recent = try XCTUnwrap(store.add(.text("newer"), source: "test"))
        time.addTimeInterval(86_399)
        XCTAssertNil(store.content(row.id))
        XCTAssertFalse(store.ownsRecording(row.id))
        XCTAssertNil(store.managedRecordingURL(for: edited))
        XCTAssertNil(store.addRecording(at: draft, replacing: row.id))
        let reopened = HistoryStore(directory: directory, days: 1, now: { time })
        XCTAssertEqual(reopened.records.map(\.id), [recent])
        XCTAssertFalse(files.fileExists(atPath: replacement.url.path))
        XCTAssertTrue(files.fileExists(atPath: draft.path))
    }

    func testByteAndCountLimitsRemoveOnlyPrivateCopiesAndRejectOversizedReplacement() throws {
        let mb = 1_024 * 1_024
        let store = HistoryStore(directory: directory, days: 0, byteLimit: 2 * mb, recordLimit: 2)
        let draft = try file("Capture.mp4", count: mb)
        let entry = try XCTUnwrap(store.addRecording(at: draft))
        XCTAssertNil(store.addRecording(at: try file("huge.mp4", count: 2 * mb), replacing: entry.id))
        XCTAssertEqual(store.content(entry.id), .files([entry.url]))
        let preview = try XCTUnwrap(store.previewStorageLimit(mb: 1))
        XCTAssertEqual(preview.removalCount, 1)
        XCTAssertTrue(files.fileExists(atPath: entry.url.path))
        XCTAssertTrue(store.applyStorageLimit(preview))
        XCTAssertFalse(files.fileExists(atPath: entry.url.path))
        let saved = try XCTUnwrap(store.addRecording(at: draft, saved: true))
        XCTAssertEqual(saved.url, draft)
        let second = try XCTUnwrap(store.addRecording(at: try file("new.gif")))
        for index in 0..<2 { store.add(.text("\(index)"), source: "test") }
        XCTAssertFalse(files.fileExists(atPath: second.url.path))
        XCTAssertTrue(files.fileExists(atPath: draft.path))
    }

    func testFailedReplacementKeepsPriorRecordingAndCleansStagingFile() throws {
        let store = HistoryStore(directory: directory, days: 0)
        let draft = try file("Capture.mov")
        let entry = try XCTUnwrap(store.addRecording(at: draft))
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TRIGGER reject_recording BEFORE INSERT ON recordings
            BEGIN SELECT RAISE(ABORT, 'test'); END;
            """, nil, nil, nil), SQLITE_OK)
        XCTAssertNil(store.addRecording(at: draft, replacing: entry.id))
        XCTAssertEqual(store.content(entry.id), .files([entry.url]))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: entry.url.deletingLastPathComponent().path),
                       [entry.url.lastPathComponent])
        XCTAssertTrue(store.clear())
        XCTAssertFalse(files.fileExists(atPath: entry.url.path))
    }

    func testSubstitutedFilesAndDirectorySymlinksAreNotPreviewedOrRemoved() throws {
        let store = HistoryStore(directory: directory, days: 0)
        let draft = try file("Capture.gif")
        let entry = try XCTUnwrap(store.addRecording(at: draft))
        let row = try XCTUnwrap(store.records.first)
        let replacement = try file("replacement.gif")
        try files.removeItem(at: entry.url)
        try files.moveItem(at: replacement, to: entry.url)
        XCTAssertNil(store.managedRecordingURL(for: row))
        XCTAssertNil(store.content(row.id))
        store.delete(row.id)
        XCTAssertTrue(files.fileExists(atPath: entry.url.path))
        let next = try XCTUnwrap(store.addRecording(at: draft))
        let folder = next.url.deletingLastPathComponent()
        let moved = directory.appendingPathComponent("Moved", isDirectory: true)
        try files.moveItem(at: folder, to: moved)
        try files.createSymbolicLink(at: folder, withDestinationURL: moved)
        XCTAssertNil(store.managedRecordingURL(for: try XCTUnwrap(store.records.first)))
        XCTAssertNil(store.content(next.id))
        XCTAssertNil(store.addRecording(at: draft))
        var cleanupWarning = false
        store.onError = { cleanupWarning = $0.contains("重试") }
        XCTAssertTrue(store.clear())
        XCTAssertTrue(cleanupWarning)
        XCTAssertTrue(files.fileExists(atPath: next.url.path))
        XCTAssertTrue(files.fileExists(atPath: draft.path))
        try files.removeItem(at: folder)
        try files.moveItem(at: moved, to: folder)
        let reopened = HistoryStore(directory: directory, days: 0)
        XCTAssertTrue(reopened.records.isEmpty)
        XCTAssertFalse(files.fileExists(atPath: next.url.path))
        XCTAssertTrue(files.fileExists(atPath: entry.url.path))
    }
}

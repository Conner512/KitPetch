import AppKit
import CryptoKit
import SQLite3
import XCTest
@testable import KitPetch

final class FileHistoryStoreTests: XCTestCase {
    private var directory: URL!
    private var folder: URL { directory.appendingPathComponent("RestrictedParent", isDirectory: true) }
    private var database: URL { directory.appendingPathComponent("history.sqlite") }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func makeFile(_ name: String, data: Data = Data([7, 8, 9])) throws -> URL {
        let url = folder.appendingPathComponent(name, isDirectory: false)
        try data.write(to: url)
        return url
    }

    func testFileAndFolderRoundTripAsOneOrderedSelectionWithNameOnlySearch() throws {
        let first = try makeFile("设备 #1%.PNG")
        let second = try makeFile("会议记录 café & specs.pdf")
        let selection = [first, second]
        let store = HistoryStore(directory: directory, days: 30)
        let id = try XCTUnwrap(store.add(.files(selection), source: "Finder"))
        let item = try XCTUnwrap(store.records.first)
        XCTAssertTrue(item.isFile)
        XCTAssertFalse(item.isText)
        XCTAssertFalse(item.isImage)
        XCTAssertEqual(store.content(id), .files(selection))
        XCTAssertNil(store.textPreview(id))
        XCTAssertNil(store.thumbnail(id))
        XCTAssertFalse(store.replaceImage(id: id, png: Data([0])))
        for query in ["设备 #1%", ".png", "会议记录", "CAFÉ", "& specs.pdf"] {
            XCTAssertTrue(store.matches(id, query: query), query)
        }
        for query in ["RestrictedParent", "file://", "Finder", "%23"] {
            XCTAssertFalse(store.matches(id, query: query), query)
        }
        let folderID = try XCTUnwrap(store.add(.files([folder]), source: "Finder"))
        XCTAssertTrue(store.matches(folderID, query: "restrictedparent"))
        XCTAssertFalse(store.matches(folderID, query: "设备"))
        let reopened = HistoryStore(directory: directory, days: 30)
        XCTAssertEqual(reopened.content(id), .files(selection))
        guard case .files(let folders)? = reopened.content(folderID) else { return XCTFail("Missing folder") }
        XCTAssertEqual(folders.map(\.path), [folder.path])
        XCTAssertEqual(reopened.records.map(\.id), [folderID, id])
    }

    func testRepeatedSelectionDeduplicatesButDifferentOrderAndTextRemainSeparate() throws {
        let first = try makeFile("A")
        let second = try makeFile("B")
        let store = HistoryStore(directory: directory, days: 30)
        let id = try XCTUnwrap(store.add(.files([first, second]), source: "First"))
        let oldRecord = try XCTUnwrap(store.records.first)
        let textID = try XCTUnwrap(store.add(.text(first.path), source: "Text"))
        let reversedID = try XCTUnwrap(store.add(.files([second, first]), source: "Second"))
        XCTAssertEqual(store.add(.files([first, second]), source: "Again"), id)
        XCTAssertEqual(store.records.map(\.id), [id, reversedID, textID])
        XCTAssertFalse(store.isCurrentAndAccessible(oldRecord))
        XCTAssertEqual(store.records.first?.source, "Again")
        XCTAssertEqual(store.content(reversedID), .files([second, first]))
        XCTAssertEqual(store.content(textID), .text(first.path))
    }

    func testVideoClassificationUsesOnlyFileNamesAndDirectoryHints() throws {
        let base = URL(fileURLWithPath: "/Volumes/Offline", isDirectory: true)
        let videos = ["MOV", "mp4", "m4V", "mKv", "AVI", "WebM", "WMV", "MPEG", "M2TS", "3gp"].map {
            base.appendingPathComponent("不存在的文件 #1.\($0)", isDirectory: false)
        }
        XCTAssertTrue(FileReferences.isVideo(videos))
        XCTAssertFalse(FileReferences.isVideo([]))
        XCTAssertFalse(FileReferences.isVideo([try XCTUnwrap(URL(string: "https://example.invalid/a.mp4"))]))
        XCTAssertFalse(FileReferences.isVideo(videos + [base.appendingPathComponent("movie.mp4", isDirectory: true)]))
        for name in ["animation.GIF", "movie.mov.txt", "movie", "audio.mp3", "photo.heic"] {
            let file = base.appendingPathComponent(name, isDirectory: false)
            XCTAssertFalse(FileReferences.isVideo([file]), name)
            XCTAssertFalse(FileReferences.isVideo(videos + [file]), name)
        }
    }

    func testRecordingEditsRefreshVideoFlagAndKeepFileSemantics() throws {
        let store = HistoryStore(directory: directory, days: 0)
        let entry = try XCTUnwrap(store.addRecording(at: try makeFile("draft.mp4")))
        let original = try XCTUnwrap(store.records.first)
        XCTAssertTrue(original.isVideo && original.isFile)
        let gif = try XCTUnwrap(store.addRecording(at: try makeFile("draft.gif"), replacing: entry.id))
        let edited = try XCTUnwrap(store.records.first)
        XCTAssertEqual(gif.id, entry.id)
        XCTAssertTrue(edited.isFile && !edited.isVideo)
        XCTAssertFalse(store.isCurrentAndAccessible(original))
        let saved = try makeFile("导出.MOV")
        XCTAssertEqual(store.addRecording(at: saved, replacing: entry.id, saved: true)?.id, entry.id)
        let reopened = HistoryStore(directory: directory, days: 0)
        XCTAssertEqual(reopened.content(entry.id), .files([saved]))
        XCTAssertTrue(try XCTUnwrap(reopened.records.first).isVideo)
        XCTAssertFalse(reopened.ownsRecording(entry.id))
    }

    func testOlderFileNamesRemainSearchableUntilExpiryEvenWithCachedResults() throws {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let first = try makeFile("UniqueName.pdf")
        let store = HistoryStore(directory: directory, days: 1, now: { now })
        let id = try XCTUnwrap(store.add(.files([first]), source: "Finder"))
        XCTAssertTrue(store.matches(id, query: "uniquename"))
        now.addTimeInterval(10)
        for n in 0..<5 { store.add(.text("New \(n)"), source: "Other") }
        XCTAssertEqual(store.content(id), .files([first]))
        XCTAssertFalse(store.matches(id, query: "RestrictedParent"))
        XCTAssertFalse(store.matches(try XCTUnwrap(store.records.first?.id), query: "uniquename"))
        XCTAssertTrue(store.matches(id, query: "uniquename"))
        now.addTimeInterval(86_390)
        XCTAssertFalse(store.matches(id, query: "uniquename"))
        XCTAssertNil(store.content(id))
        store.purge()
        XCTAssertEqual(store.records.count, 5)
        XCTAssertEqual(store.diskUsage?.fileBytes, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
    }

    func testOnlyReferenceBytesCountAgainstLimitAndCleanupLeavesOriginalAlone() throws {
        let original = Data(repeating: 0xB5, count: 2 * 1_024 * 1_024)
        let file = try makeFile("Large.dat", data: original)
        let encodedSize = try XCTUnwrap(FileReferences.encode([file])).count
        let store = HistoryStore(directory: directory, days: 0, byteLimit: encodedSize)
        let id = try XCTUnwrap(store.add(.files([file]), source: "Finder"))
        let usage = try XCTUnwrap(store.diskUsage)
        XCTAssertEqual(usage.fileBytes, Int64(encodedSize))
        XCTAssertEqual(usage.imageBytes, 0)
        XCTAssertEqual(usage.textBytes, 0)
        XCTAssertEqual(usage.overheadBytes + usage.fileBytes, usage.totalBytes)
        XCTAssertLessThan(usage.totalBytes, Int64(original.count))
        XCTAssertNotNil(store.add(.text("X"), source: "Text"))
        XCTAssertNil(store.content(id))
        XCTAssertEqual(store.diskUsage?.fileBytes, 0)
        let newID = try XCTUnwrap(store.add(.files([file]), source: "Finder"))
        store.delete(newID)
        XCTAssertNotNil(store.add(.files([file]), source: "Finder"))
        XCTAssertTrue(store.clear())
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testMalformedOrRemoteReferencesCannotTurnIntoTextOrImages() throws {
        let store = HistoryStore(directory: directory, days: 30)
        XCTAssertNil(store.add(.files([]), source: "Finder"))
        let remote = try XCTUnwrap(URL(string: "https://example.invalid/private.doc"))
        XCTAssertNil(store.add(.files([try makeFile("ok"), remote]), source: "Finder"))
        XCTAssertTrue(store.records.isEmpty)
        let id = try XCTUnwrap(store.add(.files([try makeFile("sample")]), source: "Finder"))
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "UPDATE clips SET payload = X'73616D706C65' WHERE image = 2", nil, nil, nil), SQLITE_OK)
        XCTAssertNil(store.content(id))
        XCTAssertNil(store.textPreview(id))
        XCTAssertNil(store.thumbnail(id))
        XCTAssertFalse(store.matches(id, query: "sample"))
    }

    @MainActor func testPriorSchemaAndDigestsSurviveFileWrites() throws {
        // Use the previous schema directly, independent of the new write path.
        let text = "existing text"
        let png = try XCTUnwrap(DesignFixture.note().outputPNG())
        let textID = UUID(), imageID = UUID(), videoID = UUID(), mixedID = UUID()
        let base = URL(fileURLWithPath: "/Volumes/Offline", isDirectory: true)
        let movie = base.appendingPathComponent("会议.mOv", isDirectory: false)
        let avi = base.appendingPathComponent("part2.AVI", isDirectory: false)
        let gif = base.appendingPathComponent("loop.gif", isDirectory: false)
        let video = try XCTUnwrap(FileReferences.encode([movie, avi]))
        let mixed = try XCTUnwrap(FileReferences.encode([movie, gif]))
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TABLE clips (
                seq INTEGER PRIMARY KEY, id TEXT NOT NULL UNIQUE, created REAL NOT NULL,
                source TEXT NOT NULL, image INTEGER NOT NULL, digest BLOB NOT NULL UNIQUE, payload BLOB NOT NULL
            )
            """, nil, nil, nil), SQLITE_OK)
        func hex(_ bytes: Data) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
        for (id, tag, payload) in [(textID, UInt8(0), Data(text.utf8)), (imageID, UInt8(1), png),
                                   (videoID, UInt8(2), video), (mixedID, UInt8(2), mixed)] {
            let digest = Data(SHA256.hash(data: Data([tag]) + payload))
            let sql = "INSERT INTO clips VALUES(NULL, '\(id.uuidString)', 1, 'Legacy', \(tag), X'\(hex(digest))', X'\(hex(payload))')"
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }
        defer { sqlite3_close(db) }
        let store = HistoryStore(directory: directory, days: 0)
        XCTAssertEqual(store.records.map(\.id), [mixedID, videoID, imageID, textID])
        XCTAssertEqual(store.records.filter(\.isVideo).map(\.id), [videoID])
        XCTAssertEqual(store.records.filter(HistoryFilter.video.includes).map(\.id), [mixedID, videoID])
        XCTAssertEqual(store.records.filter(HistoryFilter.file.includes).map(\.id), [mixedID])
        XCTAssertEqual(store.content(videoID), .files([movie, avi]))
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TRIGGER prevent_reclassification BEFORE UPDATE ON clips
            BEGIN SELECT RAISE(ABORT, 'unexpected reclassification'); END;
            """, nil, nil, nil), SQLITE_OK)
        let reopened = HistoryStore(directory: directory, days: 0)
        XCTAssertEqual(reopened.records, store.records)
        XCTAssertEqual(store.add(.files([movie, avi]), source: "Finder"), videoID)
        XCTAssertEqual(store.content(textID), .text(text))
        XCTAssertEqual(store.content(imageID), .image(png))
        XCTAssertNotNil(store.add(.files([try makeFile("files")]), source: "Finder"))
        XCTAssertEqual(store.add(.image(png), source: "New"), imageID)
        XCTAssertEqual(store.add(.text(text), source: "New"), textID)
        XCTAssertEqual(store.records.count, 5)
        XCTAssertTrue(store.records[0].isText && store.records[1].isImage && store.records[2].isFile)
    }
}

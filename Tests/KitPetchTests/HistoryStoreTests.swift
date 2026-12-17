import AppKit
import XCTest
@testable import KitPetch

final class HistoryStoreTests: XCTestCase {
    private var directory: URL!
    private let day = 86_400.0

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("KitPetch-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func png(_ color: NSColor) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 24, height: 16, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(color.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 24, height: 16))
        let image = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        return try XCTUnwrap(image.representation(using: .png, properties: [:]))
    }

    func testOlderTextAndImageStayReadableSearchableAndEditableAcrossRestart() throws {
        let store = HistoryStore(directory: directory, days: 7)
        let image = try png(.red)
        let oldImage = try XCTUnwrap(store.add(.image(image), source: "画布"))
        let oldText = try XCTUnwrap(store.add(.text("机架 PDU 01"), source: "测试"))
        for i in 0..<10 { store.add(.text("条目 \(i)"), source: "") }
        XCTAssertEqual(store.records.count, 12)
        XCTAssertTrue(store.records.allSatisfy { store.isCurrentAndAccessible($0) })
        XCTAssertEqual(store.content(oldImage), .image(image))
        XCTAssertNotNil(store.thumbnail(oldImage))
        let latest = try XCTUnwrap(store.add(.text("机架 PDU 02"), source: ""))
        XCTAssertEqual(store.records.first?.source, "来源未知")
        let results = store.records.filter { store.matches($0.id, query: "pdu") }
        XCTAssertEqual(results.map(\.id), [latest, oldText])
        XCTAssertEqual(store.textPreview(oldText), "机架 PDU 01")
        XCTAssertEqual(store.content(oldText), .text("机架 PDU 01"))
        store.delete(latest)
        let reloaded = HistoryStore(directory: directory, days: 7)
        XCTAssertEqual(reloaded.records, store.records)
        XCTAssertTrue(reloaded.matches(oldText, query: "PDU"))
        XCTAssertEqual(reloaded.content(oldImage), .image(image))
        XCTAssertNotNil(reloaded.thumbnail(oldImage))
        XCTAssertNil(reloaded.content(latest))
        let before = try XCTUnwrap(reloaded.record(oldImage))
        let edited = try png(.black)
        XCTAssertTrue(reloaded.replaceImage(id: oldImage, png: edited))
        XCTAssertFalse(reloaded.isCurrentAndAccessible(before))
        XCTAssertEqual(reloaded.content(oldImage), .image(edited))
        reloaded.delete(oldImage)
        XCTAssertNil(reloaded.thumbnail(oldImage))
        XCTAssertFalse(reloaded.replaceImage(id: oldImage, png: image))
        XCTAssertEqual(reloaded.records.count, 11)
    }

    func testEditorColourCopyKeepsOlderImageUntilAnActualEvictionWouldOccur() throws {
        let store = HistoryStore(directory: directory, days: 0, recordLimit: 7)
        let image = try png(.red)
        let id = try XCTUnwrap(store.add(.image(image), source: "画布"))
        for i in 0..<5 { store.add(.text("条目 \(i)"), source: "测试") }
        store.recordEditorText("#FF0000", preserving: id)
        let colour = try XCTUnwrap(store.records.first)
        XCTAssertEqual(store.content(colour.id), .text("#FF0000"))
        let before = store.records
        store.recordEditorText("#000000", preserving: id)
        XCTAssertEqual(store.records, before)
        XCTAssertEqual(store.content(id), .image(image))
        XCTAssertEqual(HistoryStore(directory: directory, days: 0).records, before)
    }

    // A11. An internal read must never refresh the retention clock.
    func testExternalDuplicateMovesOnceWhileReadKeepsOrderAndClock() throws {
        var time = Date(timeIntervalSince1970: 1_800_000_000)
        let store = HistoryStore(directory: directory, days: 7, now: { time })
        let clip = ClipContent.text("树🌲\u{0}网络\n" + String(repeating: "字", count: 1_000))
        let first = try XCTUnwrap(store.add(clip, source: "甲"))
        time.addTimeInterval(1)
        let second = try XCTUnwrap(store.add(.text("下一条"), source: "乙"))
        time.addTimeInterval(1)
        XCTAssertEqual(store.content(first), clip)
        XCTAssertEqual(store.textPreview(first)?.count, 300)
        XCTAssertEqual(store.records.map(\.id), [second, first])
        XCTAssertEqual(store.records.last?.date, time.addingTimeInterval(-2))
        XCTAssertEqual(store.add(clip, source: "丙"), first)
        XCTAssertEqual(store.records.map(\.id), [first, second])
        XCTAssertEqual(store.records.first?.source, "丙")
        XCTAssertEqual(store.records.first?.date, time)
        time.addTimeInterval(7 * day - 1)
        store.purge()
        XCTAssertEqual(store.records.map(\.id), [first])
    }

    // A05. An atomic edit must evict the old thumbnail and old payload.
    func testImageCommitReplacesOriginalAndThumbnailAcrossRestart() throws {
        let original = try png(.red)
        let covered = try png(.black)
        let store = HistoryStore(directory: directory, days: 7)
        let id = try XCTUnwrap(store.add(.image(original), source: "截图"))
        store.add(.text("之后复制"), source: "测试")
        let oldThumbnail = try XCTUnwrap(store.thumbnail(id)?.tiffRepresentation)
        XCTAssertFalse(store.replaceImage(id: id, png: Data("invalid".utf8)))
        XCTAssertEqual(store.content(id), .image(original))
        XCTAssertTrue(store.replaceImage(id: id, png: covered))
        XCTAssertEqual(store.records.count, 2)
        XCTAssertEqual(store.records.first?.id, id)
        XCTAssertEqual(store.content(id), .image(covered))
        let newThumbnail = try XCTUnwrap(store.thumbnail(id)?.tiffRepresentation)
        XCTAssertNotEqual(oldThumbnail, newThumbnail)
        let reloaded = HistoryStore(directory: directory, days: 7)
        XCTAssertEqual(reloaded.records.count, 2)
        XCTAssertEqual(reloaded.content(id), .image(covered))
        try assertAbsentOnDisk(original)
    }

    @MainActor
    func testAsyncPanelThumbnailValidatesRevisionAndAccess() async throws {
        let fixed = Date(timeIntervalSince1970: 1_800_000_000)
        let store = HistoryStore(directory: directory, days: 7, now: { fixed })
        let id = try XCTUnwrap(store.add(.image(try png(.red)), source: "测试"))
        let first = store.records.first
        let original = await store.loadThumbnail(id)
        XCTAssertNotNil(original)
        XCTAssertTrue(store.replaceImage(id: id, png: try png(.black)))
        // A fast edit can share the same timestamp and ID as the original.
        XCTAssertNotEqual(store.records.first, first)
        let replaced = await store.loadThumbnail(id)
        XCTAssertNotNil(replaced)
        XCTAssertNotEqual(original?.tiffRepresentation, replaced?.tiffRepresentation)
        for i in 0 ..< 5 { store.add(.text("测试 \(i)"), source: "测试") }
        let older = await store.loadThumbnail(id)
        XCTAssertEqual(older?.tiffRepresentation, replaced?.tiffRepresentation)
        store.clear()
        let cleared = await store.loadThumbnail(id)
        XCTAssertNil(cleared)
    }

    func testClearRemovesOlderPayloadsAndThumbnails() throws {
        let store = HistoryStore(directory: directory, days: 7)
        let original = try png(.green)
        let id = try XCTUnwrap(store.add(.image(original), source: "测试"))
        XCTAssertNotNil(store.thumbnail(id))
        let marker = "private-" + UUID().uuidString
        for i in 0..<10 { store.add(.text(marker + String(i)), source: "测试") }
        XCTAssertTrue(store.accessible(id))
        XCTAssertTrue(store.clear())
        XCTAssertTrue(store.records.isEmpty)
        XCTAssertNil(store.thumbnail(id))
        let reloaded = HistoryStore(directory: directory, days: 30)
        XCTAssertTrue(reloaded.records.isEmpty)
        try assertAbsentOnDisk(original)
        try assertAbsentOnDisk(Data(marker.utf8))
    }

    private func assertAbsentOnDisk(_ bytes: Data) throws {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for file in files {
            let data = try Data(contentsOf: file)
            XCTAssertNil(data.range(of: bytes), "Unexpected payload in \(file.lastPathComponent)")
        }
    }

    // A19–A21. Both time windows are enforced before an extension, even
    // if no cleanup timer ran while the machine was sleeping.
    func testRetentionExtensionDoesNotResurrectExpiredRecordsAtBoundary() throws {
        var time = Date(timeIntervalSince1970: 1_800_000_000)
        let store = HistoryStore(directory: directory, days: 7, now: { time })
        let old = try XCTUnwrap(store.add(.text("过期"), source: "测试"))
        time.addTimeInterval(day)
        let newer = try XCTUnwrap(store.add(.text("仍有效"), source: "测试"))
        time.addTimeInterval(6 * day)
        XCTAssertFalse(store.accessible(old))
        XCTAssertFalse(store.matches(old, query: "过期"))
        store.configure(days: 30)
        XCTAssertEqual(store.records.map(\.id), [newer])
        time.addTimeInterval(24 * day - 1)
        XCTAssertTrue(store.accessible(newer))
        time.addTimeInterval(1)
        store.purge()
        XCTAssertTrue(store.records.isEmpty)
        let recent = try XCTUnwrap(store.add(.text("仍保存"), source: "测试"))
        time.addTimeInterval(3 * day)
        store.configure(days: 2)
        XCTAssertFalse(store.accessible(recent))
        store.configure(days: 90)
        XCTAssertTrue(store.records.isEmpty)
        store.add(.text("重启前"), source: "测试")
        time.addTimeInterval(90 * day)
        let reloaded = HistoryStore(directory: directory, days: 90, now: { time })
        XCTAssertTrue(reloaded.records.isEmpty)
    }

    func testPermanentRetentionDropsAlreadyExpiredRowsAndSurvivesRelaunch() throws {
        var time = Date(timeIntervalSince1970: 1_800_000_000)
        let store = HistoryStore(directory: directory, days: 7, now: { time })
        let expired = try XCTUnwrap(store.add(.text("expired"), source: "Test"))
        time.addTimeInterval(day)
        let kept = try XCTUnwrap(store.add(.text("kept"), source: "Test"))
        time.addTimeInterval(6 * day)
        XCTAssertEqual(store.expiringCount(days: 0), 1)
        XCTAssertEqual(store.records.map(\.id), [kept, expired])
        store.configure(days: 0)
        XCTAssertEqual(store.records.map(\.id), [kept])

        time.addTimeInterval(800 * day)
        store.purge()
        XCTAssertTrue(store.matches(kept, query: "kept"))
        XCTAssertEqual(store.expiringCount(days: 0), 0)
        let recent = try XCTUnwrap(store.add(.text("recent"), source: "Test"))
        let reopened = HistoryStore(directory: directory, days: 0, now: { time })
        XCTAssertEqual(reopened.content(kept), .text("kept"))
        XCTAssertEqual(reopened.expiringCount(days: 365), 1)
        reopened.configure(days: 365)
        XCTAssertEqual(reopened.records.map(\.id), [recent])
        time.addTimeInterval(365 * day)
        reopened.purge()
        XCTAssertTrue(reopened.records.isEmpty)
    }

    func testShorteningPermanentRetentionCountsAndRemovesOnlyExpiredRows() throws {
        var time = Date(timeIntervalSince1970: 1_800_000_000)
        let store = HistoryStore(directory: directory, days: 0, now: { time })
        store.add(.text("old"), source: "Test")
        time.addTimeInterval(7 * day)
        let ids = try (1...6).map { try XCTUnwrap(store.add(.text("new \($0)"), source: "Test")) }
        XCTAssertEqual(store.expiringCount(days: 7), 1)
        XCTAssertEqual(store.records.count, 7)
        store.configure(days: 7)
        XCTAssertEqual(store.records.count, 6)
        XCTAssertTrue(ids.allSatisfy { store.accessible($0) })
        store.configure(days: 0)
        XCTAssertEqual(store.records.map(\.id), Array(ids.reversed()))
        XCTAssertTrue(store.accessible(ids[0]))
    }

    func testInvalidFiniteDurationsAreBoundedBetweenOneAnd365Days() throws {
        for (days, effectiveDays) in [(Int.min, 1), (-1, 1), (366, 365), (Int.max, 365)] {
            var time = Date(timeIntervalSince1970: 1_800_000_000)
            let store = HistoryStore(directory: directory, days: days, now: { time })
            let id = try XCTUnwrap(store.add(.text("sample"), source: "Test"))
            time.addTimeInterval(Double(effectiveDays) * day - 1)
            XCTAssertTrue(store.accessible(id))
            time.addTimeInterval(1)
            XCTAssertFalse(store.accessible(id))
            store.purge()
            XCTAssertTrue(store.records.isEmpty)
        }
    }

    func testDiskBytesTracksSQLiteFileIncludingItsEmptyIndex() throws {
        let file = directory.appendingPathComponent("history.sqlite")
        func actualSize() throws -> Int64 {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            return Int64(try handle.seekToEnd())
        }
        let store = HistoryStore(directory: directory, days: 0)
        let emptySize = try XCTUnwrap(store.diskBytes)
        XCTAssertEqual(emptySize, try actualSize())
        XCTAssertGreaterThan(emptySize, 0)
        XCTAssertNotNil(store.add(.text(String(repeating: "a", count: 256 * 1_024)), source: "Test"))
        let fullSize = try XCTUnwrap(store.diskBytes)
        XCTAssertEqual(fullSize, try actualSize())
        XCTAssertGreaterThan(fullSize, emptySize)
        XCTAssertTrue(store.clear())
        let clearedSize = try XCTUnwrap(store.diskBytes)
        XCTAssertEqual(clearedSize, try actualSize())
        XCTAssertLessThan(clearedSize, fullSize)
    }

    func testStorageBoundEvictsOldestAndRejectsOversizedWithoutDeletingHistory() throws {
        let store = HistoryStore(directory: directory, days: 0, byteLimit: 10, recordLimit: 3)
        var errors = 0
        store.onError = { _ in errors += 1 }
        let ids = try ["A", "B", "C", "D"].map { try XCTUnwrap(store.add(.text($0), source: "测试")) }
        XCTAssertEqual(store.records.map(\.id), [ids[3], ids[2], ids[1]])
        let big = try XCTUnwrap(store.add(.text("123456789"), source: "测试"))
        XCTAssertEqual(store.records.map(\.id), [big, ids[3]])
        XCTAssertNil(store.add(.text("12345678901"), source: "测试"))
        XCTAssertEqual(errors, 1)
        XCTAssertEqual(store.records.map(\.id), [big, ids[3]])
    }

    func testBrokenStorageFailsClosedAndReportsTheProblem() throws {
        let file = directory.appendingPathComponent("history.sqlite")
        let marker = Data("Not an SQLite file".utf8)
        try marker.write(to: file)
        let store = HistoryStore(directory: directory, days: 30)
        XCTAssertNil(store.diskBytes)
        XCTAssertEqual(store.expiringCount(days: 0), 0)
        var errors: [String] = []
        store.onError = { errors.append($0) }
        XCTAssertEqual(errors.count, 1)
        XCTAssertFalse(store.clear())
        XCTAssertNil(store.add(.text("sample-marker"), source: "Test"))
        XCTAssertFalse(errors.joined().contains("sample-marker"))
        XCTAssertEqual(try Data(contentsOf: file), marker)
    }
}

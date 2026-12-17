import AppKit
import SQLite3
import SwiftUI
import XCTest
@testable import KitPetch

final class StorageLimitTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        "KitPetch-storage-" + UUID().uuidString, isDirectory: true)
    private let mb = 1_024 * 1_024

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    private func text(_ char: String, _ count: Int) -> ClipContent {
        .text(String(repeating: char, count: count))
    }

    @MainActor func testInlineLimitFitsUsageHeaderAndShowsExactCapacity() {
        _ = NSApplication.shared
        for (mb, title) in [(512, "上限 512 MB"), (5120, "上限 5 GB"), (5121, "上限 5121 MB")] {
            XCTAssertEqual(StorageInput.limitTitle(mb), title)
            let button = StorageLimitButton(current: mb) { _ in XCTFail("Layout cannot change the limit") }
            let size = NSHostingView(rootView: button).fittingSize
            XCTAssertGreaterThanOrEqual(size.height, 22)
            XCTAssertLessThan(size.height, SettingsStyle.rowHeight)
            XCTAssertLessThanOrEqual(size.width, SettingsStyle.pickerWidth)
        }
    }

    func testValidatesLimitsWithoutOverflowOrChangingLegacyDefault() throws {
        XCTAssertEqual(HistoryStore.defaultLimitMB, 512)
        XCTAssertEqual(HistoryStore.bytes(forMB: 512), HistoryStore.defaultByteLimit)
        XCTAssertEqual(HistoryStore.defaultByteLimit, 512 * mb)
        let largest = Int.max / mb
        XCTAssertEqual(HistoryStore.bytes(forMB: largest), largest * mb)
        let store = HistoryStore(directory: directory, days: 7)
        for invalid in [Int.min, -1, 0, largest + 1, Int.max] {
            XCTAssertNil(HistoryStore.bytes(forMB: invalid))
            XCTAssertNil(store.previewStorageLimit(mb: invalid))
        }
        XCTAssertNotNil(store.add(text("a", mb + 1), source: "Test"))
    }

    func testPreviewIncludesOlderRowsAndExactlyFittingContentSurvivesRestart() throws {
        let store = HistoryStore(directory: directory, days: 7)
        let first = try XCTUnwrap(store.add(.text("older"), source: "Test"))
        for i in 0..<5 { XCTAssertNotNil(store.add(.text(String(i)), source: "Test")) }
        XCTAssertNotNil(store.add(text("z", mb - 5), source: "Test"))
        let before = store.records
        XCTAssertEqual(store.content(first), .text("older"))
        let plan = try XCTUnwrap(store.previewStorageLimit(mb: 1))
        XCTAssertEqual(plan.removalCount, 1)
        XCTAssertEqual(store.records, before)
        XCTAssertTrue(store.applyStorageLimit(plan))
        XCTAssertNil(store.content(first))
        XCTAssertEqual(store.records, Array(before.dropLast()))
        XCTAssertEqual(store.diskUsage?.textBytes, Int64(mb))
        XCTAssertGreaterThan(try XCTUnwrap(store.diskUsage).totalBytes, Int64(mb))
        XCTAssertEqual(store.content(before[5].id), .text("0"))
        let reopened = HistoryStore(directory: directory, days: 0,
                                    byteLimit: try XCTUnwrap(HistoryStore.bytes(forMB: plan.mb)))
        XCTAssertEqual(reopened.records, store.records)
        XCTAssertTrue(reopened.accessible(before[5].id))
        XCTAssertNotNil(reopened.add(.text("a"), source: "Test"))
        XCTAssertNil(reopened.content(before[5].id))
        XCTAssertEqual(reopened.diskUsage?.textBytes, Int64(mb))
        XCTAssertEqual(reopened.records.count, 6)
    }

    func testOverLimitImageDoesNotEvictOlderRowsOrOverwriteEditedImage() throws {
        let store = HistoryStore(directory: directory, days: 0)
        let small = try png(side: 8)
        let large = try png(side: 720)
        XCTAssertGreaterThan(large.count, mb)
        let first = try XCTUnwrap(store.add(.image(small), source: "Test"))
        let second = try XCTUnwrap(store.add(.image(large), source: "Test"))
        let plan = try XCTUnwrap(store.previewStorageLimit(mb: 1))
        XCTAssertEqual(plan.removalCount, 1)
        XCTAssertNotNil(store.thumbnail(second))
        XCTAssertTrue(store.applyStorageLimit(plan))
        XCTAssertNil(store.thumbnail(second))
        XCTAssertEqual(store.records.map(\.id), [first])
        XCTAssertNil(store.add(.image(large), source: "Test"))
        XCTAssertFalse(store.replaceImage(id: first, png: large))
        XCTAssertEqual(store.content(first), .image(small))
        let larger = try XCTUnwrap(store.previewStorageLimit(mb: 8))
        XCTAssertEqual(larger.removalCount, 0)
        XCTAssertTrue(store.applyStorageLimit(larger))
        XCTAssertTrue(store.replaceImage(id: first, png: large))
        XCTAssertEqual(store.diskUsage?.imageBytes, Int64(large.count))
    }

    func testExpiredRowsCountOnceAndLateExpiryRequiresNewConfirmation() throws {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = HistoryStore(directory: directory, days: 1, now: { now })
        XCTAssertNotNil(store.add(text("a", mb + 1), source: "Test"))
        now.addTimeInterval(3_600)
        XCTAssertNotNil(store.add(text("b", mb / 2), source: "Test"))
        now.addTimeInterval(3_600)
        let keep = try XCTUnwrap(store.add(text("c", mb / 2), source: "Test"))
        now.addTimeInterval(22 * 3_600)
        let original = store.records
        let plan = try XCTUnwrap(store.previewStorageLimit(mb: 1))
        XCTAssertEqual(plan.removalCount, 1)
        now.addTimeInterval(3_600)
        XCTAssertFalse(store.applyStorageLimit(plan))
        XCTAssertEqual(store.records, original)
        let updated = try XCTUnwrap(store.previewStorageLimit(mb: 1))
        XCTAssertEqual(updated.removalCount, 2)
        XCTAssertTrue(store.applyStorageLimit(updated))
        XCTAssertEqual(store.records.map(\.id), [keep])
    }

    func testSameCountDifferentVictimsAndUnrelatedStoresCannotReuseConfirmation() throws {
        let store = HistoryStore(directory: directory, days: 0)
        let first = try XCTUnwrap(store.add(text("a", mb), source: "Test"))
        let second = try XCTUnwrap(store.add(text("b", mb), source: "Test"))
        let plan = try XCTUnwrap(store.previewStorageLimit(mb: 1))
        XCTAssertEqual(plan.removalCount, 1)
        let writer = HistoryStore(directory: directory, days: 0)
        XCTAssertFalse(writer.applyStorageLimit(plan))
        XCTAssertEqual(writer.add(text("a", mb), source: "Test"), first)
        // The main store's index has not been refreshed, so it must check
        // the actual rows inside the write transaction.
        XCTAssertFalse(store.applyStorageLimit(plan))
        XCTAssertEqual(HistoryStore(directory: directory, days: 0).records.map(\.id), [first, second])
        let fresh = try XCTUnwrap(store.previewStorageLimit(mb: 1))
        XCTAssertEqual(fresh.removalCount, 1)
        XCTAssertTrue(store.applyStorageLimit(fresh))
        XCTAssertEqual(store.records.map(\.id), [first])
    }

    func testFailedTransactionDoesNotLowerLimitOrCommitAnyDeletion() throws {
        let store = HistoryStore(directory: directory, days: 0)
        XCTAssertNotNil(store.add(text("a", mb), source: "Test"))
        XCTAssertNotNil(store.add(text("b", mb), source: "Test"))
        let plan = try XCTUnwrap(store.previewStorageLimit(mb: 1))
        let before = store.records
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(directory.appendingPathComponent("history.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TRIGGER reject_delete BEFORE DELETE ON clips
            BEGIN SELECT RAISE(ABORT, 'test'); END
            """, nil, nil, nil), SQLITE_OK)
        XCTAssertFalse(store.applyStorageLimit(plan))
        XCTAssertEqual(store.records, before)
        XCTAssertEqual(sqlite3_exec(db, "DROP TRIGGER reject_delete", nil, nil, nil), SQLITE_OK)
        XCTAssertNotNil(store.add(text("c", mb + 1), source: "Test"))
        XCTAssertEqual(store.records.count, 3)
    }

    private func png(side: Int) throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let buffer = try XCTUnwrap(bitmap.bitmapData)
        var seed: UInt32 = 42
        for i in 0..<(bitmap.bytesPerRow * side) {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            buffer[i] = UInt8(seed >> 24)
        }
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }
}

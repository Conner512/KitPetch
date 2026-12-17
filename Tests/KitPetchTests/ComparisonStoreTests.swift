import Foundation
import XCTest
@testable import KitPetch

final class ComparisonStoreTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var cache: URL { root.appendingPathComponent("Comparisons") }
    private let then = Date(timeIntervalSince1970: 1_800_000_000)
    private let original = Data(repeating: 73, count: 4_096)
    private let thumbnail = Data(repeating: 25, count: 48)
    private let index = Data(repeating: 66, count: 64)

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    private func record(_ time: TimeInterval = 0, days: Int = 0, source: String? = nil) -> ComparisonRecord {
        let date = then.addingTimeInterval(time)
        return ComparisonRecord(id: UUID(), date: date, source: source, width: 128, height: 96, scale: 2,
                                expiresAt: days == 0 ? nil : date.addingTimeInterval(Double(days) * 86_400))
    }

    private func save(_ item: ComparisonRecord, in store: ComparisonStore, limit: Int = .max) throws {
        try store.save(item, png: original, thumbnail: thumbnail, limit: limit)
    }

    private func checkSize(_ store: ComparisonStore) throws {
        let paths = try FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: [.fileSizeKey])
        let actual = try paths.reduce(0) { sum, file in
            sum + (try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        }
        XCTAssertEqual(store.bytes, actual)
        XCTAssertEqual(store.bytes, store.records.reduce(0) { $0 + $1.bytes })
    }

    func testIndependentCapturesAndUnfinishedIndexSurviveRestart() throws {
        let store = ComparisonStore(directory: cache, now: { self.then })
        let a = record(days: 1, source: "app.one"), b = record(2)
        try save(a, in: store)
        try store.saveFeatures(index, for: a.id, limit: .max)
        try save(b, in: store)
        XCTAssertEqual(store.records.map(\.id), [b.id, a.id])
        try checkSize(store)
        let other = ComparisonStore(directory: cache, now: { self.then })
        XCTAssertEqual(other.records, store.records)
        XCTAssertEqual(other.features(a.id), index)
        XCTAssertNil(other.features(b.id))
        XCTAssertEqual(other.thumbnail(a.id), thumbnail)
        XCTAssertEqual(other.original(b.id), original)
        let before = other.bytes
        try other.saveFeatures(index + index, for: a.id, limit: .max)
        XCTAssertEqual(other.bytes, before + index.count)
        try checkSize(other)
    }

    func testOverBudgetSingleCaptureCannotEvictPriorHistory() throws {
        let store = ComparisonStore(directory: cache)
        let a = record(), b = record(1), c = record(2)
        try save(a, in: store)
        let single = store.bytes
        try save(b, in: store, limit: 2 * single)
        XCTAssertThrowsError(try store.save(c, png: original + original + original,
                                            thumbnail: thumbnail, limit: 2 * single))
        XCTAssertEqual(store.records.map(\.id), [b.id, a.id])
        XCTAssertThrowsError(try store.save(c, png: original, thumbnail: thumbnail,
                                            limit: single + index.count - 1, featureReserve: index.count))
        XCTAssertEqual(store.records.map(\.id), [b.id, a.id])
        XCTAssertThrowsError(try store.saveFeatures(original + original, for: b.id, limit: 2 * single))
        XCTAssertEqual(store.records.map(\.id), [b.id, a.id])
        try save(c, in: store, limit: 2 * single)
        XCTAssertEqual(store.records.map(\.id), [c.id, b.id])
        XCTAssertNil(store.original(a.id))
        try store.saveFeatures(index, for: c.id, limit: 2 * single)
        XCTAssertEqual(store.records.map(\.id), [c.id])
        try checkSize(store)
    }

    func testRetentionUsesOriginalDateAndCannotReviveExpiredScreenshots() throws {
        var time = then
        let store = ComparisonStore(directory: cache, now: { time })
        let a = record(days: 1), b = record(150)
        try save(a, in: store)
        try save(b, in: store)
        try store.saveFeatures(index, for: a.id, limit: .max)
        time = then.addingTimeInterval(86_400)
        XCTAssertNil(store.original(a.id))
        XCTAssertNil(store.thumbnail(a.id))
        XCTAssertNil(store.features(a.id))
        XCTAssertThrowsError(try store.saveFeatures(index, for: a.id, limit: .max))
        try store.applyRetention(days: 7)
        store.prune(now: time, limit: .max, excluded: [])
        XCTAssertEqual(store.records.map(\.id), [b.id])
        XCTAssertEqual(store.records.first?.expiresAt, b.date.addingTimeInterval(7 * 86_400))
        let prior = store.bytes
        try store.applyRetention(days: 0)
        XCTAssertEqual(store.bytes, prior)
        try checkSize(store)
        let reopened = ComparisonStore(directory: cache, now: { time.addingTimeInterval(365 * 86_400) })
        XCTAssertNil(reopened.records.first?.expiresAt)
        XCTAssertEqual(reopened.original(b.id), original)
        XCTAssertNil(reopened.original(a.id))
    }

    func testExclusionsThenCapacityPruningAndIndependentClear() throws {
        let store = ComparisonStore(directory: cache)
        let a = record(), b = record(1), c = record(2, source: "com.example.Secret")
        let clipboard = root.appendingPathComponent("history.sqlite")
        try original.write(to: clipboard)
        try save(a, in: store)
        try save(c, in: store)
        try save(b, in: store)
        let newestSize = try XCTUnwrap(store.records.first(where: { $0.id == b.id })?.bytes)
        store.prune(now: then, limit: newestSize, excluded: ["com.EXAMPLE.secret"])
        XCTAssertEqual(store.records.map(\.id), [b.id])
        let snapshot = try XCTUnwrap(store.original(b.id))
        try store.clear()
        XCTAssertThrowsError(try store.saveFeatures(index, for: b.id, limit: .max))
        XCTAssertEqual(snapshot, original)
        XCTAssertNil(store.original(b.id))
        XCTAssertTrue(store.records.isEmpty)
        XCTAssertEqual(store.bytes, 0)
        XCTAssertEqual(try Data(contentsOf: clipboard), original)
        try checkSize(store)
    }

    func testRecoveryDiscardsUnpublishedBytesAndMissingFilesOnlyInCache() throws {
        let store = ComparisonStore(directory: cache)
        let a = record(), b = record(1)
        try save(a, in: store)
        try save(b, in: store)
        try store.saveFeatures(index, for: a.id, limit: .max)
        try FileManager.default.removeItem(at: cache.appendingPathComponent(a.id.uuidString + ".pixels"))
        XCTAssertNil(store.thumbnail(a.id))
        XCTAssertNil(store.features(a.id))
        try original.write(to: cache.appendingPathComponent(UUID().uuidString + ".pixels"))
        try original.write(to: cache.appendingPathComponent(b.id.uuidString + ".part"))
        let unreadable = cache.appendingPathComponent(UUID().uuidString + ".meta")
        try Data([0, 1, 2]).write(to: unreadable)
        let recovered = ComparisonStore(directory: cache)
        XCTAssertEqual(recovered.records.map(\.id), [b.id])
        XCTAssertEqual(recovered.original(b.id), original)
        try checkSize(recovered)
        let unrelated = cache.appendingPathComponent("other.pixels")
        try original.write(to: unrelated)
        try recovered.clear()
        XCTAssertEqual(try Data(contentsOf: unrelated), original)
    }

    func testLinksCannotRedirectReadsOrCleanupOutsideCache() throws {
        let fm = FileManager.default
        let store = ComparisonStore(directory: cache)
        let a = record()
        try save(a, in: store)
        let external = root.appendingPathComponent("source.png")
        let bytes = thumbnail + original
        try bytes.write(to: external)
        let pixels = cache.appendingPathComponent(a.id.uuidString + ".pixels")
        try fm.removeItem(at: pixels)
        try fm.createSymbolicLink(at: pixels, withDestinationURL: external)
        XCTAssertNil(store.original(a.id))
        XCTAssertTrue(ComparisonStore(directory: cache).records.isEmpty)
        try store.clear()
        let link = root.appendingPathComponent("OtherCache")
        try fm.createSymbolicLink(at: link, withDestinationURL: root)
        let redirected = ComparisonStore(directory: link)
        XCTAssertThrowsError(try save(record(), in: redirected))
        XCTAssertThrowsError(try redirected.clear())
        XCTAssertEqual(try Data(contentsOf: external), bytes)
    }

    func testTiedTimestampsFollowStableIDOrderAndCannotReinsertADiscardedIndex() throws {
        let store = ComparisonStore(directory: cache)
        let captures = [record(), record(), record()].sorted { $0.id.uuidString > $1.id.uuidString }
        for capture in captures.reversed() { try save(capture, in: store) }
        let latest = try XCTUnwrap(store.records.first)
        XCTAssertEqual(latest.id, captures[0].id)
        store.prune(now: then, limit: latest.bytes * 2, excluded: [])
        XCTAssertEqual(store.records.map(\.id), [captures[0].id, captures[1].id])
        store.discard(latest.id)
        XCTAssertThrowsError(try store.saveFeatures(index, for: latest.id, limit: .max))
        XCTAssertEqual(ComparisonStore(directory: cache).records.map(\.id), [captures[1].id])
        try checkSize(store)
    }
}

import AppKit
import XCTest
@testable import KitPetch

final class HistoryDiskUsageTests: XCTestCase {
    private var directory: URL!
    private var database: URL { directory.appendingPathComponent("history.sqlite") }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func png(side: Int) throws -> Data {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(red: 0.2, green: 0.3, blue: 0.9, alpha: 1)
        ctx.fill(.init(x: 0, y: 0, width: side, height: side))
        let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(ctx.makeImage()))
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    private func check(_ store: HistoryStore, text: Int, image: Int,
                       file: StaticString = #filePath, line: UInt = #line) throws {
        let usage = try XCTUnwrap(store.diskUsage, file: file, line: line)
        let size = try XCTUnwrap(database.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        XCTAssertEqual(usage.totalBytes, Int64(size), file: file, line: line)
        XCTAssertEqual(usage.textBytes, Int64(text), file: file, line: line)
        XCTAssertEqual(usage.imageBytes, Int64(image), file: file, line: line)
        XCTAssertGreaterThan(usage.overheadBytes, 0, file: file, line: line)
        XCTAssertEqual(usage.imageBytes + usage.textBytes + usage.overheadBytes, usage.totalBytes,
                       file: file, line: line)
    }

    func testCountsActualBlobLengthsAcrossDeduplicationEditingAndCleanup() throws {
        let store = HistoryStore(directory: directory, days: 30)
        try check(store, text: 0, image: 0)
        let value = "字🌊\u{0}\n" + String(repeating: "词", count: 10_000)
        let textID = try XCTUnwrap(store.add(.text(value), source: "测试"))
        let first = try png(side: 16), second = try png(side: 256)
        let imageID = try XCTUnwrap(store.add(.image(first), source: "测试"))
        try check(store, text: value.utf8.count, image: first.count)
        XCTAssertNotNil(store.thumbnail(imageID))
        XCTAssertEqual(store.add(.text(value), source: "去重"), textID)
        try check(store, text: value.utf8.count, image: first.count)
        XCTAssertTrue(store.replaceImage(id: imageID, png: second))
        try check(store, text: value.utf8.count, image: second.count)
        store.delete(textID)
        try check(store, text: 0, image: second.count)
        XCTAssertTrue(store.clear())
        try check(store, text: 0, image: 0)
    }

    func testCountsOlderContentAcrossRestartAndDropsExpiredPayloads() throws {
        var time = Date(timeIntervalSince1970: 1_800_000_000)
        let store = HistoryStore(directory: directory, days: 7, now: { time })
        let image = try png(side: 24)
        let olderImage = try XCTUnwrap(store.add(.image(image), source: "测试"))
        time.addTimeInterval(86_400)
        for index in 0..<5 {
            XCTAssertNotNil(store.add(.text(String(index)), source: "测试"))
        }
        XCTAssertEqual(store.content(olderImage), .image(image))
        try check(store, text: 5, image: image.count)
        let reopened = HistoryStore(directory: directory, days: 7, now: { time })
        XCTAssertEqual(reopened.content(olderImage), .image(image))
        try check(reopened, text: 5, image: image.count)
        time.addTimeInterval(6 * 86_400)
        XCTAssertNil(reopened.content(olderImage))
        reopened.purge()
        try check(reopened, text: 5, image: 0)
        time.addTimeInterval(86_400)
        reopened.purge()
        try check(reopened, text: 0, image: 0)
    }

    func testUnavailableStoreDoesNotDisplayFabricatedZeroes() throws {
        try Data("not a database".utf8).write(to: database)
        let store = HistoryStore(directory: directory, days: 7)
        XCTAssertNil(store.diskUsage)
    }
}

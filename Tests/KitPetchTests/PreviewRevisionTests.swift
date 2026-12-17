import AppKit
import XCTest
@testable import KitPetch

final class PreviewRevisionTests: XCTestCase {
    func testSameIDAndTimestampCannotKeepOldThumbnailOrDragAlive() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let time = Date()
        let db = HistoryStore(directory: path, days: 7, now: { time })
        func image(_ gray: CGFloat) throws -> Data {
            let ctx = try XCTUnwrap(CGContext(data: nil, width: 12, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.setFillColor(gray: gray, alpha: 1)
            ctx.fill(.init(x: 0, y: 0, width: 12, height: 12))
            return try XCTUnwrap(NSBitmapImageRep(cgImage: XCTUnwrap(ctx.makeImage())).representation(using: .png, properties: [:]))
        }
        let id = try XCTUnwrap(db.add(.image(try image(1)), source: "Test"))
        let original = try XCTUnwrap(db.records.first)
        XCTAssertTrue(db.isCurrentAndAccessible(original))
        XCTAssertTrue(db.replaceImage(id: id, png: try image(0)))
        XCTAssertTrue(db.accessible(id))
        XCTAssertFalse(db.isCurrentAndAccessible(original))
        let masked = try XCTUnwrap(db.records.first)
        XCTAssertTrue(db.isCurrentAndAccessible(masked))
        for n in 1...5 { db.add(.text(String(n)), source: "Test") }
        XCTAssertTrue(db.isCurrentAndAccessible(masked))
        XCTAssertFalse(db.isCurrentAndAccessible(original))
        db.clear()
        XCTAssertFalse(db.isCurrentAndAccessible(masked))
    }
}

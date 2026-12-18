import AppKit
import XCTest
@testable import KitPetch

@MainActor
final class ComparisonCacheRepairTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    private func cache() -> ComparisonService {
        let folder = directory
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        var preferences = Preferences()
        preferences.comparison.enabled = true
        let service = ComparisonService(directory: folder)
        service.configure(preferences)
        return service
    }

    private func settle(_ service: ComparisonService, _ session: ComparisonSession? = nil) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while service.busy || session?.searching == true || session?.selecting == true {
            guard ContinuousClock.now < deadline else { throw CocoaError(.executableRuntimeMismatch) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func flatImage(_ luminance: CGFloat) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 144, height: 98, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: luminance, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 144, height: 98))
        return try XCTUnwrap(context.makeImage())
    }

    func testDigestIgnoresDensityButDistinguishesPixelsAndTruncatedChunks() async throws {
        let image = try flatImage(0.33)
        let png = try XCTUnwrap(StillFormat.pngData(image, dpi: CGSize(width: 144, height: 144)))
        let digest = try XCTUnwrap(ComparisonRepository.exactDigest(image, png: png))
        XCTAssertEqual(digest, ComparisonRepository.exactDigest(image, png: nil))
        XCTAssertNotEqual(digest, ComparisonRepository.exactDigest(try flatImage(0.37), png: nil))
        XCTAssertNil(ComparisonPNG.digest(png.dropLast()))
        var invalidSize = png
        invalidSize.replaceSubrange(8..<12, with: [255, 255, 255, 255])
        XCTAssertNil(ComparisonPNG.digest(invalidSize))
    }

    func testIdenticalFlatScreenshotsSurviveRestartWithoutReopeningEveryOriginal() async throws {
        _ = NSApplication.shared
        let original = try flatImage(0.33)
        XCTAssertFalse(ComparisonFeatures.extract(original).informative)
        let exactID = ShotReference(id: nil)
        let queryID = ShotReference(id: nil)
        let first = cache()
        for (ref, pixels) in [(exactID, original), (queryID, original), (ShotReference(id: nil), try flatImage(0.50))] {
            let ns = StillFormat.image(pixels, logicalSize: CGSize(width: 72, height: 49))
            XCTAssertTrue(first.enqueue(ns, reference: ref, source: "example", png: ns.outputPNG()))
        }
        try await settle(first)
        let next = cache()
        let session = ComparisonSession(current: original, date: queryID.capturedAt)
        session.start(next, id: queryID.sessionID, autoSelect: true)
        try await settle(next, session)
        XCTAssertEqual(session.candidates.map(\.id), [exactID.sessionID])
        XCTAssertEqual(session.selectedID, exactID.sessionID)
        XCTAssertEqual(session.alignment?.offset, .zero)
        let reads = await next.repository.originalReads
        let rebuilt = await next.repository.rebuildReads
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(rebuilt, 0)
        next.clear()
        try await settle(next)
        let stale = await next.repository.isExactMatch(exactID.sessionID, digest: ComparisonRepository.exactDigest(original, png: nil))
        XCTAssertFalse(stale)
    }

    func testLiveDescriptorCorruptionOrRemovalRepairsWithoutRestart() async throws {
        _ = NSApplication.shared
        let service = cache()
        let ref = ShotReference(id: nil)
        XCTAssertTrue(service.enqueue(DesignFixture.schedule(), reference: ref, source: "example", png: nil))
        try await settle(service)
        let file = directory.appendingPathComponent(ref.sessionID.uuidString + ".features")
        let expected = try Data(contentsOf: file)
        let initial = await service.repository.rebuildReads
        let bytes = service.bytes
        for offset in [0, 40, -1] {
            if offset < 0 {
                try FileManager.default.removeItem(at: file)
            } else {
                var bad = expected
                bad[offset] ^= 1
                try bad.write(to: file)
            }
            let repaired = await service.repository.descriptor(ref.sessionID)
            XCTAssertEqual(repaired?.encoded, expected)
            XCTAssertEqual(try Data(contentsOf: file), expected)
            XCTAssertEqual(service.bytes, bytes)
        }
        let final = await service.repository.rebuildReads
        XCTAssertEqual(final, initial + 3)
    }

    func testUnavailableOriginalIsReportedAndCanRecoverOnRetry() async throws {
        _ = NSApplication.shared
        let service = cache()
        let ref = ShotReference(id: nil)
        let image = DesignFixture.schedule()
        XCTAssertTrue(service.enqueue(image, reference: ref, source: "example", png: nil))
        try await settle(service)
        let file = directory.appendingPathComponent(ref.sessionID.uuidString + ".pixels")
        let tmp = directory.appendingPathComponent("temporary")
        try FileManager.default.moveItem(at: file, to: tmp)
        let active = ComparisonSession(current: try XCTUnwrap(StillFormat.pixels(of: image)), date: Date())
        active.start(service, id: UUID())
        try await settle(service, active)
        let failed = await service.repository.hasUnreadableEntries(before: Date(), excluding: UUID())
        XCTAssertTrue(failed)
        XCTAssertTrue(active.candidates.isEmpty)
        XCTAssertNotEqual(active.status, "没找到相似截图")
        try FileManager.default.moveItem(at: tmp, to: file)
        active.searchAgain()
        try await settle(service, active)
        XCTAssertEqual(active.candidates.map(\.id), [ref.sessionID])
        XCTAssertNil(active.status)
    }
}

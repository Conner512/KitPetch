import AppKit
import XCTest
@testable import KitPetch

final class ComparisonCandidateTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    // Each row has independent, deterministic pseudo-glyphs. A shared row can
    // span the entire width without the screenshots sharing any other content.
    private func page(seed: UInt64, sharedRows: Set<Int> = [], wide: Bool = false,
                      edited: Bool = false, singleColumn: Bool = false) throws -> CGImage {
        let width = wide ? 1040 : 760
        let height = 560
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        func fill(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ shade: Int) {
            context.setFillColor(gray: CGFloat(shade) / 255, alpha: 1)
            context.fill(CGRect(x: x, y: y, width: w, height: h))
        }
        fill(0, 0, width, height, 255)
        for row in 0..<14 {
            var state = UInt64(row * 1000) + (sharedRows.contains(row) ? 1 : seed)
            func random(_ bound: Int) -> Int {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                return Int((state >> 32) % UInt64(bound))
            }
            let y = row * 40
            fill(0, y, width, 1, 214)
            for x in stride(from: 0, to: width, by: 256) {
                fill(x + 10, y + 8, 22, 22, 80 + random(150))
                for i in 0..<(6 + random(14)) {
                    fill(x + 39 + i * 9, y + 11, 2 + random(6), 6 + random(13), random(140))
                }
            }
        }
        if singleColumn { fill(160, 0, width - 160, height, 255) }
        if edited { fill(singleColumn ? 86 : 286, 242, 64, 28, 128) }
        return try XCTUnwrap(context.makeImage())
    }

    @MainActor private func settle(_ service: ComparisonService, _ session: ComparisonSession) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while service.busy || session.searching || session.selecting {
            guard ContinuousClock.now < deadline else { throw CocoaError(.executableRuntimeMismatch) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor private func search(history: [CGImage], current: CGImage) async throws
        -> (ComparisonService, ComparisonSession, [UUID]) {
        _ = NSApplication.shared
        var prefs = Preferences()
        prefs.comparison.enabled = true
        let service = ComparisonService(directory: directory)
        service.configure(prefs)
        var ids: [UUID] = []
        for pixels in history {
            let image = StillFormat.image(pixels, logicalSize: CGSize(width: pixels.width, height: pixels.height))
            let reference = ShotReference(id: nil)
            XCTAssertTrue(service.enqueue(image, reference: reference, source: "test", png: nil))
            ids.append(reference.sessionID)
        }
        let session = ComparisonSession(current: current, date: Date())
        session.start(service, id: UUID())
        try await settle(service, session)
        XCTAssertEqual(Set(service.records.map(\.id)), Set(ids))
        let reads = await service.repository.originalReads
        XCTAssertEqual(reads, 0)
        XCTAssertNil(session.selectedID)
        XCTAssertNil(session.old)
        return (service, session, ids)
    }

    @MainActor func testOneMatchingLineOnADifferentSizePageLeavesTheCandidateListEmpty() async throws {
        let history = try page(seed: 83, sharedRows: [2])
        let current = try page(seed: 1, wide: true)
        let (_, session, _) = try await search(history: [history], current: current)
        XCTAssertTrue(session.candidates.isEmpty)
        XCTAssertEqual(session.status, "没找到相似截图")
    }

    @MainActor func testTemplateAndHeaderCannotCompeteWithAGenuineSmallEdit() async throws {
        // This seed has an almost identical 16×16 overview despite changed content.
        let sameTemplate = try page(seed: 1276)
        let sameHeader = try page(seed: 97, sharedRows: [12, 13])
        let original = try page(seed: 1)
        let current = try page(seed: 1, edited: true)
        let (service, session, ids) = try await search(history: [sameTemplate, original, sameHeader], current: current)
        XCTAssertEqual(session.candidates.map(\.id), [ids[1]])
        XCTAssertNil(session.status)
        session.select(ids[1])
        try await settle(service, session)
        XCTAssertEqual(session.selectedID, ids[1])
        XCTAssertNotNil(session.alignment)
        let reads = await service.repository.originalReads
        XCTAssertEqual(reads, 1)
    }

    @MainActor func testDistinctiveCropStillAppearsWithoutLoadingTheFullHistoryImage() async throws {
        let original = try page(seed: 7, wide: true)
        let crop = try XCTUnwrap(original.cropping(to: CGRect(x: 121, y: 152, width: 512, height: 280)))
        let (_, session, ids) = try await search(history: [original], current: crop)
        XCTAssertEqual(session.candidates.map(\.id), ids)
        XCTAssertNil(session.status)
    }

    @MainActor func testFixedHeaderAndFooterDoNotOutvoteUnrelatedBody() async throws {
        let history = try page(seed: 97, sharedRows: [0, 12, 13], wide: true)
        let current = try page(seed: 1, wide: true)
        let (_, session, _) = try await search(history: [history], current: current)
        XCTAssertTrue(session.candidates.isEmpty)
        XCTAssertEqual(session.status, "没找到相似截图")
    }

    @MainActor func testSingleColumnContentBesideWhitespaceCanStillMatch() async throws {
        let original = try page(seed: 1, singleColumn: true)
        let unrelated = try page(seed: 97, singleColumn: true)
        let current = try page(seed: 1, edited: true, singleColumn: true)
        let (_, session, ids) = try await search(history: [original, unrelated], current: current)
        XCTAssertEqual(session.candidates.map(\.id), [ids[0]])
    }
}

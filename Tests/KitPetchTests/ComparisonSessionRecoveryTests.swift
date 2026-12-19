import AppKit
import XCTest
@testable import KitPetch

@MainActor
final class ComparisonSessionRecoveryTests: XCTestCase {
    private func configuredService() -> ComparisonService {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let service = ComparisonService(directory: folder)
        var prefs = Preferences()
        prefs.comparison.enabled = true
        service.configure(prefs)
        return service
    }

    private func settle(_ service: ComparisonService, _ session: ComparisonSession) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while service.busy || session.searching || session.selecting {
            guard ContinuousClock.now < deadline else { throw CocoaError(.executableRuntimeMismatch) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testEitherPreviewFindsTheOtherWhileIndexingAndNeverItself() async throws {
        let service = configuredService()
        let image = DesignFixture.schedule()
        let pixels = try XCTUnwrap(StillFormat.pixels(of: image))
        let png = try XCTUnwrap(image.outputPNG())
        let first = ShotReference(id: nil)
        XCTAssertTrue(service.enqueue(image, reference: first, source: nil, png: png))
        try await Task.sleep(for: .milliseconds(5))
        let second = ShotReference(id: nil)
        XCTAssertTrue(service.enqueue(image, reference: second, source: nil, png: png))
        for (source, target, title) in [(first, second, "变更后"), (second, first, "变更前")] {
            let session = ComparisonSession(current: pixels, date: source.capturedAt, png: png)
            session.start(service, id: source.sessionID, autoSelect: true)
            try await settle(service, session)
            XCTAssertEqual(session.candidates.map(\.id), [target.sessionID])
            XCTAssertEqual(session.selectedID, target.sessionID)
            XCTAssertEqual(session.workspace?.title(.history), title)
            let pair = try XCTUnwrap(session.workspace)
            XCTAssertEqual(pair.title(pair.order.left), "变更后")
            XCTAssertEqual(pair.title(pair.order.right), "变更前")
            XCTAssertEqual(session.alignment?.scale, 1)
            XCTAssertEqual(session.alignment?.offset, .zero)
            session.close()
        }
    }

    func testIdleEmptyWindowRefreshesWhenSecondCaptureFinishes() async throws {
        let service = configuredService()
        let image = DesignFixture.schedule()
        let reference = ShotReference(id: nil)
        let session = ComparisonSession(current: try XCTUnwrap(StillFormat.pixels(of: image)), date: reference.capturedAt)
        defer { session.close() }
        XCTAssertTrue(service.enqueue(image, reference: reference, source: nil, png: nil))
        session.start(service, id: reference.sessionID, autoSelect: true)
        try await settle(service, session)
        XCTAssertTrue(session.candidates.isEmpty)
        let later = ShotReference(id: nil)
        XCTAssertTrue(service.enqueue(image, reference: later, source: nil, png: nil))
        try await settle(service, session)
        XCTAssertEqual(session.selectedID, later.sessionID)
        let pair = try XCTUnwrap(session.workspace)
        XCTAssertTrue(service.enqueue(image, reference: ShotReference(id: nil), source: nil, png: nil))
        try await settle(service, session)
        XCTAssertTrue(session.workspace === pair)
        XCTAssertEqual(session.selectedID, later.sessionID)
    }

    func testStoppedQueryStaysStoppedUntilManualRetry() async throws {
        let service = configuredService()
        let image = DesignFixture.schedule()
        let reference = ShotReference(id: nil)
        let session = ComparisonSession(current: try XCTUnwrap(StillFormat.pixels(of: image)), date: reference.capturedAt)
        defer { session.close() }
        session.start(service, id: reference.sessionID)
        session.cancelSearch()
        let later = ShotReference(id: nil)
        XCTAssertTrue(service.enqueue(image, reference: later, source: nil, png: nil))
        try await settle(service, session)
        XCTAssertTrue(session.candidates.isEmpty)
        XCTAssertEqual(session.status, "已停止查找")
        session.searchAgain()
        try await settle(service, session)
        XCTAssertEqual(session.candidates.map(\.id), [later.sessionID])
    }
}

import AppKit
import XCTest
@testable import KitPetch

private final class ComparisonBoard: ClipboardBoard {
    var changeCount = 0
    var pasteboardItems: [NSPasteboardItem]? { nil }
    var clipboardAccessNote: String? { nil }
    func clearContents() -> Int { changeCount += 1; return changeCount }
    func writeObjects(_ objects: [NSPasteboardWriting]) -> Bool { changeCount += 1; return true }
}

final class ComparisonFlowTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    @MainActor private func settle(_ service: ComparisonService, _ session: ComparisonSession? = nil) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(25))
        while service.busy || session?.searching == true || session?.selecting == true {
            guard ContinuousClock.now < deadline else { throw CocoaError(.executableRuntimeMismatch) }
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    @MainActor private var settings: Preferences {
        var prefs = Preferences()
        prefs.autoCopy = false
        prefs.comparison.enabled = true
        return prefs
    }

    @MainActor func testCaptureWithoutCopyKeepsOnlyIndependentLocalOriginal() async throws {
        _ = NSApplication.shared
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let board = ComparisonBoard()
        let history = HistoryStore(directory: directory.appendingPathComponent("history"), days: 7)
        let service = ComparisonService(directory: directory.appendingPathComponent("compare"))
        let app = AppController(defaults: defaults, store: history, clipboard: ClipboardService(board: board),
                                comparisons: service)
        defer { app.panels.closeAllPreviews() }
        app.prefs = settings
        service.configure(app.prefs)
        let image = DesignFixture.schedule()
        app.receive(image, on: nil, restriction: nil, source: "test.editor")
        let id = try XCTUnwrap(app.panels.previewIDs.first)
        app.panels.closeAllPreviews()
        app.receive(image, on: nil, restriction: ShotRestriction(.window, ["test.excluded"]), source: "test.excluded")
        try await settle(service)
        XCTAssertEqual(service.records.map(\.id), [id])
        XCTAssertEqual(service.records.first?.scale, 2)
        XCTAssertEqual(board.changeCount, 0)
        XCTAssertTrue(history.records.isEmpty)
        XCTAssertNotNil(history.add(.text("test"), source: "test"))
        XCTAssertTrue(history.clear())
        XCTAssertTrue(service.allows(id))
        XCTAssertNotNil(history.add(.text("keep"), source: "test"))
        service.clear()
        await service.finishPendingWrites()
        XCTAssertTrue(service.records.isEmpty)
        XCTAssertEqual(history.records.count, 1)
    }

    @MainActor func testNewCaptureFindsPreviousOnlyWithManualSelection() async throws {
        _ = NSApplication.shared
        let service = ComparisonService(directory: directory)
        let image = DesignFixture.schedule()
        let pixels = try XCTUnwrap(StillFormat.pixels(of: image))
        let first = ShotReference(id: nil)
        service.configure(settings)
        XCTAssertTrue(service.enqueue(image, reference: first, source: "a", png: nil))
        let empty = ComparisonSession(current: pixels, date: first.capturedAt)
        empty.start(service, id: first.sessionID)
        try await settle(service, empty)
        XCTAssertEqual(empty.status, "没有历史截图")
        let second = ShotReference(id: nil)
        XCTAssertTrue(service.enqueue(image, reference: second, source: "b", png: nil))
        let session = ComparisonSession(current: pixels, date: second.capturedAt)
        session.start(service, id: second.sessionID)
        session.cancelSearch()
        XCTAssertEqual(session.status, "已停止查找")
        session.searchAgain()
        try await settle(service, session)
        XCTAssertEqual(session.candidates.map(\.id), [first.sessionID])
        XCTAssertNil(session.selectedID)
        XCTAssertNil(session.old)
        let thumb = await session.thumbnail(first.sessionID)
        XCTAssertEqual(thumb?.width, 384)
        let reads = await service.repository.originalReads
        XCTAssertEqual(reads, 0)
        session.select(first.sessionID)
        try await settle(service, session)
        XCTAssertNotNil(session.alignment)
        XCTAssertEqual(session.old?.width, pixels.width)
        let selectedReads = await service.repository.originalReads
        XCTAssertEqual(selectedReads, 1)
        var updated = settings
        updated.excluded.insert("A")
        service.configure(updated)
        XCTAssertNil(session.old)
        XCTAssertTrue(session.candidates.isEmpty)
        try await settle(service)
        XCTAssertEqual(service.records.map(\.id), [second.sessionID])
        XCTAssertNil(service.notice)
    }

    @MainActor func testSwitchingPairsRetainsOnlyTheirOwnMarksUntilTheSessionEnds() async throws {
        _ = NSApplication.shared
        let service = ComparisonService(directory: directory)
        service.configure(settings)
        let image = DesignFixture.schedule()
        let pixels = try XCTUnwrap(StillFormat.pixels(of: image))
        let a = ShotReference(id: nil), b = ShotReference(id: nil)
        for shot in [a, b] { XCTAssertTrue(service.enqueue(image, reference: shot, source: "test", png: nil)) }
        let session = ComparisonSession(current: pixels, date: Date())
        session.start(service, id: UUID())
        try await settle(service, session)
        let order = session.candidates.map(\.id)
        session.select(a.sessionID)
        try await settle(service, session)
        let first = try XCTUnwrap(session.workspace)
        let cover = EditorMark(kind: .solid, a: .zero, b: CGPoint(x: 40, y: 40), ink: .black, weight: 1)
        first.canvas(.current).document.put(cover)
        first.setLinked(false)
        session.select(a.sessionID)
        XCTAssertTrue(session.workspace === first)
        session.select(b.sessionID)
        try await settle(service, session)
        let second = try XCTUnwrap(session.workspace)
        XCTAssertTrue(second.linked)
        XCTAssertNil(second.marks)
        session.select(a.sessionID)
        try await settle(service, session)
        let back = try XCTUnwrap(session.workspace)
        XCTAssertTrue(back.linked)
        XCTAssertEqual(back.document(.current).state.marks, [cover])
        XCTAssertTrue(back.document(.history).state.marks.isEmpty)
        XCTAssertEqual(session.candidates.map(\.id), order)
        session.close()
        session.start(service, id: UUID())
        try await settle(service, session)
        session.select(a.sessionID)
        try await settle(service, session)
        XCTAssertNil(try XCTUnwrap(session.workspace).marks)
        session.close()
    }

    @MainActor func testRecoveredIndexReturnsEveryPageAndDiscardsStaleCallbacks() async throws {
        _ = NSApplication.shared
        let image = DesignFixture.schedule()
        let pixels = try XCTUnwrap(StillFormat.pixels(of: image))
        let png = try XCTUnwrap(image.outputPNG())
        let thumb = try XCTUnwrap(ComparisonPixels.thumbnail(pixels))
        let features = ComparisonFeatures.extract(pixels).encoded
        let now = Date()
        var expected: [UUID] = []
        do {
            let store = ComparisonStore(directory: directory)
            for n in -1...25 {
                let entry = ComparisonRecord(id: UUID(), date: now.addingTimeInterval(-Double(n)), source: "test",
                                             width: pixels.width, height: pixels.height, scale: 2, expiresAt: nil)
                try store.save(entry, png: png, thumbnail: thumb, limit: HistoryStore.defaultByteLimit)
                try store.saveFeatures(features, for: entry.id, limit: HistoryStore.defaultByteLimit)
                if n > 0 { expected.append(entry.id) }
            }
        }
        let service = ComparisonService(directory: directory)
        service.configure(settings)
        let session = ComparisonSession(current: pixels, date: now)
        session.start(service, id: UUID())
        try await settle(service, session)
        let reads = await service.repository.originalReads
        let rebuilt = await service.repository.rebuildReads
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(rebuilt, 0)
        XCTAssertEqual(session.candidates.count, 26)
        XCTAssertTrue(Set(expected).isSubset(of: Set(session.candidates.map(\.id))))
        XCTAssertNil(session.selectedID)
        session.select(expected[24])
        service.applyRetention(days: 1)
        XCTAssertTrue(service.enqueue(image, reference: ShotReference(id: nil), source: "test", png: nil))
        service.clear()
        XCTAssertTrue(service.hasPendingWrites)
        XCTAssertNil(session.selectedID)
        XCTAssertEqual(service.pendingBytes, 0)
        await service.finishPendingWrites()
        try await settle(service)
        XCTAssertNil(session.old)
        XCTAssertTrue(session.candidates.isEmpty)
        XCTAssertTrue(service.records.isEmpty)
        XCTAssertEqual(service.bytes, 0)
        XCTAssertEqual(ComparisonStore(directory: directory).bytes, 0)
    }

    @MainActor func testSwitchingToSmallerSystemBudgetRequiresConfirmationAndKeepsExistingExpiry() async throws {
        _ = NSApplication.shared
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let root = directory.appendingPathComponent("compare")
        let inheritedLimit = try XCTUnwrap(HistoryStore.bytes(forMB: 1))
        let expiry = Date().addingTimeInterval(14 * 86_400)
        do {
            let store = ComparisonStore(directory: root)
            let example = DesignFixture.schedule()
            let pixels = try XCTUnwrap(StillFormat.pixels(of: example))
            let thumbnail = try XCTUnwrap(ComparisonPixels.thumbnail(pixels))
            let png = try XCTUnwrap(example.outputPNG())
            let descriptor = ComparisonFeatures.extract(pixels).encoded
            for n in 0..<100 {
                let record = ComparisonRecord(id: UUID(), date: Date().addingTimeInterval(-Double(n)), source: nil,
                    width: pixels.width, height: pixels.height, scale: 2, expiresAt: expiry)
                try store.save(record, png: png, thumbnail: thumbnail, limit: 4 * inheritedLimit)
                try store.saveFeatures(descriptor, for: record.id, limit: 4 * inheritedLimit)
                if store.bytes > inheritedLimit { break }
            }
            XCTAssertGreaterThan(store.bytes, inheritedLimit)
        }

        let history = HistoryStore(directory: directory.appendingPathComponent("history"), days: 1)
        let service = ComparisonService(directory: root)
        let app = AppController(defaults: defaults, store: history, comparisons: service)
        var custom = settings
        custom.autoCopy = true
        custom.storageLimitMB = 1
        custom.setRetention(days: 1)
        custom.comparison = custom.comparison.selecting(.custom, in: custom)
        custom.comparison.customDays = 14
        custom.comparison.customLimitMB = 4
        app.prefs = custom
        service.configure(custom)
        try await settle(service)
        let before = service.records
        var system = custom
        system.comparison = custom.comparison.selecting(.system, in: custom)
        var asks = 0
        XCTAssertFalse(app.updateComparisonPreferences(system) { _, message in
            asks += 1
            XCTAssertTrue(message.contains("1 MB"))
            return false
        })
        XCTAssertEqual(asks, 1)
        XCTAssertEqual(service.records, before)
        XCTAssertEqual(Preferences.load(defaults).comparison.savingRule, .custom)
        XCTAssertTrue(app.updateComparisonPreferences(system) { _, _ in
            asks += 1
            return true
        })
        XCTAssertEqual(asks, 2)
        service.configure(app.prefs)
        try await settle(service)
        XCTAssertLessThanOrEqual(service.bytes, inheritedLimit)
        XCTAssertFalse(service.records.isEmpty)
        XCTAssertLessThan(service.records.count, before.count)
        XCTAssertEqual(Array(before.prefix(service.records.count)), service.records)
        XCTAssertEqual(app.prefs.comparison.savingRule, .system)
        XCTAssertEqual(app.prefs.comparison.customDays, 14)
        XCTAssertEqual(app.prefs.comparison.customLimitMB, 4)
    }

    @MainActor func testBoundedQueueOptInAndExclusion() async throws {
        _ = NSApplication.shared
        let image = DesignFixture.note()
        let service = ComparisonService(directory: directory, budget: 100)
        var prefs = Preferences()
        service.configure(prefs)
        let reference = ShotReference(id: nil)
        XCTAssertFalse(service.enqueue(image, reference: reference, source: "source", png: nil))
        prefs.comparison.enabled = true
        prefs.excluded.insert("Secure")
        service.configure(prefs)
        XCTAssertFalse(service.enqueue(image, reference: reference, source: "secure", png: nil))
        XCTAssertNil(service.notice)
        XCTAssertFalse(service.enqueue(image, reference: reference, source: "test", png: nil))
        XCTAssertNotNil(service.notice)
        try await settle(service)
        XCTAssertTrue(service.records.isEmpty)
        XCTAssertEqual(service.pendingBytes, 0)
    }
}

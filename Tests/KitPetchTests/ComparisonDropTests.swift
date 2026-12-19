import AppKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import KitPetch

/// Exercise the same lazy NSItemProvider as the clipboard panel. All stores
/// and sample files are isolated; no system clipboard or live screen needed.
@MainActor
final class ComparisonDropTests: XCTestCase {
    private func folder() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func setup(history: Bool = false) async throws -> (ComparisonService, ComparisonSession) {
        _ = NSApplication.shared
        let service = ComparisonService(directory: try folder())
        var prefs = Preferences()
        prefs.comparison.enabled = true
        service.configure(prefs)
        let current = DesignFixture.schedule()
        if history {
            XCTAssertTrue(service.enqueue(current, reference: ShotReference(id: nil), source: "sample", png: nil))
        }
        let session = ComparisonSession(current: try XCTUnwrap(StillFormat.pixels(of: current)), date: Date())
        session.start(service, id: UUID())
        try await settle(session)
        return (service, session)
    }

    private func settle(_ session: ComparisonSession) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while session.loadingDrop || session.searching || session.selecting {
            guard ContinuousClock.now < deadline else { throw CocoaError(.executableRuntimeMismatch) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func provider(_ bytes: Data, type: UTType = .png, delayed: Bool = false) -> NSItemProvider {
        let source = NSItemProvider()
        source.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .all) { complete in
            if delayed {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { complete(bytes, nil) }
            } else { complete(bytes, nil) }
            return nil
        }
        return source
    }

    func testDropFullResolutionHistoryPNGWithNoAutomaticResults() async throws {
        let (service, session) = try await setup()
        let store = HistoryStore(directory: try folder(), days: 7)
        let image = DesignFixture.note()
        let source = try XCTUnwrap(StillFormat.pixels(of: image))
        _ = try XCTUnwrap(store.add(.image(try XCTUnwrap(image.outputPNG())), source: "sample"))
        let item = try XCTUnwrap(store.records.first)
        let current = session.current
        let bytes = service.bytes
        XCTAssertTrue(session.acceptDrop([HistoryDrag.provider(for: item, store: store)]))
        try await settle(session)
        XCTAssertNil(session.dropError)
        XCTAssertTrue(session.manualActive)
        XCTAssertTrue(session.current === current)
        XCTAssertEqual(session.old?.width, source.width)
        XCTAssertEqual(session.old?.height, source.height)
        XCTAssertNil(session.selectedID)
        XCTAssertNil(session.alignment)
        XCTAssertTrue(session.candidates.isEmpty)
        let pair = try XCTUnwrap(session.workspace)
        XCTAssertEqual(pair.title(.history), "参考")
        XCTAssertTrue(pair.linked)
        let output = try XCTUnwrap(pair.flattened())
        XCTAssertEqual(output.width, source.width + current.width)
        XCTAssertEqual(output.height, max(source.height, current.height))
        XCTAssertEqual(service.bytes, bytes)
        XCTAssertTrue(service.records.isEmpty)
        XCTAssertEqual(store.records, [item])
        session.removeManualReference()
        XCTAssertFalse(session.hasManualReference)
        XCTAssertNil(session.old)
        XCTAssertNil(session.workspace)
        session.close()
    }

    func testChangingReferencesPreservesAutomaticRankAndPairSpecificMarks() async throws {
        let (service, session) = try await setup(history: true)
        let order = session.candidates.map(\.id)
        let auto = try XCTUnwrap(order.first)
        session.select(auto)
        try await settle(session)
        let autoPair = try XCTUnwrap(session.workspace)
        XCTAssertEqual(autoPair.title(.history), "变更前")
        let mark = EditorMark(kind: .rect, a: CGPoint(x: 20, y: 25), b: CGPoint(x: 150, y: 120), ink: .red, weight: 4)
        autoPair.canvas(.current).document.put(mark)
        let data = try XCTUnwrap(DesignFixture.note().outputPNG())
        XCTAssertTrue(session.acceptDrop([provider(data)]))
        try await settle(session)
        let pair = try XCTUnwrap(session.workspace)
        XCTAssertNil(pair.marks)
        pair.canvas(.history).document.put(mark)
        pair.setLinked(false)
        session.searchAgain()
        try await settle(session)
        XCTAssertTrue(session.workspace === pair)
        XCTAssertTrue(session.manualActive)
        XCTAssertEqual(session.candidates.map(\.id), order)
        session.select(auto)
        try await settle(session)
        XCTAssertFalse(session.manualActive)
        XCTAssertEqual(session.workspace?.marks?.current, [mark])
        session.showManualReference()
        XCTAssertTrue(session.manualActive)
        XCTAssertEqual(session.workspace?.marks?.history, [mark])
        XCTAssertTrue(session.workspace?.linked == true)
        XCTAssertEqual(session.candidates.map(\.id), order)
        XCTAssertEqual(service.records.map(\.id), order)
        service.clear()
        XCTAssertFalse(session.hasManualReference)
        XCTAssertNil(session.workspace)
        await service.finishPendingWrites()
    }

    func testFileURLTIFFAndRejectedDataLeavePreviousPairUsable() async throws {
        let (service, session) = try await setup()
        defer { session.close(); withExtendedLifetime(service) {} }
        let png = try XCTUnwrap(DesignFixture.note().outputPNG())
        let file = try folder().appendingPathComponent("本机 参考.png")
        try png.write(to: file)
        XCTAssertTrue(session.acceptDrop([NSItemProvider(object: file as NSURL)]))
        try await settle(session)
        XCTAssertNil(session.dropError)
        XCTAssertEqual(session.old?.width, 760)
        let pixels = try XCTUnwrap(StillFormat.pixels(of: DesignFixture.schedule()))
        let tiff = try XCTUnwrap(NSBitmapImageRep(cgImage: pixels).representation(using: .tiff, properties: [:]))
        XCTAssertTrue(session.acceptDrop([provider(tiff, type: .tiff)]))
        try await settle(session)
        XCTAssertNil(session.dropError)
        XCTAssertEqual(session.old?.width, pixels.width)
        let pair = try XCTUnwrap(session.workspace)
        XCTAssertNotNil(pair.alignment)
        XCTAssertNil(session.alignment, "Manual references only use registration in the side-by-side workspace")
        XCTAssertFalse(session.acceptDrop([provider(png), provider(png)]))
        XCTAssertFalse(session.acceptDrop([provider(Data("text".utf8), type: .utf8PlainText)]))
        for bad in [provider(Data([1, 2, 3])), provider(Data("https://example.invalid/a.png".utf8), type: .fileURL),
                    provider(Data("file://example.invalid/foreign.png".utf8), type: .fileURL)] {
            XCTAssertTrue(session.acceptDrop([bad]))
            try await settle(session)
            XCTAssertNotNil(session.dropError)
            XCTAssertTrue(session.workspace === pair)
        }
        try FileManager.default.removeItem(at: file)
        XCTAssertTrue(session.acceptDrop([provider(file.dataRepresentation, type: .fileURL)]))
        try await settle(session)
        XCTAssertNotNil(session.dropError)
        XCTAssertTrue(session.workspace === pair)
    }

    func testChangedAndExpiredHistoryCannotReplaceTheCurrentPair() async throws {
        let (service, session) = try await setup()
        defer { session.close(); withExtendedLifetime(service) {} }
        var now = Date()
        let store = HistoryStore(directory: try folder(), days: 1, now: { now })
        let png = try XCTUnwrap(DesignFixture.note().outputPNG())
        let id = try XCTUnwrap(store.add(.image(png), source: "sample"))
        let before = HistoryDrag.provider(for: try XCTUnwrap(store.record(id)), store: store)
        XCTAssertTrue(store.replaceImage(id: id, png: try XCTUnwrap(DesignFixture.schedule().outputPNG())))
        XCTAssertTrue(session.acceptDrop([before]))
        try await settle(session)
        XCTAssertNotNil(session.dropError)
        XCTAssertNil(session.old)
        let expired = HistoryDrag.provider(for: try XCTUnwrap(store.record(id)), store: store)
        now = now.addingTimeInterval(2 * 86400)
        XCTAssertTrue(session.acceptDrop([expired]))
        try await settle(session)
        XCTAssertNotNil(session.dropError)
        XCTAssertFalse(session.hasManualReference)
    }

    func testSlowProviderCannotOverrideSubsequentDropCandidateOrClosedSession() async throws {
        let (service, session) = try await setup(history: true)
        let auto = try XCTUnwrap(session.candidates.first?.id)
        let first = try XCTUnwrap(DesignFixture.note().outputPNG())
        let second = try XCTUnwrap(DesignFixture.schedule(scale: 1).outputPNG())
        XCTAssertTrue(session.acceptDrop([provider(first, delayed: true)]))
        XCTAssertTrue(session.acceptDrop([provider(second)]))
        try await settle(session)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(session.old?.width, 324)
        XCTAssertTrue(session.acceptDrop([provider(first, delayed: true)]))
        session.select(auto)
        try await settle(session)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(session.selectedID, auto)
        XCTAssertTrue(session.acceptDrop([provider(first, delayed: true)]))
        session.close()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(session.old)
        XCTAssertFalse(session.hasManualReference)
        XCTAssertFalse(session.loadingDrop)
        XCTAssertNil(service.session)
        XCTAssertFalse(session.acceptDrop([provider(first)]))
    }

    func testManualDropLayoutsAtMinimumWindowSize() async throws {
        let (service, session) = try await setup()
        defer { session.close(); withExtendedLifetime(service) {} }
        let host = NSHostingView(rootView: ComparisonView(session: session).environment(\.controlActiveState, .key))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 740, height: 460),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.title = "截图对照"
        host.sizingOptions = []
        window.contentView = host
        func render(_ filename: String) async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(140))
            let surface = try XCTUnwrap(host.superview)
            surface.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(surface.bitmapImageRepForCachingDisplay(in: surface.bounds))
            surface.cacheDisplay(in: surface.bounds, to: rep)
            let bytes = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(bytes.count, 5000)
            XCTAssertFalse(window.isVisible)
            if let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] {
                let folder = URL(fileURLWithPath: path, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try bytes.write(to: folder.appendingPathComponent(filename + ".png"))
            }
        }
        try await render("ComparisonDropEmpty")
        let png = try XCTUnwrap(DesignFixture.note().outputPNG())
        XCTAssertTrue(session.acceptDrop([provider(png)]))
        try await settle(session)
        XCTAssertTrue(session.manualActive)
        try await render("ComparisonDrop")
    }
}

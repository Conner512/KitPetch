import AppKit
import UniformTypeIdentifiers
import XCTest
@testable import KitPetch

final class WorkflowTests: XCTestCase {
    func testFirstLaunchHistoryChoiceAndPauseSurviveRestart() throws {
        let name = "KitPetchTests.History." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let fresh = Preferences.load(defaults)
        XCTAssertTrue(fresh.history)
        XCTAssertFalse(fresh.paused)
        XCTAssertFalse(fresh.recording)

        var setup = fresh
        setup.completeOnboarding(history: fresh.history)
        setup.save(defaults)
        XCTAssertTrue(Preferences.load(defaults).recording)
        setup.paused = true
        setup.save(defaults)
        XCTAssertTrue(Preferences.load(defaults).paused)
        XCTAssertFalse(Preferences.load(defaults).recording)

        setup = fresh
        setup.completeOnboarding(history: false)
        setup.save(defaults)
        let disabled = Preferences.load(defaults)
        XCTAssertTrue(disabled.onboarded && disabled.autoCopy)
        XCTAssertFalse(disabled.history)
        XCTAssertFalse(disabled.recording)
    }

    func testRetentionAndConsentSurviveRelaunch() throws {
        let name = "KitPetchTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var p = Preferences.load(defaults)
        XCTAssertFalse(p.recording)
        XCTAssertEqual(p.days, 30)
        XCTAssertTrue(p.autoCopy && p.showPreview && !p.autoSave)
        p.onboarded = true
        XCTAssertTrue(p.recording)
        p.setRetention(days: 20)
        XCTAssertEqual(p.days, 20)
        p.paused = true
        p.setRetention(days: 58)
        p.save(defaults)
        let restored = Preferences.load(defaults)
        XCTAssertFalse(restored.recording)
        XCTAssertEqual(restored.days, 58)
        XCTAssertEqual(restored, p)
    }

    private func sample(_ value: CGFloat) throws -> Data {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 72, height: 36, bitsPerComponent: 8, bytesPerRow: 0,
                     space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(gray: value, alpha: 1)
        ctx.fill(.init(x: 0, y: 0, width: 72, height: 36))
        let image = NSImage(cgImage: try XCTUnwrap(ctx.makeImage()), size: .init(width: 36, height: 18))
        return try XCTUnwrap(image.outputPNG())
    }

    func testScreenshotHistoryRequiresCopyAndRecordingExceptForReplacement() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = HistoryStore(directory: url, days: 7)
        let history = ShotHistory(store: store)
        let white = try sample(1), redacted = try sample(0)
        XCTAssertEqual(NSBitmapImageRep(data: white)?.pixelsWide, 72)
        var ref = ShotReference(id: nil)
        XCTAssertNil(history.commit(ref, png: white, copied: false, recording: true))
        XCTAssertNil(history.commit(ref, png: white, copied: true, recording: false))
        XCTAssertNil(history.commit(.init(id: nil, excluded: true), png: white, copied: true, recording: true))
        XCTAssertTrue(store.records.isEmpty)
        let id = try XCTUnwrap(history.commit(ref, png: white, copied: true, recording: true))
        ref.recordID = id
        XCTAssertNotNil(store.thumbnail(id))
        XCTAssertEqual(history.commit(ref, png: redacted, copied: false, recording: false), id)
        XCTAssertEqual(store.records.count, 1)
        XCTAssertEqual(store.content(id), .image(redacted))
        store.delete(id)
        XCTAssertNil(history.commit(ref, png: white, copied: true, recording: true))
        XCTAssertTrue(store.records.isEmpty)
    }

    @MainActor
    func testDelayedDragRechecksAccessAndRevision() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = HistoryStore(directory: url, days: 7)
        store.add(.text("fixture"), source: "Synthetic")
        let item = try XCTUnwrap(store.records.first)
        let provider = HistoryDrag.provider(for: item, store: store)
        func result(_ provider: NSItemProvider) async -> Data? {
            await withCheckedContinuation { continuation in
                _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier) { data, _ in
                    continuation.resume(returning: data)
                }
            }
        }
        let good = await result(provider)
        XCTAssertEqual(good, Data("fixture".utf8))
        let retained = HistoryDrag.provider(for: item, store: store)
        for n in 0..<5 { store.add(.text("extra \(n)"), source: "Synthetic") }
        XCTAssertFalse(HistoryDrag.provider(for: item, store: store).registeredTypeIdentifiers.isEmpty)
        let sixth = await result(retained)
        XCTAssertEqual(sixth, Data("fixture".utf8))
        let older = HistoryDrag.provider(for: item, store: store)
        store.add(.text("fixture"), source: "New")
        let changed = await result(older)
        XCTAssertNil(changed)
    }
}

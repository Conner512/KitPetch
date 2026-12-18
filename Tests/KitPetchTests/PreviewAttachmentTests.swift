import AppKit
import XCTest
@testable import KitPetch

protocol PreviewFixtures: XCTestCase {}

extension PreviewFixtures {
    @MainActor func owner(history: Bool) throws -> (AppController, WorkflowBoard) {
        let name = "KitPetch.DragTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        addTeardownBlock {
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: folder)
        }
        var prefs = Preferences()
        prefs.completeOnboarding(history: history)
        prefs.autoCopy = history
        prefs.autoSave = false
        prefs.comparison.enabled = false
        prefs.save(defaults)
        let store = HistoryStore(directory: folder, days: 1)
        let board = WorkflowBoard()
        let clipboard = ClipboardService(board: board, foreground: { nil }, destination: { nil })
        let owner = AppController(defaults: defaults, store: store, clipboard: clipboard,
                                  panels: ImagePanels(availableScreens: { [] }))
        owner.onToast = { _ in }
        return (owner, board)
    }
}

@MainActor
final class PreviewAttachmentTests: XCTestCase, PreviewFixtures {
    func testOriginalAndMarkedPreviewsProvideTheExactPNGAndLeaveClipboardUntouched() async throws {
        let original = DesignFixture.note()
        var doc = EditorDocument(image: original)
        doc.commit {
            $0.marks.append(EditorMark(kind: .rect, a: CGPoint(x: 25, y: 30),
                                      b: CGPoint(x: 260, y: 150), ink: .red, weight: 8))
        }
        let edited = try XCTUnwrap(doc.flattened())
        XCTAssertNotEqual(original.outputPNG(), edited.outputPNG())
        for history in [true, false] {
            let (app, board) = try owner(history: history)
            defer { app.panels.closeAllPreviews() }
            for image in [original, edited] {
                app.receive(image, on: nil, restriction: nil)
                let id = try XCTUnwrap(app.panels.previewIDs.first)
                let generation = board.changeCount
                let before = app.store.records
                app.panels.suspendForCapture()
                XCTAssertNil(app.panels.beginAttachment(for: id))
                app.panels.finishCapture()
                var outgoing = app.panels.beginAttachment(for: id)
                let item = try XCTUnwrap(outgoing?.pasteboardItem())
                XCTAssertNil(app.panels.beginAttachment(for: id))
                let url = try XCTUnwrap(item.string(forType: .fileURL).flatMap(URL.init(string:)))
                XCTAssertEqual(url.pathExtension, "png")
                let bytes = try Data(contentsOf: url)
                XCTAssertEqual(bytes, image.outputPNG())
                XCTAssertEqual(item.data(forType: .png), bytes)
                XCTAssertEqual(ComparisonPixels.decode(bytes)?.width, StillFormat.pixels(of: image)?.width)
                outgoing?.finish([])
                app.panels.endAttachment(for: id)
                outgoing = nil
                XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
                XCTAssertEqual(app.panels.previewIDs.first, id)
                XCTAssertEqual(app.store.records, before)
                XCTAssertEqual(board.changeCount, generation)
                XCTAssertNotNil(app.panels.beginAttachment(for: id))
                app.panels.endAttachment(for: id)
                if let record = before.first, history {
                    app.store.delete(record.id)
                    XCTAssertNil(app.panels.beginAttachment(for: id))
                }
            }
        }
    }

    func testSavedFileReusedOnlyWhileItStillMatchesThePreview() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: file) }
        let bytes = try XCTUnwrap(DesignFixture.note().outputPNG())
        try bytes.write(to: file)
        let saved = PreviewAttachment.SavedImage(file, contents: bytes)
        XCTAssertEqual(PreviewAttachment(png: bytes, saved: saved)?.url, file)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        let replacement = try XCTUnwrap(DesignFixture.schedule().outputPNG())
        try replacement.write(to: file, options: .atomic)
        let outgoing = try XCTUnwrap(PreviewAttachment(png: bytes, saved: saved))
        XCTAssertNotEqual(outgoing.url, file)
        XCTAssertEqual(try Data(contentsOf: outgoing.url), bytes)
        XCTAssertEqual(try Data(contentsOf: file), replacement)
    }

    func testAcceptedDropStaysReadableUntilGracePeriodExpires() async throws {
        let bytes = try XCTUnwrap(DesignFixture.note().outputPNG())
        var attachment = PreviewAttachment(png: bytes)
        let url = try XCTUnwrap(attachment?.url)
        attachment?.finish(.copy, grace: .milliseconds(120))
        attachment = nil
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        let end = ContinuousClock.now.advanced(by: .seconds(2))
        while FileManager.default.fileExists(atPath: url.path), ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testClickAndAttemptedDragNeverBothFire() async throws {
        var clicks = 0, attempts = 0
        let surface = PreviewDragSurface.Surface(.init(image: DesignFixture.note(), click: { clicks += 1 },
            begin: { attempts += 1; return nil }, end: { XCTFail("Unstarted drag ended") }))
        surface.frame = CGRect(x: 0, y: 0, width: 200, height: 120)
        func event(_ type: NSEvent.EventType, _ x: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: 60), modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        surface.mouseDown(with: try event(.leftMouseDown, 35))
        surface.mouseDragged(with: try event(.leftMouseDragged, 36))
        surface.mouseUp(with: try event(.leftMouseUp, 36))
        XCTAssertEqual(clicks, 1)
        XCTAssertEqual(attempts, 0)
        surface.mouseDown(with: try event(.leftMouseDown, 35))
        surface.mouseDragged(with: try event(.leftMouseDragged, 45))
        surface.mouseDragged(with: try event(.leftMouseDragged, 90))
        surface.mouseUp(with: try event(.leftMouseUp, 90))
        XCTAssertEqual(clicks, 1)
        XCTAssertEqual(attempts, 1)
    }

    func testDetectionBelongsOnlyToCurrentRevisionAndIsHiddenDuringEditing() async throws {
        let panels = ImagePanels(availableScreens: { [] }, detect: { pixels in
            if pixels.width == 760 {
                return [ShotQRCode(payload: "local", bounds: CGRect(x: 200, y: 20, width: 100, height: 100))]
            }
            return []
        })
        let ref = ShotReference(id: nil)
        func show(_ image: NSImage) {
            panels.preview(image, on: nil, outcome: .init(copyStatus: .disabled), seconds: 0, reference: ref,
                record: nil, qr: .init(image: { XCTFail("Preview was opened automatically"); return nil },
                                        copy: { _ in XCTFail("Copied without user input"); return false }),
                drag: { XCTFail("Shouldn't drag the original"); return nil }, action: { _ in false })
        }
        show(DesignFixture.note())
        let available = await panels.hasCodes(for: ref.sessionID)
        XCTAssertTrue(available)
        XCTAssertTrue(panels.beginEditing(ref))
        XCTAssertNil(panels.beginAttachment(for: ref.sessionID))
        let duringEdit = await panels.hasCodes(for: ref.sessionID)
        XCTAssertFalse(duringEdit)
        show(DesignFixture.note())
        show(DesignFixture.schedule())
        let replaced = await panels.hasCodes(for: ref.sessionID)
        XCTAssertFalse(replaced)
        panels.closeAllPreviews()
    }

    func testRestartCleansOnlyExpiredTemporaryDropFiles() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: base) }
        let png = try XCTUnwrap(DesignFixture.note().outputPNG())
        let shot = try XCTUnwrap(PreviewAttachment(png: png, base: base))
        let movie = try RecordingScratch(format: .mov, base: base)
        try Data("local fixture".utf8).write(to: movie.url)
        let drag = try XCTUnwrap(PreviewAttachment(recording: movie))
        let untouched = try RecordingScratch(format: .mov, base: base)
        try png.write(to: untouched.url)
        let other = shot.url.deletingLastPathComponent().appendingPathComponent("other.txt")
        try Data("unrelated".utf8).write(to: other)
        let earlier = Date().addingTimeInterval(-5)
        shot.finish(.copy, grace: .milliseconds(20))
        drag.finish(.copy, grace: .milliseconds(20))
        let restart = Date().addingTimeInterval(2)
        let expired = restart.addingTimeInterval(601)
        XCTAssertTrue(PreviewAttachment.reap(in: base, before: restart, now: restart))
        XCTAssertFalse(PreviewAttachment.reap(in: base, before: earlier, now: expired))
        XCTAssertTrue(fm.fileExists(atPath: shot.url.path))
        XCTAssertTrue(fm.fileExists(atPath: movie.url.path))
        XCTAssertFalse(PreviewAttachment.reap(in: base, before: restart, now: expired))
        XCTAssertFalse(fm.fileExists(atPath: shot.url.path))
        XCTAssertFalse(fm.fileExists(atPath: movie.url.path))
        XCTAssertTrue(fm.fileExists(atPath: untouched.url.path))
        XCTAssertTrue(fm.fileExists(atPath: other.path))
        withExtendedLifetime((shot, drag, movie, untouched)) {}
    }

}

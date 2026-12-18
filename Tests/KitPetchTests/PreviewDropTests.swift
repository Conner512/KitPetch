import AppKit
import XCTest
@testable import KitPetch

/// Exercise only local destinations. The receiver gets an NSPasteboardItem,
/// never a lease, the original file path, or the system pasteboard.
@MainActor
final class PreviewDropTests: XCTestCase, PreviewFixtures, SilentRecordingFixtures {
    private enum Receiver { case immediate, delayed, rejected }

    private func copyFile(_ item: NSPasteboardItem, into directory: URL) throws {
        let path = try XCTUnwrap(item.string(forType: .fileURL))
        let source = try XCTUnwrap(URL(string: path))
        guard source.isFileURL, source.host?.isEmpty != false else { throw CocoaError(.fileReadUnsupportedScheme) }
        let destination = directory.appendingPathComponent(source.lastPathComponent)
        try FileManager.default.copyItem(at: source, to: destination)
    }

    private func drop(_ id: UUID, to receiver: Receiver, app: AppController, board: WorkflowBoard) async throws -> URL? {
        let inbox = try sandbox()
        let generation = board.changeCount
        let history = app.store.records
        let previews = app.panels.previewIDs
        var outgoing = app.panels.beginAttachment(for: id)
        let item = try XCTUnwrap(outgoing?.pasteboardItem())
        if receiver == .immediate { try copyFile(item, into: inbox) }
        outgoing?.finish(receiver == .rejected ? [] : .copy, grace: .seconds(1))
        app.panels.endAttachment(for: id)
        outgoing = nil
        XCTAssertEqual(app.panels.previewIDs, previews)
        if receiver != .rejected {
            app.panels.closeAllPreviews()
            XCTAssertTrue(app.panels.previewIDs.isEmpty)
            if receiver == .delayed {
                // Even resolving the URL must be possible after dismissal.
                try await Task.sleep(for: .milliseconds(20))
                try copyFile(item, into: inbox)
            }
        }
        XCTAssertEqual(board.changeCount, generation)
        XCTAssertEqual(board.text, "Unrelated clipboard value")
        XCTAssertEqual(app.store.records, history)
        let delivered = try FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)
        if receiver == .rejected {
            XCTAssertTrue(delivered.isEmpty)
            XCTAssertNotNil(app.panels.beginAttachment(for: id), "A rejected drag must leave the card usable")
            app.panels.endAttachment(for: id)
            app.panels.closeAllPreviews()
            return nil
        }
        XCTAssertEqual(delivered.count, 1)
        return try XCTUnwrap(delivered.first)
    }

    private func show(_ clip: RecordingClip, app: AppController) async throws -> UUID {
        let file = try RecordingScratch(format: clip.format, base: sandbox())
        try FileManager.default.copyItem(at: clip.url, to: file.url)
        let draft = app.presentRecording(file, on: nil, elapsed: 2, excluded: true)
        await draft.waitForPreparation()
        XCTAssertEqual(draft.info.phase, .ready)
        return draft.reference.sessionID
    }

    private func verifyMovie(_ url: URL, original: RecordingClip) async throws {
        XCTAssertEqual(url.pathExtension, original.format.rawValue)
        let bytes = try Data(contentsOf: url)
        XCTAssertEqual(bytes, try Data(contentsOf: original.url))
        let received = try await RecordingClip.load(url: url, format: original.format)
        XCTAssertEqual(received.size, original.size)
        XCTAssertEqual(received.duration, 2, accuracy: 0.01)
        if original.format != .mp4 || original.hasPoster {
            XCTAssertTrue(received.hasPoster)
            try check(received.poster, blue: false)
            try check(try await received.frame(at: 1.2), blue: original.format != .mp4)
        } else {
            // A headless Mac may lack H.264 decoding. This fixture stores
            // four length-prefixed IDR frames in a single mdat box.
            func length(at offset: Int) throws -> Int {
                guard offset >= 0, offset + 4 <= bytes.count else { throw CocoaError(.fileReadCorruptFile) }
                return bytes[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
            }
            let mdat = try XCTUnwrap(bytes.range(of: Data("mdat".utf8)))
            let start = mdat.lowerBound - 4
            let end = start + (try length(at: start))
            guard end <= bytes.count else { throw CocoaError(.fileReadCorruptFile) }
            var offset = mdat.upperBound
            for _ in 0..<4 {
                let size = try length(at: offset)
                offset += 4
                guard size > 1, offset + size <= end else { throw CocoaError(.fileReadCorruptFile) }
                XCTAssertEqual(bytes[offset] & 0x1F, 5)
                offset += size
            }
            XCTAssertEqual(offset, end)
        }
    }

    private func exercise(_ receiver: Receiver) async throws {
        let (app, board) = try owner(history: false)
        defer { app.panels.closeAllPreviews() }
        XCTAssertTrue(app.clipboard.write(.text("Unrelated clipboard value")))
        let original = DesignFixture.note()
        var document = EditorDocument(image: original)
        document.commit {
            $0.marks.append(EditorMark(kind: .rect, a: CGPoint(x: 20, y: 50),
                                      b: CGPoint(x: 340, y: 140), ink: .red, weight: 8))
        }
        let edited = try XCTUnwrap(document.flattened())
        XCTAssertNotEqual(edited.outputPNG(), original.outputPNG())
        for image in [original, edited] {
            app.receive(image, on: nil, restriction: nil)
            let id = try XCTUnwrap(app.panels.previewIDs.first)
            if let file = try await drop(id, to: receiver, app: app, board: board) {
                XCTAssertEqual(file.pathExtension, "png")
                let bytes = try Data(contentsOf: file)
                XCTAssertEqual(bytes, image.outputPNG())
                let decoded = try XCTUnwrap(ComparisonPixels.decode(bytes))
                let expected = try XCTUnwrap(StillFormat.pixels(of: image))
                XCTAssertEqual(decoded.width, expected.width)
                XCTAssertEqual(decoded.height, expected.height)
            }
        }
        for format in [RecordingFormat.mov, .mp4, .gif] {
            let clip = try await (format == .mp4 ? mp4Fixture() : fixture(sandbox(), format: format))
            let id = try await show(clip, app: app)
            if let file = try await drop(id, to: receiver, app: app, board: board) {
                try await verifyMovie(file, original: clip)
            }
        }
    }

    func testImmediateCopyIntoLocalInbox() async throws { try await exercise(.immediate) }
    func testDeferredCopyAfterPreviewCloses() async throws { try await exercise(.delayed) }
    func testRejectionLeavesInboxEmptyAndPreviewUsable() async throws { try await exercise(.rejected) }
}

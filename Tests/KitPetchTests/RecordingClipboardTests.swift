import AppKit
import AVFoundation
import XCTest
@testable import KitPetch

private extension WorkflowBoard {
    var file: URL? { pasteboardItems?.first?.string(forType: .fileURL).flatMap(URL.init(string:)) }
}

/// Local, silent recordings, an isolated store and no desktop or system pasteboard.
final class RecordingClipboardTests: XCTestCase {
    private let files = FileManager.default
    private let board = WorkflowBoard()
    private var directory: URL!

    override func setUpWithError() throws {
        directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try files.removeItem(at: directory)
    }

    @MainActor private func controller(history: Bool = true, paused: Bool = false) throws -> AppController {
        let suite = "RecordingClipboardTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        var prefs = Preferences()
        prefs.completeOnboarding(history: history)
        prefs.paused = paused
        prefs.save(defaults)
        let store = HistoryStore(directory: directory, days: 30)
        let service = ClipboardService(board: board, foreground: { nil }, destination: { nil })
        let owner = AppController(defaults: defaults, store: store, clipboard: service)
        owner.onToast = { _ in }
        return owner
    }

    private func recording(_ format: RecordingFormat = .gif) async throws -> (RecordingClip, RecordingScratch) {
        let source = try RecordingScratch(format: format, base: directory)
        let size = try RecordingSize(points: CGSize(width: 96, height: 64), scale: 1, format: format)
        let gif = format == .gif ? try RecordingGIF(url: source.url, width: 96, height: 64) : nil
        let movie = format == .mov ? try MotionJPEG(url: source.url, size: size) : nil
        for (i, color) in [UInt32(0xffff0000), 0xff0000ff].enumerated() {
            var result: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, 96, 64, kCVPixelFormatType_32BGRA, nil, &result), noErr)
            let pixels = try XCTUnwrap(result)
            CVPixelBufferLockBaseAddress(pixels, [])
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)).assumingMemoryBound(to: UInt32.self)
            base.initialize(repeating: color, count: CVPixelBufferGetDataSize(pixels) / 4)
            CVPixelBufferUnlockBaseAddress(pixels, [])
            let time = CMTime(value: Int64(i), timescale: 1)
            try gif?.append(pixels, at: time)
            if let movie {
                var description: CMVideoFormatDescription?
                var sample: CMSampleBuffer?
                var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
                XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels,
                    formatDescriptionOut: &description), noErr)
                XCTAssertEqual(CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixels,
                    formatDescription: try XCTUnwrap(description), sampleTiming: &timing, sampleBufferOut: &sample), noErr)
                try movie.append(XCTUnwrap(sample), at: time)
            }
        }
        let end = CMTime(value: 2, timescale: 1)
        try gif?.finish(at: end)
        if let movie {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                do { try movie.movie.finish(at: end) { c.resume(with: $0) } }
                catch { c.resume(throwing: error) }
            }
        }
        let clip = try await RecordingClip.load(url: source.url, format: format)
        return (clip, source)
    }

    @MainActor func testRecordingAppearsWithoutOverwritingClipboardAndLatestEditSurvivesDismissal() async throws {
        let owner = try controller()
        let (clip, source) = try await recording(.mov)
        let item = RecordingClipboard(owner: owner, excluded: false)
        let original = RecordingFrameEdit(sourceSize: clip.size)
        XCTAssertTrue(owner.clipboard.write(.text("Keep me")))
        let generation = board.changeCount
        item.update(clip: clip, range: clip.fullRange, frameEdit: original, source: source)
        XCTAssertTrue(item.hasHistory)
        XCTAssertFalse(item.isUpdating)
        XCTAssertEqual(board.changeCount, generation)
        let first = try XCTUnwrap(owner.store.records.first)
        let oldURL = try XCTUnwrap(owner.store.managedRecordingURL(for: first))
        XCTAssertEqual(try Data(contentsOf: oldURL), try Data(contentsOf: source.url))
        item.copy()
        XCTAssertEqual(board.file, oldURL)
        let edit = RecordingFrameEdit(sourceSize: clip.size, crop: CGRect(x: 16, y: 0, width: 64, height: 64),
                                      outputSize: CGSize(width: 32, height: 32))
        item.update(clip: clip, range: 0...0.5, frameEdit: original, source: source)
        item.update(clip: clip, range: 0.5...1.75, frameEdit: edit, source: source)
        XCTAssertTrue(item.isUpdating)
        item.retire()
        XCTAssertGreaterThan(owner.pendingRecordingUpdates, 0)
        await item.waitForUpdate()
        XCTAssertFalse(item.isUpdating)
        XCTAssertEqual(owner.pendingRecordingUpdates, 0)
        XCTAssertEqual(owner.store.records.map(\.id), [first.id])
        let newURL = try XCTUnwrap(board.file)
        XCTAssertEqual(owner.store.content(first.id), .files([newURL]))
        XCTAssertFalse(files.fileExists(atPath: oldURL.path))
        let edited = try await RecordingClip.load(url: newURL, format: .mov)
        XCTAssertEqual(edited.size, edit.outputSize)
        XCTAssertEqual(edited.duration, 1.25, accuracy: 0.01)
    }

    @MainActor func testLaterCopyWinsDuringExportAndSaveCancelsPendingReplacement() async throws {
        let owner = try controller()
        let (clip, source) = try await recording()
        let item = RecordingClipboard(owner: owner, excluded: false)
        let frame = RecordingFrameEdit(sourceSize: clip.size)
        item.update(clip: clip, range: clip.fullRange, frameEdit: frame, source: source)
        let id = try XCTUnwrap(owner.store.records.first?.id)
        item.update(clip: clip, range: 0.5...1, frameEdit: frame, source: source)
        item.copy()
        _ = board.clearContents()
        let changed = board.changeCount
        await item.waitForUpdate()
        XCTAssertEqual(board.changeCount, changed)
        item.copy()
        let previous = try XCTUnwrap(board.file)
        let saved = directory.appendingPathComponent("My recording.gif")
        try files.copyItem(at: previous, to: saved)
        item.update(clip: clip, range: 0...1.5, frameEdit: frame, source: source)
        item.saved(to: saved)
        item.retire()
        await item.waitForUpdate()
        XCTAssertEqual(owner.store.content(id), .files([saved]))
        XCTAssertEqual(board.file, saved)
        XCTAssertFalse(files.fileExists(atPath: previous.path))
        owner.store.clear()
        XCTAssertTrue(files.fileExists(atPath: saved.path))
    }

    @MainActor func testExcludedPausedAndDisabledRemainPrivateButCanCopyAfterEditing() async throws {
        for (history, paused, excluded) in [(true, false, true), (true, true, false), (false, false, false)] {
            let owner = try controller(history: history, paused: paused)
            let (clip, source) = try await recording()
            let item = RecordingClipboard(owner: owner, excluded: excluded)
            let frame = RecordingFrameEdit(sourceSize: clip.size)
            let count = board.changeCount
            item.update(clip: clip, range: clip.fullRange, frameEdit: frame, source: source)
            item.update(clip: clip, range: 0.5...1, frameEdit: frame, source: source)
            XCTAssertFalse(item.isUpdating)
            XCTAssertEqual(board.changeCount, count)
            item.copy()
            item.retire()
            await item.waitForUpdate()
            XCTAssertTrue(owner.store.records.isEmpty)
            let url = try XCTUnwrap(board.file)
            XCTAssertNotEqual(url, source.url)
            let copy = try await RecordingClip.load(url: url, format: .gif)
            XCTAssertEqual(copy.duration, 0.5, accuracy: 0.01)
            owner.clipboard.clear()
            XCTAssertFalse(files.fileExists(atPath: url.path))
        }
    }

    @MainActor func testDeletingDuringExportPreventsRecreationByEditsAndSave() async throws {
        let owner = try controller()
        let (clip, source) = try await recording()
        let item = RecordingClipboard(owner: owner, excluded: false)
        let frame = RecordingFrameEdit(sourceSize: clip.size)
        item.update(clip: clip, range: clip.fullRange, frameEdit: frame, source: source)
        item.update(clip: clip, range: 0...1, frameEdit: frame, source: source)
        XCTAssertTrue(owner.store.clear())
        await item.waitForUpdate()
        XCTAssertFalse(item.hasHistory)
        item.update(clip: clip, range: clip.fullRange, frameEdit: frame, source: source)
        let saved = directory.appendingPathComponent("Saved.gif")
        try files.copyItem(at: source.url, to: saved)
        item.saved(to: saved)
        XCTAssertTrue(owner.store.records.isEmpty)
        XCTAssertEqual(board.changeCount, 0)
    }

    @MainActor func testSubstitutedHistoryFileIsNeverCopiedOrDeletedByDraft() async throws {
        let owner = try controller()
        let (clip, source) = try await recording()
        let item = RecordingClipboard(owner: owner, excluded: false)
        let frame = RecordingFrameEdit(sourceSize: clip.size)
        item.update(clip: clip, range: clip.fullRange, frameEdit: frame, source: source)
        let stored = try XCTUnwrap(owner.store.records.first)
        let url = try XCTUnwrap(owner.store.managedRecordingURL(for: stored))
        let replacement = Data("Unrelated file".utf8)
        try replacement.write(to: url, options: .atomic)
        XCTAssertFalse(item.hasHistory)
        item.copy()
        XCTAssertEqual(board.file, source.url)
        item.update(clip: clip, range: 0...0, frameEdit: frame, source: source)
        await item.waitForUpdate()
        XCTAssertEqual(try Data(contentsOf: url), replacement)
    }

    @MainActor func testFailedEditRemovesOnlyStalePrivateCopyAndWarns() async throws {
        let owner = try controller()
        let (clip, source) = try await recording()
        var notices: [String] = []
        owner.onToast = { notices.append($0) }
        let item = RecordingClipboard(owner: owner, excluded: false)
        let frame = RecordingFrameEdit(sourceSize: clip.size)
        item.update(clip: clip, range: clip.fullRange, frameEdit: frame, source: source)
        let old = try XCTUnwrap(owner.store.records.first)
        let url = try XCTUnwrap(owner.store.managedRecordingURL(for: old))
        item.update(clip: clip, range: 0...0, frameEdit: frame, source: source)
        await item.waitForUpdate()
        XCTAssertEqual(owner.pendingRecordingUpdates, 0)
        XCTAssertTrue(owner.store.records.isEmpty)
        XCTAssertFalse(files.fileExists(atPath: url.path))
        XCTAssertTrue(files.fileExists(atPath: source.url.path))
        XCTAssertTrue(notices.last?.contains("已移除") == true)
    }
}

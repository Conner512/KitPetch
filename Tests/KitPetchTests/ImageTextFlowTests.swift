import AppKit
import XCTest
@testable import KitPetch

/// WorkflowBoard transports ordinary NSPasteboardItems entirely in memory.
/// This target never activates an application or posts a keyboard event.
@MainActor private final class ImageTextTarget: ClipboardPasteTarget {
    let name: String? = "Test editor"
    var hasConfirmedFocus = true
    var sameField = true
    var canRestore = true
    var restores = 0
    var received = [String?]()
    let board: WorkflowBoard

    init(_ board: WorkflowBoard) { self.board = board }

    func restore() -> Bool {
        restores += 1
        return canRestore
    }

    func sendIfFocused(unchanged: () -> Bool) -> Bool {
        guard sameField, unchanged() else { return false }
        received.append(board.text)
        return true
    }
}

/// Simulates an OCR engine which can return out of order and ignores cancellation.
@MainActor private final class DeferredText {
    private var blocked = [CheckedContinuation<String, Never>]()
    private(set) var returned = 0
    var waiting: Int { blocked.count }

    func read() async -> String {
        let text = await withCheckedContinuation { blocked.append($0) }
        returned += 1
        return text
    }

    func finish(_ text: String, at index: Int = 0) {
        blocked.remove(at: index).resume(returning: text)
    }

    func drain() { while !blocked.isEmpty { finish("") } }
}

final class ImageTextFlowTests: XCTestCase {
    private let sample = "连接失败：端口无响应\nERR_O0I1 — 192.0.2.17:443"

    private func pixels(_ width: Int = 32) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: 32, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(gray: 0.65, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: 32))
        return try XCTUnwrap(ctx.makeImage())
    }

    private func png(_ width: Int = 32) throws -> Data {
        try XCTUnwrap(StillFormat.pngData(pixels(width), dpi: nil))
    }

    @MainActor private func history(now: @escaping () -> Date = Date.init) -> HistoryStore {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return HistoryStore(directory: folder, days: 1, now: now)
    }

    @MainActor private func waitFor(file: StaticString = #filePath, line: UInt = #line,
                                    _ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "Asynchronous OCR flow timed out", file: file, line: line)
        throw CancellationError()
    }

    @MainActor func testScreenTextCopiesOnlyPlainTextAndDoesNotPaste() async throws {
        let board = WorkflowBoard(), target = ImageTextTarget(board)
        let clipboard = ClipboardService(board: board, foreground: { nil }, destination: { target })
        let original = try png()
        XCTAssertTrue(clipboard.write(.image(original)))
        _ = clipboard.rememberTarget()
        let session = ScreenTextSession { [sample] _ in sample }
        var notices = 0
        session.read(try pixels(), generation: board.changeCount, clipboard: clipboard) { _, warning in
            XCTAssertFalse(warning)
            notices += 1
        }
        try await waitFor { !session.active }
        XCTAssertEqual(notices, 1)
        XCTAssertEqual(board.text, sample)
        let item = try XCTUnwrap(board.pasteboardItems?.first)
        XCTAssertEqual(item.types.filter { $0.rawValue.hasPrefix("public.") }, [.string])
        XCTAssertNil(item.data(forType: .png))
        XCTAssertEqual(target.restores, 0)
        XCTAssertTrue(target.received.isEmpty)
    }

    @MainActor func testScreenSelectionPreservesExactSpacesAndPunctuationOnCopy() async throws {
        let board = WorkflowBoard()
        let clipboard = ClipboardService(board: board, foreground: { nil }, destination: { nil })
        let session = ScreenTextSession { _ in ScreenTextFixture.expected }
        let image = try ScreenTextFixture.fixture(scale: 2, margin: 2, underline: true)
        session.read(image, generation: board.changeCount, clipboard: clipboard) { _, warning in
            XCTAssertFalse(warning)
        }
        try await waitFor { !session.active }
        XCTAssertEqual(board.text, ScreenTextFixture.expected)
    }

    @MainActor func testScreenTextFailureBlankCancellationAndNewCopyPreserveBoard() async throws {
        let board = WorkflowBoard()
        let clipboard = ClipboardService(board: board, foreground: { nil }, destination: { nil })
        XCTAssertTrue(clipboard.write(.text("Original")))
        let initial = board.changeCount
        let image = try pixels()
        for failure in [true, false] {
            let session = ScreenTextSession { _ in
                if failure { throw CocoaError(.fileReadCorruptFile) }
                return " \n\t"
            }
            var warnings = [Bool]()
            session.read(image, generation: initial, clipboard: clipboard) { _, warn in warnings.append(warn) }
            try await waitFor { !session.active }
            XCTAssertEqual(warnings, [failure])
            XCTAssertEqual(board.changeCount, initial)
            XCTAssertEqual(board.text, "Original")
        }

        let gate = DeferredText()
        defer { gate.drain() }
        let session = ScreenTextSession { _ in await gate.read() }
        var notices = 0
        session.read(image, generation: initial, clipboard: clipboard) { _, _ in notices += 1 }
        try await waitFor { gate.waiting == 1 }
        session.cancel()
        gate.finish("Cancelled")
        try await waitFor { gate.returned == 1 }
        XCTAssertEqual(notices, 0)
        XCTAssertEqual(board.changeCount, initial)
        session.read(image, generation: initial, clipboard: clipboard) { _, _ in notices += 1 }
        try await waitFor { gate.waiting == 1 }
        XCTAssertTrue(clipboard.write(.text("Newer copy")))
        let newer = board.changeCount
        gate.finish("Late OCR")
        try await waitFor { !session.active }
        XCTAssertEqual(notices, 1)
        XCTAssertEqual(board.changeCount, newer)
        XCTAssertEqual(board.text, "Newer copy")
    }

    @MainActor func testImageImportKeepsOneOriginalUntilExplicitPasteOrCopy() async throws {
        let name = "KitPetchTests.OCR." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var prefs = Preferences()
        prefs.completeOnboarding(history: true)
        prefs.recognizeImages = true
        prefs.pasteDestination = .activeApp
        prefs.save(defaults)
        let board = WorkflowBoard(), target = ImageTextTarget(board), store = history()
        let clipboard = ClipboardService(board: board, foreground: { nil }, destination: { target })
        let ocr = HistoryImageText { [sample] _ in sample }
        let app = AppController(defaults: defaults, store: store, clipboard: clipboard, imageText: ocr)
        var messages = [String]()
        app.onToast = { messages.append($0) }
        ocr.configure(store: store, enabled: true, excludedSources: [])
        clipboard.onNew = { content, source in
            store.add(content, source: source)
            ocr.sync(with: store)
        }
        clipboard.monitor(enabled: true, excluding: [])
        defer { clipboard.shutdown(); ocr.reset() }
        let image = try png()
        let original = NSPasteboardItem()
        XCTAssertTrue(original.setData(image, forType: .png))
        XCTAssertTrue(board.writeObjects([original]))
        let generation = board.changeCount
        clipboard.poll()
        try await waitFor { ocr.results.count == 1 }
        let record = try XCTUnwrap(store.records.first)
        XCTAssertEqual(ocr.results[record], sample)
        XCTAssertEqual(store.content(record.id), .image(image))
        XCTAssertEqual(board.changeCount, generation)
        XCTAssertEqual(board.pasteboardItems?.first?.data(forType: .png), image)
        XCTAssertNil(board.text)
        XCTAssertEqual(target.restores, 0)
        XCTAssertTrue(target.received.isEmpty)

        app.historyTarget = clipboard.rememberTarget()
        app.useRecognizedText(record, paste: true)
        XCTAssertEqual(board.changeCount, generation)
        try await waitFor { !target.received.isEmpty }
        XCTAssertEqual(target.received, [sample])
        XCTAssertEqual(target.restores, 1)
        XCTAssertEqual(board.text, sample)
        clipboard.poll()
        XCTAssertEqual(store.records, [record])
        XCTAssertEqual(store.content(record.id), .image(image))

        // No verified focus means the user must explicitly choose Copy Text.
        XCTAssertTrue(clipboard.write(.image(image)))
        target.hasConfirmedFocus = false
        app.historyTarget = clipboard.rememberTarget()
        app.useRecognizedText(record, paste: true)
        XCTAssertEqual(board.pasteboardItems?.first?.data(forType: .png), image)
        XCTAssertTrue(messages.last?.contains("复制文字") == true)
        app.useRecognizedText(record, paste: false)
        XCTAssertEqual(board.text, sample)
        XCTAssertEqual(target.received.count, 1)
        XCTAssertEqual(target.restores, 1)
        store.delete(record.id)
        let afterDelete = board.changeCount
        app.useRecognizedText(record, paste: false)
        XCTAssertEqual(board.changeCount, afterDelete)
    }

    @MainActor func testPasteRechecksFocusHistoryAndBoardAfterRestore() async throws {
        enum Change: CaseIterable { case lostField, newCopy, invalidated, restoreFailed }
        let bytes = try png()
        for change in Change.allCases {
            let board = WorkflowBoard(), target = ImageTextTarget(board)
            let service = ClipboardService(board: board, foreground: { nil }, destination: { target })
            XCTAssertTrue(service.write(.image(bytes)))
            _ = service.rememberTarget()
            target.canRestore = change != .restoreFailed
            var valid = true, fallback = 0
            service.pasteConfirmedText(sample, valid: { valid }, fallback: { fallback += 1 })
            switch change {
            case .lostField: target.sameField = false
            case .invalidated: valid = false
            case .newCopy:
                let external = NSPasteboardItem()
                XCTAssertTrue(external.setString("Newer", forType: .string))
                XCTAssertTrue(board.writeObjects([external]))
            case .restoreFailed: break
            }
            let count = board.changeCount
            try await waitFor { fallback == 1 }
            XCTAssertEqual(board.changeCount, count)
            XCTAssertTrue(target.received.isEmpty)
            if change == .newCopy { XCTAssertEqual(board.text, "Newer") }
            else { XCTAssertEqual(board.pasteboardItems?.first?.data(forType: .png), bytes) }
        }
    }

    @MainActor func testEditedRevisionWinsEvenIfOldRecognitionFinishesLast() async throws {
        let gate = DeferredText(), store = history()
        let ocr = HistoryImageText { _ in await gate.read() }
        defer { ocr.reset(); gate.drain() }
        ocr.configure(store: store, enabled: true, excludedSources: [])
        let id = try XCTUnwrap(store.add(.image(try png()), source: "Editor"))
        let first = try XCTUnwrap(store.record(id))
        ocr.sync(with: store)
        try await waitFor { gate.waiting == 1 }
        // Newer clippings do not invalidate an image. An edit still does.
        for i in 0..<6 { store.add(.text("New \(i)"), source: "Editor") }
        ocr.sync(with: store)
        XCTAssertTrue(store.isCurrentAndAccessible(first))
        XCTAssertTrue(store.replaceImage(id: id, png: try png(60)))
        let edited = try XCTUnwrap(store.record(id))
        XCTAssertNotEqual(first, edited)
        ocr.sync(with: store)
        try await waitFor { gate.waiting == 2 }
        for i in 0..<6 { store.add(.text("New \(i)"), source: "Editor") }
        ocr.sync(with: store)
        XCTAssertEqual(store.records.last, edited)
        gate.finish("Redacted", at: 1)
        try await waitFor { ocr.results[edited] == "Redacted" }
        gate.finish("Private original")
        try await waitFor { gate.returned == 2 }
        XCTAssertEqual(ocr.results, [edited: "Redacted"])
    }

    @MainActor func testClearingExpiryExclusionAndDisableInvalidateSavedAndPendingText() async throws {
        enum Removal: CaseIterable { case delete, clear, expire, exclude, disable, reset }
        for removal in Removal.allCases {
            var time = Date(timeIntervalSince1970: 1_800_000_000)
            let gate = DeferredText(), store = history(now: { time })
            let ocr = HistoryImageText { _ in await gate.read() }
            defer { ocr.reset(); gate.drain() }
            ocr.configure(store: store, enabled: true, excludedSources: [])
            let source = "前台 · Example"
            let a = try XCTUnwrap(store.add(.image(try png(42)), source: source))
            ocr.sync(with: store)
            try await waitFor { gate.waiting == 1 }
            gate.finish("Cached")
            try await waitFor { ocr.results.count == 1 }
            let b = try XCTUnwrap(store.add(.image(try png(43)), source: source))
            let second = try XCTUnwrap(store.record(b))
            ocr.sync(with: store)
            try await waitFor { gate.waiting == 1 }
            switch removal {
            case .delete: store.delete(a); store.delete(b)
            case .clear: XCTAssertTrue(store.clear())
            case .expire: time.addTimeInterval(86_401); store.purge()
            case .exclude: ocr.configure(store: store, enabled: true, excludedSources: ["EXAMPLE"])
            case .disable: ocr.configure(store: store, enabled: false, excludedSources: [])
            case .reset: ocr.reset()
            }
            if removal != .reset {
                ocr.sync(with: store)
                ocr.request(second, in: store)
            }
            XCTAssertTrue(ocr.results.isEmpty, "\(removal)")
            gate.finish("Late result")
            try await waitFor { gate.returned == 2 }
            XCTAssertTrue(ocr.results.isEmpty, "\(removal)")
            XCTAssertEqual(gate.waiting, 0, "\(removal)")
        }
    }

    @MainActor func testOCRFailureKeepsImageAndDoesNotBlockTheNextCopy() async throws {
        let store = history()
        let ocr = HistoryImageText { image in
            if image.width == 32 { throw CocoaError(.fileReadCorruptFile) }
            if image.width == 33 { return " \n" }
            return "Next"
        }
        ocr.configure(store: store, enabled: true, excludedSources: [])
        let image = try png()
        let id = try XCTUnwrap(store.add(.image(image), source: "Fixture"))
        ocr.sync(with: store)
        store.add(.image(try png(33)), source: "Fixture")
        ocr.sync(with: store)
        let next = try XCTUnwrap(store.add(.image(try png(34)), source: "Fixture"))
        ocr.sync(with: store)
        let record = try XCTUnwrap(store.record(next))
        try await waitFor { ocr.results[record] == "Next" }
        XCTAssertEqual(ocr.results, [record: "Next"])
        XCTAssertEqual(store.content(id), .image(image))
        XCTAssertEqual(store.records.count, 3)
    }
}

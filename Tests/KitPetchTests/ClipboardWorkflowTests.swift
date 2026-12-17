import AppKit
import XCTest
@testable import KitPetch

final class WorkflowBoard: ClipboardBoard {
    var changeCount = 0
    var pasteboardItems: [NSPasteboardItem]?
    var clipboardAccessNote: String? { nil }
    var text: String? { pasteboardItems?.first?.string(forType: .string) }

    func clearContents() -> Int {
        pasteboardItems = nil
        changeCount += 1
        return changeCount
    }

    func writeObjects(_ objects: [NSPasteboardWriting]) -> Bool {
        guard let items = objects as? [NSPasteboardItem] else { return false }
        pasteboardItems = items
        changeCount += 1
        return true
    }
}

@MainActor private final class WorkflowTarget: ClipboardPasteTarget {
    let name: String? = "Fixture"
    var available = true
    var restores = 0
    var sent = 0
    var onSend: (() -> Void)?

    func restore() -> Bool {
        restores += 1
        return available
    }

    func sendIfFocused(unchanged: () -> Bool) -> Bool {
        guard unchanged() else { return false }
        sent += 1
        onSend?()
        return true
    }
}

final class ClipboardWorkflowTests: XCTestCase {
    private let suite = "KitPetchTests.Workflow." + UUID().uuidString
    private var defaults: UserDefaults!
    private var directory: URL!
    private let day = 86_400.0

    override func setUpWithError() throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        var prefs = Preferences()
        prefs.completeOnboarding(history: true)
        prefs.pasteExplained = true
        prefs.save(defaults)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: directory)
    }

    // No app launch, windows, system pasteboard, global shortcuts or real paste target.
    @MainActor private func makeController(board: WorkflowBoard = WorkflowBoard(), target: WorkflowTarget? = nil,
                                           now: @escaping () -> Date = Date.init) -> AppController {
        let prefs = Preferences.load(defaults)
        let store = HistoryStore(directory: directory, days: prefs.days, now: now)
        let clipboard = ClipboardService(board: board, foreground: { nil }, destination: { target })
        let controller = AppController(defaults: defaults, store: store, clipboard: clipboard)
        controller.onToast = { _ in }
        return controller
    }

    @MainActor func testBothHistoryPasteActionsSendOnceOrFallBackToManualPaste() async throws {
        let board = WorkflowBoard(), target = WorkflowTarget()
        let controller = makeController(board: board, target: target)
        var messages: [String] = []
        controller.onToast = { messages.append($0) }
        XCTAssertEqual(controller.prefs.pasteDestination, .activeApp)
        for action in [HistoryAction.paste, .plainText] {
            let text = "Selected \(action)"
            let id = try XCTUnwrap(controller.store.add(.text(text), source: "Fixture"))
            let delivery = expectation(description: text)
            target.onSend = { delivery.fulfill() }
            target.available = true
            controller.historyTarget = controller.clipboard.rememberTarget()
            controller.perform(action, id: id)
            await fulfillment(of: [delivery], timeout: 2)
            XCTAssertEqual(board.text, text)
            XCTAssertTrue(messages.isEmpty)
            XCTAssertNil(controller.historyTarget)

            // Try both a missing target and one which has closed after panel opening.
            target.available = false
            for capture in [false, true] {
                _ = board.clearContents()
                controller.historyTarget = controller.clipboard.rememberTarget(captureFocus: capture)
                controller.perform(action, id: id)
                XCTAssertEqual(board.text, text)
                XCTAssertEqual(messages, ["已复制，请按 ⌘V 粘贴"])
                messages.removeAll()
            }
        }
        XCTAssertEqual(target.restores, 4)
        XCTAssertEqual(target.sent, 2)
        XCTAssertEqual(controller.store.records.count, 2)
    }

    @MainActor func testClipboardModeAndExplicitCopyNeverRestoreEvenWithRememberedTarget() async throws {
        let board = WorkflowBoard(), target = WorkflowTarget()
        let controller = makeController(board: board, target: target)
        var messages: [String] = []
        controller.onToast = { messages.append($0) }
        for destination in [PasteDestination.activeApp, .clipboard] {
            controller.prefs.pasteDestination = destination
            let actions: [HistoryAction] = destination == .clipboard ? [.paste, .plainText, .copy] : [.copy]
            for action in actions {
                let text = "\(destination) \(action)"
                let id = try XCTUnwrap(controller.store.add(.text(text), source: "Fixture"))
                controller.historyTarget = controller.clipboard.rememberTarget()
                controller.perform(action, id: id)
                XCTAssertEqual(board.text, text)
                XCTAssertNil(controller.historyTarget)
                XCTAssertEqual(messages, [action == .copy ? "已复制" : "已复制到剪贴板"])
                messages.removeAll()
            }
        }
        XCTAssertEqual(target.restores, 0)
        XCTAssertEqual(target.sent, 0)
        XCTAssertEqual(makeController().prefs.pasteDestination, .clipboard)
    }

    @MainActor func testRetainedItemsRemainCopyableUntilDeletedOrExpired() throws {
        var time = Date(timeIntervalSince1970: 1_800_000_000)
        let board = WorkflowBoard()
        let controller = makeController(board: board, now: { time })
        let first = try XCTUnwrap(controller.store.add(.text("first"), source: "Fixture"))
        let second = try XCTUnwrap(controller.store.add(.text("second"), source: "Fixture"))
        for n in 1...8 { XCTAssertNotNil(controller.store.add(.text("new \(n)"), source: "Fixture")) }
        XCTAssertTrue(controller.store.matches(first, query: "first"))
        controller.perform(.copy, id: first)
        XCTAssertEqual(board.text, "first")
        let generation = board.changeCount
        controller.perform(.delete, id: first)
        controller.perform(.copy, id: first)
        time.addTimeInterval(31 * day)
        controller.perform(.copy, id: second)
        XCTAssertEqual(board.changeCount, generation)
        XCTAssertEqual(board.text, "first")
    }

    @MainActor func testRetentionShowsCountAndOnlyDeletesAfterConfirmation() async throws {
        var time = Date(timeIntervalSince1970: 1_800_000_000)
        let controller = makeController(now: { time })
        for text in ["older", "old"] { controller.store.add(.text(text), source: "Fixture") }
        time.addTimeInterval(3 * day)
        let kept = try XCTUnwrap(controller.store.add(.text("new"), source: "Fixture"))
        let original = controller.store.records
        var prompts = 0
        for approve in [false, true] {
            controller.changeRetention(days: 3) { _, message in
                prompts += 1
                XCTAssertTrue(message.contains("2 条"))
                XCTAssertTrue(message.contains("3 天"))
                XCTAssertEqual(controller.store.records, original)
                XCTAssertEqual(controller.prefs.days, 30)
                return approve
            }
            XCTAssertEqual(controller.prefs.days, approve ? 3 : 30)
            XCTAssertEqual(Preferences.load(defaults).days, controller.prefs.days)
            XCTAssertEqual(controller.store.records.map(\.id), approve ? [kept] : original.map(\.id))
        }
        XCTAssertEqual(prompts, 2)
        XCTAssertEqual(makeController(now: { time }).store.records.map(\.id), [kept])
    }

    @MainActor func testSafeChangesNeedNoPromptAndPermanentRetentionSurvivesRelaunch() async throws {
        var time = Date(timeIntervalSince1970: 1_800_000_000)
        let controller = makeController(now: { time })
        let id = try XCTUnwrap(controller.store.add(.text("fixture"), source: "Fixture"))
        let unexpected: (String, String) -> Bool = { title, _ in XCTFail(title); return false }
        controller.changeRetention(days: 1, confirm: unexpected)
        XCTAssertEqual(controller.prefs.days, 1)
        controller.changeRetention(days: 7, confirm: unexpected)
        XCTAssertEqual(controller.prefs.days, 7)
        controller.changeRetention(days: 90, confirm: unexpected)
        XCTAssertEqual(controller.prefs.days, 90)
        controller.changeRetention(days: 0, confirm: unexpected)
        time.addTimeInterval(800 * day)
        let reopened = makeController(now: { time })
        XCTAssertEqual(reopened.prefs.days, 0)
        XCTAssertTrue(reopened.store.accessible(id))
    }

    @MainActor func testUnavailableStorageDoesNotCommitNewPreferences() async throws {
        let file = directory.appendingPathComponent("history.sqlite")
        try Data("invalid database".utf8).write(to: file)
        let controller = makeController()
        XCTAssertNil(controller.store.diskBytes)
        let before = controller.prefs
        controller.changeRetention(days: 0) { title, _ in XCTFail(title); return false }
        XCTAssertEqual(controller.prefs, before)
        XCTAssertEqual(Preferences.load(defaults), before)
    }

    @MainActor func testCustomRetentionPersistsWithDefaultPasteDestination() async throws {
        var old = Preferences.load(defaults)
        old.setRetention(days: 58)
        old.history = false
        old.excluded.insert("test.legacy")
        let data = try JSONEncoder().encode(old)
        let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(keys["savedDestination"])
        defaults.set(data, forKey: "preferences.v1")
        let controller = makeController()
        XCTAssertEqual(controller.prefs, old)
        XCTAssertEqual(controller.prefs.days, 58)
        XCTAssertEqual(controller.prefs.pasteDestination, .activeApp)
    }
}

extension ClipboardWorkflowTests {
    @MainActor func testFinderToDiskAndBackUsesURLsAndNeverSendsPasteToTextTarget() throws {
        let board = WorkflowBoard(), target = WorkflowTarget()
        let controller = makeController(board: board, target: target)
        let file = directory.appendingPathComponent("价格 100% #3.png", isDirectory: false)
        let folder = directory.appendingPathComponent("设计稿", isDirectory: true)
        try Data("This is an opaque file, not a bitmap.".utf8).write(to: file)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let refs = [file, folder]
        let service = controller.clipboard
        service.onNew = { [weak controller] content, source in _ = controller?.store.add(content, source: source) }
        service.monitor(enabled: true, excluding: [])
        defer { service.stop() }
        let files: [NSPasteboardItem] = refs.map { url in
            let item = NSPasteboardItem()
            XCTAssertTrue(item.setString(url.absoluteString, forType: .fileURL))
            XCTAssertTrue(item.setString(url.lastPathComponent, forType: .string))
            return item
        }
        XCTAssertTrue(board.writeObjects(files))
        service.poll()
        let record = try XCTUnwrap(controller.store.records.first)
        XCTAssertEqual(controller.store.records.count, 1)
        XCTAssertTrue(record.isFile)
        XCTAssertEqual(controller.store.content(record.id), .files(refs))
        controller.historyTarget = service.rememberTarget()
        controller.perform(.paste, id: record.id)
        XCTAssertEqual(target.restores, 0)
        XCTAssertEqual(target.sent, 0)
        XCTAssertEqual(board.pasteboardItems?.compactMap { $0.string(forType: .fileURL) }, refs.map(\.absoluteString))
        XCTAssertNil(board.text)
        service.poll()
        XCTAssertEqual(controller.store.records, [record])
        let count = board.changeCount
        controller.perform(.plainText, id: record.id)
        XCTAssertEqual(board.changeCount, count)
        controller.perform(.delete, id: record.id)
        XCTAssertTrue(FileReferences.available(refs))
        XCTAssertTrue(controller.store.records.isEmpty)
    }

    func testFileURLValidationAndFilenameEncoding() throws {
        for raw in ["https://example.invalid/a", "file:relative", "file://host/file",
                    "file:///tmp/a?param=1", "file:///tmp/a#b", "file:///tmp/a%00b",
                    "file:///tmp/a%2fb", "file:///tmp/%2e%2e/f", "file:////server/share",
                    "file:///tmp/bad%3", "file://user@localhost/file", "file:///tmp/%FF"] {
            XCTAssertNil(FileReferences.parse(raw), raw)
        }
        let folder = try XCTUnwrap(FileReferences.parse("file://localhost/tmp/"))
        XCTAssertEqual(folder.path, "/tmp")
        XCTAssertTrue(folder.hasDirectoryPath)
        let url = folder.appendingPathComponent("合并 #100%+abc&!? [a].pdf", isDirectory: false)
        let data = try XCTUnwrap(FileReferences.encode([folder, url]))
        let decoded = try XCTUnwrap(FileReferences.decode(data))
        XCTAssertEqual(decoded, [folder, url])
        XCTAssertEqual(FileReferences.name(decoded[1]), "合并 #100%+abc&!? [a].pdf")
        XCTAssertNil(FileReferences.decode(Data("[]".utf8)))
        XCTAssertNil(FileReferences.decode(Data("[\"file:///tmp/a\",\"https://example.invalid\"]".utf8)))
        XCTAssertNil(FileReferences.encode([]))
        XCTAssertNil(FileReferences.encode(Array(repeating: url, count: FileReferences.maxCount + 1)))
    }
}

import AppKit
import XCTest
@testable import KitPetch

/// Synthetic, in-process destinations only. No AX queries, general pasteboard,
/// posts to another app or calls to the user's history.
@MainActor private final class MergeTarget: ClipboardPasteTarget {
    let name: String? = "Test"
    var hasConfirmedFocus = true
    var sameField = true
    var canRestore = true
    var restores = 0
    var deliveries = 0
    var onRestore: () -> Void = {}
    var matchesFocus: () -> Bool = { true }
    var onPaste: () -> Void = {}

    func restore() -> Bool {
        restores += 1
        if canRestore { onRestore() }
        return canRestore
    }

    func sendIfFocused(unchanged: () -> Bool) -> Bool {
        guard sameField, matchesFocus(), unchanged() else { return false }
        deliveries += 1
        onPaste()
        return true
    }
}

@MainActor
final class HistoryTextSelectionTests: XCTestCase {
    private final class Clock { var date = Date() }
    private let clock = Clock()
    private let board = WorkflowBoard()
    private let target = MergeTarget()

    private func makeController(recordLimit: Int = 100) throws -> AppController {
        let suite = "KitPetch.MergeTests." + UUID().uuidString
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        var prefs = Preferences()
        prefs.completeOnboarding(history: true)
        prefs.pasteExplained = true
        prefs.setRetention(days: 1)
        prefs.save(defaults)
        let db = HistoryStore(directory: dir, days: prefs.days, now: { [clock] in clock.date },
                              recordLimit: recordLimit)
        let service = ClipboardService(board: board, foreground: { nil }, destination: { [target] in target })
        let controller = AppController(defaults: defaults, store: db, clipboard: service)
        controller.onToast = { _ in }
        service.onNew = { _, _ in XCTFail("Internal copy reimported") }
        service.monitor(enabled: true, excluding: [])
        controller.historyTarget = service.rememberTarget()
        return controller
    }

    private func add(_ value: ClipContent, to db: HistoryStore) throws -> ClipRecord {
        let id = try XCTUnwrap(db.add(value, source: "Fixture"))
        return try XCTUnwrap(db.record(id))
    }

    private func makeABC(_ db: HistoryStore, middle: String = "B") throws -> [ClipRecord] {
        Array(try ["C", middle, "A"].map { try add(.text($0), to: db) }.reversed())
    }

    func testSingleLinePasteOnlyRemovesCRAndLFForThisDelivery() async throws {
        _ = NSApplication.shared
        let app = try makeController()
        let raw = " https://ex\r\nample.org/\npa\rth\r\n\n  \t\\n\\r👋\u{2028}\u{2029} "
        let line = " https://example.org/path  \t\\n\\r👋\u{2028}\u{2029} "
        let item = try add(.text(raw), to: app.store)
        let input = NSTextView(frame: NSRect(x: 0, y: 0, width: 460, height: 120))
        input.string = "前后"
        input.setSelectedRange(NSRange(location: 1, length: 0))
        let pasted = expectation(description: "One explicit paste at insertion point")
        target.onPaste = { [board] in
            if let text = board.text { input.insertText(text, replacementRange: input.selectedRange()) }
            pasted.fulfill()
        }
        app.perform(.pasteSingleLine, id: item.id)
        XCTAssertEqual(board.changeCount, 0)
        await fulfillment(of: [pasted], timeout: 2)
        XCTAssertEqual(input.string, "前" + line + "后")
        XCTAssertEqual(board.text, line)
        XCTAssertEqual(target.deliveries, 1)
        app.clipboard.poll()
        XCTAssertEqual(app.store.records, [item])
        XCTAssertEqual(app.store.content(item.id), .text(raw))
        app.prefs.pasteDestination = .clipboard
        for action in [HistoryAction.paste, .plainText, .copy] {
            app.perform(action, id: item.id)
            XCTAssertEqual(board.text, raw)
        }
        XCTAssertEqual(HistoryAction.primary(for: item), .paste)
    }

    func testSingleLineRejectsEmptyResultAndNonTextWithoutWriting() throws {
        let app = try makeController()
        let breaks = try add(.text("\r\n\n\r"), to: app.store)
        let image = try add(.image(try XCTUnwrap(DesignFixture.note().outputPNG())), to: app.store)
        let file = try add(.files([FileManager.default.temporaryDirectory]), to: app.store)
        let saved = app.store.records
        for item in [breaks, image, file] { app.perform(.pasteSingleLine, id: item.id) }
        XCTAssertEqual(board.changeCount, 0)
        XCTAssertEqual(target.restores, 0)
        XCTAssertEqual(app.store.records, saved)
        XCTAssertEqual(app.historyTarget, target.name)
    }

    func testSingleLineCopyPreferenceAndUnconfirmedFocusNeverPostKeys() throws {
        let app = try makeController()
        let item = try add(.text(" \n\t\r "), to: app.store)
        target.hasConfirmedFocus = false
        app.perform(.pasteSingleLine, id: item.id)
        XCTAssertEqual(board.text, " \t ")
        target.hasConfirmedFocus = true
        app.historyTarget = app.clipboard.rememberTarget()
        app.prefs.pasteDestination = .clipboard
        let other = try add(.text("文\r\n本"), to: app.store)
        let template = try XCTUnwrap(app.store.saveTemplate(other.id, name: "测试"))
        app.perform(.pasteSingleLine, id: template)
        XCTAssertEqual(board.text, "文本")
        XCTAssertEqual(app.store.content(template), .text("文\r\n本"))
        XCTAssertEqual(target.restores, 0)
    }

    func testSingleLineRechecksTheSourceRevisionBeforeWriting() async throws {
        let app = try makeController()
        let item = try add(.text("foo\nbar"), to: app.store)
        let rejected = expectation(description: "Stale source")
        app.onToast = { message in
            XCTAssertTrue(message.contains("重新选择"))
            rejected.fulfill()
        }
        app.perform(.pasteSingleLine, id: item.id)
        app.store.delete(item.id)
        await fulfillment(of: [rejected], timeout: 2)
        XCTAssertEqual(board.changeCount, 0)
        XCTAssertEqual(target.deliveries, 0)
    }

    func testTapOrderAcrossSearchRemovalAndCancel() throws {
        let app = try makeController()
        let db = app.store
        let long = String(repeating: "测试👋", count: 350) + "\n\n尾行  \r\n"
        let rows = try makeABC(db, middle: long)
        XCTAssertEqual(rows, db.records)
        var draft = HistoryTextSelection()
        XCTAssertTrue(draft.isValid(in: db))
        XCTAssertNil(draft.text(in: db))
        XCTAssertTrue(draft.toggle(rows[2], in: db))
        XCTAssertTrue(db.matches(rows[0].id, query: "A"))
        XCTAssertTrue(draft.toggle(rows[0], in: db))
        XCTAssertTrue(db.matches(rows[1].id, query: "尾行"))
        XCTAssertTrue(draft.toggle(rows[1], in: db))
        XCTAssertEqual(rows.map { draft.position(of: $0) }, [2, 3, 1])
        XCTAssertEqual(draft.text(in: db), "C\nA\n" + long)
        XCTAssertTrue(draft.toggle(rows[0], in: db))
        XCTAssertEqual(rows.map { draft.position(of: $0) }, [nil, 2, 1])
        XCTAssertTrue(draft.toggle(rows[0], in: db))
        XCTAssertEqual(draft.text(in: db), "C\n" + long + "\nA")
        draft.clear()
        XCTAssertTrue(draft.records.isEmpty)
        XCTAssertEqual(db.records, rows)
        XCTAssertEqual(board.changeCount, 0)
        XCTAssertEqual(target.restores, 0)
    }

    func testRejectMixedDuplicateTemplateEmptyAndRevisedRows() throws {
        let app = try makeController()
        let db = app.store
        let item = try add(.text("A"), to: db)
        let png = try XCTUnwrap(DesignFixture.note().outputPNG())
        let image = try add(.image(png), to: db)
        let file = try add(.files([FileManager.default.temporaryDirectory]), to: db)
        let favourite = try XCTUnwrap(db.saveTemplate(item.id, name: "Fixture"))
        let template = try XCTUnwrap(db.record(favourite))
        var draft = HistoryTextSelection()
        for other in [image, file, template] {
            XCTAssertFalse(draft.toggle(other, in: db))
            XCTAssertFalse(app.mergeHistoryText([item, other]))
        }
        XCTAssertFalse(app.mergeHistoryText([]))
        XCTAssertFalse(app.mergeHistoryText([item, item]))
        XCTAssertTrue(draft.toggle(item, in: db))
        let refreshed = try add(.text("A"), to: db)
        XCTAssertEqual(refreshed.id, item.id)
        XCTAssertNotEqual(refreshed, item)
        XCTAssertFalse(draft.isValid(in: db))
        XCTAssertFalse(app.mergeHistoryText(draft.records))
        XCTAssertEqual(board.changeCount, 0)
        XCTAssertEqual(target.restores, 0)
    }

    func testExpiredAndDeletedRowsRejectWholeDraft() throws {
        let app = try makeController()
        let db = app.store
        let rows = try makeABC(db)
        var messages = [String]()
        app.onToast = { messages.append($0) }
        db.delete(rows[1].id)
        XCTAssertFalse(app.mergeHistoryText([rows[0], rows[1]]))
        clock.date.addTimeInterval(86_401)
        XCTAssertFalse(app.mergeHistoryText([rows[0]]))
        XCTAssertEqual(messages.count, 2)
        XCTAssertTrue(messages.allSatisfy { $0.contains("重新选择") })
        XCTAssertEqual(target.restores, 0)
        XCTAssertEqual(board.changeCount, 0)
    }

    func testMergeIncludesOlderRetainedRowsAcrossSearch() throws {
        let app = try makeController()
        app.prefs.pasteDestination = .clipboard
        let rows = try makeABC(app.store)
        for n in 1...8 { _ = try add(.text("new \(n)"), to: app.store) }
        XCTAssertTrue(app.store.matches(rows[2].id, query: "C"))
        XCTAssertTrue(app.mergeHistoryText(rows))
        XCTAssertEqual(board.text, "A\nB\nC")
        XCTAssertEqual(target.restores, 0)
    }

    func testOriginalOrderAndExactTextDeliveredOnceWithoutReimport() async throws {
        let app = try makeController()
        let middle = "\t版本  \n\n报错\n"
        let rows = try makeABC(app.store, middle: middle)
        let delivery = expectation(description: "One paste")
        target.onPaste = { delivery.fulfill() }
        XCTAssertTrue(app.mergeHistoryText([rows[2], rows[0], rows[1]]))
        XCTAssertNil(app.historyTarget)
        XCTAssertEqual(board.changeCount, 0)
        await fulfillment(of: [delivery], timeout: 2)
        XCTAssertEqual(board.text, "C\nA\n" + middle)
        XCTAssertEqual(board.pasteboardItems?.count, 1)
        XCTAssertEqual(Set(board.pasteboardItems?.first?.types ?? []), [.string, .init("app.kitpetch.internal-copy")])
        board.changeCount += 1
        app.clipboard.poll()
        XCTAssertEqual(app.store.records, rows)
        XCTAssertEqual(target.deliveries, 1)
        XCTAssertEqual(target.restores, 1)
    }

    func testInvalidationBetweenRestoreAndPasteNeverWritesPartialText() async throws {
        let app = try makeController()
        let rows = try makeABC(app.store)
        for change in ["restore", "field", "board", "delete"] {
            let warned = expectation(description: change)
            app.onToast = { message in
                if change == "delete" { XCTAssertTrue(message.contains("重新选择")) }
                warned.fulfill()
            }
            target.canRestore = change != "restore"
            target.sameField = change != "field"
            app.historyTarget = app.clipboard.rememberTarget()
            XCTAssertTrue(app.mergeHistoryText(rows))
            if change == "delete" { app.store.delete(rows[1].id) }
            if change == "board" { board.changeCount += 1 }
            let generation = board.changeCount
            await fulfillment(of: [warned], timeout: 2)
            XCTAssertEqual(board.changeCount, generation)
            XCTAssertNil(board.text)
            XCTAssertEqual(target.deliveries, 0)
        }
    }

    func testCopyPreferenceAndMissingFocusNeverPostKeys() throws {
        let app = try makeController()
        let rows = try makeABC(app.store)
        target.hasConfirmedFocus = false
        XCTAssertTrue(app.mergeHistoryText(rows))
        XCTAssertEqual(board.text, "A\nB\nC")
        target.hasConfirmedFocus = true
        app.historyTarget = app.clipboard.rememberTarget()
        app.prefs.pasteDestination = .clipboard
        XCTAssertTrue(app.mergeHistoryText(rows.reversed()))
        XCTAssertEqual(board.text, "C\nB\nA")
        XCTAssertEqual(target.restores, 0)
        XCTAssertEqual(app.store.records, rows)
    }

    func testSampledColorUsesTextHistoryAndHonoursExclusions() throws {
        let app = try makeController()
        let png = try XCTUnwrap(DesignFixture.note().outputPNG())
        let image = try add(.image(png), to: app.store)
        let ref = ShotReference(id: image.id)
        XCTAssertTrue(app.copySampledColor("#F2F1EE", reference: ref, containsExcludedSource: false))
        XCTAssertEqual(board.text, "#F2F1EE")
        app.clipboard.poll()
        let saved = app.store.records
        XCTAssertEqual(saved.count, 2)
        XCTAssertEqual(saved.last, image)
        guard let item = saved.first, item.isText, case .text("#F2F1EE")? = app.store.content(item.id)
            else { return XCTFail("Expected an ordinary text record") }
        XCTAssertTrue(app.copySampledColor("#112233", reference: ShotReference(id: nil, excluded: true),
                                          containsExcludedSource: false))
        XCTAssertTrue(app.copySampledColor("#123456", reference: ref, containsExcludedSource: true))
        app.prefs.paused = true
        XCTAssertTrue(app.copySampledColor("#ABCDEF", reference: ref, containsExcludedSource: false))
        XCTAssertEqual(board.text, "#ABCDEF")
        XCTAssertEqual(app.store.records, saved)
        guard case let .image(original)? = app.store.content(image.id) else { return XCTFail("Missing image") }
        XCTAssertEqual(original, png)
        app.store.delete(image.id)
        XCTAssertFalse(app.copySampledColor("#000000", reference: ref, containsExcludedSource: false))
        XCTAssertEqual(board.text, "#ABCDEF")
    }

    func testSampledColorCannotDisplaceTheOpenImage() throws {
        for limit in [5, 100] {
            let app = try makeController(recordLimit: limit)
            let png = try XCTUnwrap(DesignFixture.note().outputPNG())
            let image = try add(.image(png), to: app.store)
            for number in 1...4 { _ = try add(.text(String(number)), to: app.store) }
            let saved = app.store.records
            XCTAssertTrue(app.copySampledColor("#123DEF", reference: ShotReference(id: image.id),
                                              containsExcludedSource: false))
            XCTAssertEqual(board.text, "#123DEF")
            if limit == saved.count {
                XCTAssertEqual(app.store.records, saved)
            } else {
                let added = try XCTUnwrap(app.store.records.first)
                XCTAssertEqual(app.store.content(added.id), .text("#123DEF"))
                XCTAssertEqual(Array(app.store.records.dropFirst()), saved)
            }
            XCTAssertTrue(app.store.isCurrentAndAccessible(image))
        }
    }

    // Real AppKit editing objects, but offscreen. The destination adapter
    // replaces the cross-process activation and key event only. This test
    // must not claim to exercise AX or post a key to another app.
    func testNativeTextViewAndFieldEditorKeepTheirInsertionPoints() async throws {
        _ = NSApplication.shared
        let app = try makeController()
        let rows = try makeABC(app.store)
        for useFieldEditor in [false, true] {
            let label = useFieldEditor ? "NSTextField" : "NSTextView"
            let frame = NSRect(x: 0, y: 0, width: 460, height: 120)
            let window = NSWindow(contentRect: frame, styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let input: NSTextView
            if useFieldEditor {
                let field = NSTextField(frame: frame)
                field.usesSingleLineMode = false
                field.cell?.wraps = true
                field.stringValue = "前后"
                window.contentView = field
                _ = window.makeFirstResponder(field)
                input = try XCTUnwrap(field.currentEditor() as? NSTextView)
            } else {
                input = NSTextView(frame: frame)
                input.isRichText = false
                input.string = "前后"
                window.contentView = input
                XCTAssertTrue(window.makeFirstResponder(input))
            }
            input.setSelectedRange(NSRange(location: 1, length: 0))
            let expected = expectation(description: label)
            let canShowFixture = NSScreen.screens.isEmpty
            if canShowFixture {
                window.orderFrontRegardless()
                window.makeKey()
                target.onRestore = { [weak window] in window?.makeKey() }
            }
            target.matchesFocus = { [weak window, weak input] in
                window?.firstResponder === input && input?.selectedRange() == NSRange(location: 1, length: 0)
            }
            target.onPaste = { [weak input, board] in
                if let text = board.text { input?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0)) }
                expected.fulfill()
            }
            app.historyTarget = app.clipboard.rememberTarget()
            if canShowFixture {
                // Drive the production AppController -> panel -> callback
                // path without ever asking for the system pasteboard.
                let size = NSSize(width: 1024, height: HistoryPanelView.idealHeight)
                let panel = KeyPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                                     backing: .buffered, defer: false)
                panel.isReleasedWhenClosed = false
                app.panel = panel
                app.refreshPanel()
                panel.orderFrontRegardless()
                panel.makeKey()
                panel.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(160))
                let headerY = size.height - HistoryPanelView.headerHeight / 2
                func row(_ index: Int) -> CGFloat {
                    size.height - HistoryPanelView.headerHeight - HistoryPanelLayout.rowHeight / 2
                        - CGFloat(index) * (HistoryPanelLayout.rowHeight + HistoryPanelLayout.rowSpacing)
                }
                for (x, y): (CGFloat, CGFloat) in [(900, headerY), (120, row(2)), (120, row(0)),
                                                  (120, row(1)), (960, 39)] {
                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y),
                            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                            windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                        panel.sendEvent(event)
                    }
                    try await Task.sleep(for: .milliseconds(60))
                }
                XCTAssertNil(app.panel)
                XCTAssertFalse(panel.isVisible)
            } else {
                XCTAssertTrue(app.mergeHistoryText([rows[2], rows[0], rows[1]]))
            }
            await fulfillment(of: [expected], timeout: 2)
            XCTAssertEqual(input.string, "前C\nA\nB后", label)
            XCTAssertEqual(input.selectedRange(), NSRange(location: 6, length: 0))
            XCTAssertTrue(window.firstResponder === input)
        }
        XCTAssertEqual(target.restores, 2)
        XCTAssertEqual(target.deliveries, 2)
        XCTAssertEqual(app.store.records, rows)
    }
}

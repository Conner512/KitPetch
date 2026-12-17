import AppKit
import SwiftUI
import XCTest
@testable import KitPetch

/// Real unbound AppKit items, in-memory transport. Never opens .general or
/// invokes Accessibility, application activation, or a real keyboard event.
private final class MemoryClipboard: ClipboardBoard {
    var changeCount = 0
    var clipboardAccessNote: String?
    var writable = true
    var rejectNextWrite = false
    var readCount = 0
    var localWrites = 0
    var boardTypes: [NSPasteboard.PasteboardType] = []
    var legacyPaths: [String]?
    var legacyReads = 0
    var changeOnLegacyRead = false
    var legacyFilePaths: [String]? {
        legacyReads += 1
        if changeOnLegacyRead { changeCount += 1 }
        return legacyPaths
    }
    private var items: [NSPasteboardItem] = []
    var pasteboardItems: [NSPasteboardItem]? {
        readCount += 1
        return items
    }

    @discardableResult func clearContents() -> Int {
        boardTypes = []
        legacyPaths = nil
        items = []
        changeCount += 1
        return changeCount
    }

    func prepareLocalWrite() -> Int {
        localWrites += 1
        return clearContents()
    }

    func writeObjects(_ objects: [NSPasteboardWriting]) -> Bool {
        if rejectNextWrite { rejectNextWrite = false; return false }
        guard writable, let values = objects as? [NSPasteboardItem] else { return false }
        changeCount += 1
        items = values
        return true
    }

    func publish(_ items: NSPasteboardItem...) {
        clearContents()
        XCTAssertTrue(writeObjects(items))
    }

    func item(_ text: String, marker: String? = nil) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        XCTAssertTrue(item.setString(text, forType: .string))
        if let marker {
            XCTAssertTrue(item.setString("1", forType: .init(marker)))
        }
        return item
    }

    func rich(_ text: String) -> NSPasteboardItem {
        let item = self.item(text)
        XCTAssertTrue(item.setString("<strong>\(text)</strong>", forType: .html))
        return item
    }
}

@MainActor
private final class TestDestination: ClipboardPasteTarget {
    let name: String? = "Test"
    var canRestore = true
    var sameFocus = true
    var attempts = 0
    var sent = 0

    func restore() -> Bool { canRestore }
    func sendIfFocused(unchanged: () -> Bool) -> Bool {
        attempts += 1
        guard sameFocus, unchanged() else { return false }
        sent += 1
        return true
    }
}

final class ClipboardServiceTests: XCTestCase {
    @MainActor func testDirectPlainPasteCapturesCurrentTargetAndRestoresOnlyItsOwnFormats() async throws {
        let board = MemoryClipboard()
        let previous = TestDestination(), current = TestDestination()
        var front = previous
        let service = ClipboardService(board: board, foreground: { nil }, destination: { front })
        var received: [ClipContent] = []
        service.onNew = { content, _ in received.append(content) }
        service.monitor(enabled: true, excluding: [])
        defer { service.stop() }
        _ = service.rememberTarget()
        front = current
        let text = "  中文\n\tsecond line  "
        board.publish(board.rich(text))
        service.pastePlainText { XCTFail("Should send once") }
        XCTAssertEqual(received, [.text(text)])
        let plain = try XCTUnwrap(board.pasteboardItems?.first)
        XCTAssertEqual(plain.string(forType: .string), text)
        XCTAssertFalse(plain.types.contains(.html))
        XCTAssertTrue(plain.types.contains(.init("app.kitpetch.internal-copy")))
        try await Task.sleep(for: .milliseconds(1250))
        XCTAssertEqual(previous.attempts, 0)
        XCTAssertEqual(current.sent, 1)
        let restored = try XCTUnwrap(board.pasteboardItems?.first)
        XCTAssertEqual(restored.string(forType: .html), "<strong>\(text)</strong>")
        XCTAssertEqual(restored.string(forType: .string), text)
        service.poll()
        XCTAssertEqual(received, [.text(text)])
    }

    @MainActor func testQuitAndBlockedRepeatRetireOnlyTheTemporaryPlainCopy() async throws {
        let board = MemoryClipboard()
        let target = TestDestination()
        var front = ClipboardForeground(pid: 1, bundleID: "test.app", name: nil)
        let service = ClipboardService(board: board, foreground: { front }, destination: { target })
        service.monitor(enabled: false, excluding: ["app.blocked"])
        for quit in [true, false] {
            board.publish(board.rich("keep"))
            service.pastePlainText { XCTFail("Cancelled") }
            XCTAssertFalse(try XCTUnwrap(board.pasteboardItems?.first).types.contains(.html))
            if quit {
                service.shutdown()
            } else {
                front = ClipboardForeground(pid: 2, bundleID: "app.blocked", name: nil)
                service.pastePlainText { XCTFail("Blocked") }
            }
            XCTAssertEqual(board.pasteboardItems?.first?.string(forType: .html), "<strong>keep</strong>")
        }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(target.sent, 0)
    }

    @MainActor func testPlainPasteNeverRestoresAfterNewCopyOrChangedOwnership() async throws {
        let board = MemoryClipboard(), tampered = MemoryClipboard()
        let target = TestDestination()
        let a = ClipboardService(board: board, foreground: { nil }, destination: { target })
        let b = ClipboardService(board: tampered, foreground: { nil }, destination: { target })
        board.publish(board.rich("first"))
        tampered.publish(tampered.rich("second"))
        a.pastePlainText { XCTFail("Unexpected fallback") }
        b.pastePlainText { XCTFail("Unexpected fallback") }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(target.sent, 2)
        board.publish(board.item("newer external copy"))
        let id = NSPasteboard.PasteboardType("app.kitpetch.internal-copy")
        XCTAssertTrue(try XCTUnwrap(tampered.pasteboardItems?.first).setString("different", forType: id))
        let newCount = board.changeCount, oldCount = tampered.changeCount
        try await Task.sleep(for: .milliseconds(950))
        XCTAssertEqual(board.changeCount, newCount)
        XCTAssertEqual(board.pasteboardItems?.first?.string(forType: .string), "newer external copy")
        XCTAssertEqual(tampered.changeCount, oldCount)
        XCTAssertEqual(tampered.pasteboardItems?.first?.string(forType: id), "different")
    }

    @MainActor func testPlainPasteFallbackPreservesPendingHistoryAndAvoidsFocusReadInCopyOnlyMode() async throws {
        let board = MemoryClipboard()
        var captures = 0, fallbacks = 0
        let service = ClipboardService(board: board, foreground: { nil }, destination: { captures += 1; return nil })
        let ready = expectation(description: "pending image then new text")
        ready.expectedFulfillmentCount = 2
        var received: [ClipContent] = []
        service.onNew = { content, _ in received.append(content); ready.fulfill() }
        service.monitor(enabled: true, excluding: [])
        defer { service.stop() }
        let png = try screenshotPNG(0.7)
        let image = NSPasteboardItem()
        XCTAssertTrue(image.setData(png, forType: .png))
        board.publish(image)
        XCTAssertNil(service.rememberTarget(captureFocus: false))
        XCTAssertEqual(captures, 0)
        board.publish(board.rich("quick"))
        service.pastePlainText { fallbacks += 1 }
        XCTAssertEqual(captures, 1)
        XCTAssertEqual(fallbacks, 1)
        await fulfillment(of: [ready], timeout: 3)
        XCTAssertEqual(received, [.image(png), .text("quick")])
        XCTAssertFalse(try XCTUnwrap(board.pasteboardItems?.first).types.contains(.html))
        let count = board.changeCount
        service.pastePlainText { fallbacks += 1 }
        XCTAssertEqual(board.changeCount, count)
        XCTAssertEqual(fallbacks, 2)
        XCTAssertEqual(received.count, 2)
    }

    @MainActor func testPlainPasteRejectsUnsupportedRestrictedAndSensitiveCopiesWithoutClearing() async throws {
        let board = MemoryClipboard()
        let target = TestDestination()
        let service = ClipboardService(board: board, foreground: { nil }, destination: { target })
        service.monitor(enabled: false, excluding: ["app.blocked"])
        var warnings = 0
        service.onError = { _ in warnings += 1 }
        @MainActor func refuse() {
            let count = board.changeCount, before = warnings
            service.pastePlainText { XCTFail("Do not offer manual paste") }
            XCTAssertEqual(board.changeCount, count)
            XCTAssertEqual(warnings, before + 1)
        }
        refuse()
        board.clipboardAccessNote = "denied"
        board.publish(board.item("restricted"))
        let reads = board.readCount
        refuse()
        XCTAssertEqual(board.readCount, reads)
        board.clipboardAccessNote = nil
        let image = NSPasteboardItem(), html = NSPasteboardItem(), source = board.item("excluded")
        XCTAssertTrue(image.setData(try screenshotPNG(0.5), forType: .png))
        XCTAssertTrue(html.setString("<b>HTML only</b>", forType: .html))
        XCTAssertTrue(source.setString("App.Blocked", forType: .init("org.nspasteboard.source")))
        for item in [image, html, source, board.item(""), board.item("file", marker: "public.file-url"),
                     board.item("private", marker: "org.nspasteboard.ConcealedType"),
                     board.item("temporary", marker: "org.nspasteboard.TransientType")] {
            board.publish(item)
            refuse()
        }
        board.publish(board.item("first"), board.item("second"))
        refuse()
        XCTAssertEqual(target.attempts, 0)
    }

    @MainActor func testPlainPasteFailedWriteRollsBackAndChangedBoardCancelsDelivery() async throws {
        let board = MemoryClipboard()
        let target = TestDestination()
        let service = ClipboardService(board: board, foreground: { nil }, destination: { target })
        var warnings = 0
        service.onError = { _ in warnings += 1 }
        board.publish(board.rich("keep"))
        board.rejectNextWrite = true
        service.pastePlainText { XCTFail("Write failed") }
        XCTAssertEqual(board.pasteboardItems?.first?.string(forType: .html), "<strong>keep</strong>")
        XCTAssertEqual(warnings, 1)
        service.pastePlainText { XCTFail("New copy must not be pasted") }
        board.publish(board.item("changed before delivery"))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(target.sent, 0)
        XCTAssertEqual(warnings, 2)
        XCTAssertEqual(board.pasteboardItems?.first?.string(forType: .string), "changed before delivery")
    }

    @MainActor private func screenshotPNG(_ gray: CGFloat) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: gray, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let image = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        return try XCTUnwrap(image.representation(using: .png, properties: [:]))
    }

    @MainActor func testScreenshotCopyRecordsOnceAndResumesWithoutBackfill() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HistoryStore(directory: directory, days: 7)
        let history = ShotHistory(store: store)
        let board = MemoryClipboard()
        let service = ClipboardService(board: board, foreground: { nil })
        defer { service.stop() }
        service.onNew = { _, _ in XCTFail("Internal screenshots must not be imported again") }
        var prefs = Preferences()
        prefs.completeOnboarding(history: prefs.history)
        let first = try screenshotPNG(0), skipped = try screenshotPNG(0.5), next = try screenshotPNG(1)
        XCTAssertEqual(Set([first, skipped, next]).count, 3)

        @MainActor func copy(_ png: Data, expecting status: ShotCopyStatus) {
            service.monitor(enabled: prefs.recording, excluding: prefs.excluded)
            var shot = ShotReference(id: nil)
            XCTAssertEqual(history.copy(png: png, reference: &shot, to: service, preferences: prefs), status)
            XCTAssertEqual(board.pasteboardItems?.first?.data(forType: .png), png)
            XCTAssertEqual(shot.recordID, status == .recorded ? store.records.first?.id : nil)
            service.poll()
        }

        copy(first, expecting: .recorded)
        XCTAssertEqual(store.records.count, 1)
        let firstID = try XCTUnwrap(store.records.first?.id)
        XCTAssertEqual(store.content(firstID), .image(first))
        prefs.history = false
        copy(skipped, expecting: .disabled)
        prefs.history = true
        prefs.paused = true
        copy(skipped, expecting: .paused)
        prefs.paused = false
        let reads = board.readCount
        service.monitor(enabled: prefs.recording, excluding: prefs.excluded)
        service.poll()
        XCTAssertEqual(board.readCount, reads)
        XCTAssertEqual(store.records.map(\.id), [firstID])
        copy(next, expecting: .recorded)
        XCTAssertEqual(store.records.count, 2)
        XCTAssertEqual(store.content(try XCTUnwrap(store.records.first?.id)), .image(next))
    }

    @MainActor func testScreenshotExclusionAndDistinctCopyAndStorageFailures() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HistoryStore(directory: directory, days: 7, byteLimit: 1)
        var storageErrors = 0
        store.onError = { _ in storageErrors += 1 }
        let history = ShotHistory(store: store)
        let board = MemoryClipboard()
        let service = ClipboardService(board: board, foreground: { nil })
        var prefs = Preferences()
        prefs.completeOnboarding(history: prefs.history)
        let png = try screenshotPNG(0)
        var excluded = ShotReference(id: nil, excluded: true)
        XCTAssertEqual(history.copy(png: png, reference: &excluded, to: service, preferences: prefs), .excluded)
        XCTAssertEqual(board.pasteboardItems?.first?.data(forType: .png), png)
        XCTAssertNil(excluded.recordID)

        var shot = ShotReference(id: nil)
        board.writable = false
        XCTAssertNil(history.copy(png: png, reference: &shot, to: service, preferences: prefs))
        XCTAssertEqual(storageErrors, 0)
        board.writable = true
        XCTAssertEqual(history.copy(png: png, reference: &shot, to: service, preferences: prefs), .failed)
        XCTAssertEqual(storageErrors, 1)
        XCTAssertEqual(board.pasteboardItems?.first?.data(forType: .png), png)
        XCTAssertNil(shot.recordID)
        XCTAssertTrue(store.records.isEmpty)
    }

    @MainActor func testNoBackfillNoDuplicatesAndNoImportAfterClear() async {
        let board = MemoryClipboard()
        let service = ClipboardService(board: board, foreground: { nil }, destination: { nil })
        var received: [ClipContent] = []
        service.onNew = { content, _ in received.append(content) }
        board.publish(board.item("before"))
        service.monitor(enabled: true, excluding: [])
        service.poll()
        XCTAssertEqual(board.readCount, 0)
        let mixed = board.item("visible")
        XCTAssertTrue(mixed.setString("<i>visible</i>", forType: .html))
        board.publish(mixed)
        _ = service.rememberTarget()
        XCTAssertEqual(received, [.text("visible")])
        service.poll()
        XCTAssertTrue(service.write(.text("internal")))
        service.poll()
        service.monitor(enabled: false, excluding: [])
        board.publish(board.item("paused"))
        service.poll()
        service.monitor(enabled: true, excluding: [])
        service.poll()
        board.publish(board.item("also cleared"))
        service.discardPendingCopy()
        service.poll()
        board.publish(board.item("after"))
        service.poll()
        XCTAssertEqual(received, [.text("visible"), .text("after")])
        let count = board.changeCount
        service.clear()
        XCTAssertGreaterThan(board.changeCount, count)
        XCTAssertTrue(board.pasteboardItems?.isEmpty == true)
        service.stop()
    }

    @MainActor func testExclusionsAndSensitiveFlagsCoverAllRepresentations() async {
        let board = MemoryClipboard()
        var front: ClipboardForeground? = .init(pid: 10, bundleID: "app.blocked", name: "Blocked")
        let service = ClipboardService(board: board, foreground: { front })
        var sources: [String] = []
        service.onNew = { _, source in sources.append(source) }
        service.monitor(enabled: true, excluding: ["app.Blocked"])
        board.publish(board.item("excluded"))
        service.poll()
        front = .init(pid: 11, bundleID: "app.safe", name: "Safe")
        board.publish(board.item("while switching"))
        service.poll()
        XCTAssertEqual(board.readCount, 0)
        let item = board.item("marked source")
        XCTAssertTrue(item.setString("app.blocked", forType: .init("org.nspasteboard.source")))
        board.publish(item)
        service.poll()
        for marker in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
                       "org.nspasteboard.AutoGeneratedType", "public.file-url"] {
            board.publish(board.item("first"), board.item("second", marker: marker))
            service.poll()
        }
        XCTAssertTrue(sources.isEmpty)
        board.publish(board.item("sample"))
        service.poll()
        front = nil
        board.publish(board.item("unknown"))
        service.poll()
        XCTAssertEqual(sources, ["前台 · Safe", "来源未知"])
        service.stop()
    }

    @MainActor func testAllDefaultExclusionsBlockForegroundAndDeclaredSourcesWithoutAppLookup() async {
        let excluded = Preferences().excluded
        XCTAssertTrue(excluded.isSuperset(of: [
            "com.apple.Passwords", "com.1password.1password", "com.agilebits.onepassword7",
            "com.bitwarden.desktop", "org.keepassxc.keepassxc"
        ]))
        let board = MemoryClipboard()
        var front: ClipboardForeground? = nil
        let service = ClipboardService(board: board, foreground: { front }, destination: { nil })
        var received: [ClipContent] = []
        service.onNew = { content, _ in received.append(content) }
        service.monitor(enabled: true, excluding: excluded)
        defer { service.stop() }
        for id in excluded {
            front = ClipboardForeground(pid: 10, bundleID: id.uppercased(), name: nil)
            board.publish(board.item("excluded foreground"))
            service.poll()
        }
        XCTAssertEqual(board.readCount, 0)
        front = ClipboardForeground(pid: 11, bundleID: "test.safe", name: "Fixture")
        service.poll()
        for id in excluded {
            let item = board.item("excluded source")
            XCTAssertTrue(item.setString(id.lowercased(), forType: .init("org.nspasteboard.source")))
            board.publish(item)
            service.poll()
        }
        XCTAssertTrue(received.isEmpty)
        board.publish(board.item("ordinary"))
        service.poll()
        XCTAssertEqual(received, [.text("ordinary")])
    }

    #if compiler(>=6.1)
    @MainActor func testAccessGuidanceAndAskModeSkipReadsUntilANewAllowedCopy() async throws {
        guard #available(macOS 15.4, *) else { throw XCTSkip("Requires pasteboard access behavior") }
        XCTAssertNil(NSPasteboard.kitPetchAccessNote(for: .default))
        XCTAssertNil(NSPasteboard.kitPetchAccessNote(for: .alwaysAllow))
        let ask = try XCTUnwrap(NSPasteboard.kitPetchAccessNote(for: .ask))
        let denied = try XCTUnwrap(NSPasteboard.kitPetchAccessNote(for: .alwaysDeny))
        XCTAssertNotEqual(ask, denied)
        for note in [ask, denied] {
            XCTAssertTrue(note.contains("从其他 App 粘贴"))
            XCTAssertTrue(note.contains("允许"))
        }

        let board = MemoryClipboard()
        let service = ClipboardService(board: board, foreground: { nil }, destination: { nil })
        var received: [ClipContent] = [], warnings: [String] = []
        service.onNew = { content, _ in received.append(content) }
        service.onError = { warnings.append($0) }
        board.publish(board.item("before monitoring"))
        service.monitor(enabled: true, excluding: [])
        defer { service.stop() }
        service.poll()
        XCTAssertEqual(board.readCount, 0)
        board.publish(board.item("first new copy"))
        service.poll()
        XCTAssertEqual(board.readCount, 1)
        board.clipboardAccessNote = ask
        for _ in 0..<3 {
            board.publish(board.item("restricted"))
            service.poll()
        }
        XCTAssertEqual(warnings, [ask])
        board.clipboardAccessNote = NSPasteboard.kitPetchAccessNote(for: .alwaysAllow)
        service.poll()
        XCTAssertEqual(board.readCount, 1)
        board.publish(board.item("new after recovery"))
        service.poll()
        XCTAssertEqual(board.readCount, 2)
        XCTAssertEqual(received, [.text("first new copy"), .text("new after recovery")])
    }
    #endif

    @MainActor func testAccessDeniedSkipsReadsAndSignalsOnlyOnce() async {
        let board = MemoryClipboard()
        let service = ClipboardService(board: board, foreground: { nil })
        var warnings = 0
        var received: [ClipContent] = []
        service.onError = { _ in warnings += 1 }
        service.onNew = { content, _ in received.append(content) }
        service.monitor(enabled: true, excluding: [])
        board.clipboardAccessNote = "denied"
        for _ in 0..<3 {
            board.publish(board.item("restricted"))
            service.poll()
        }
        XCTAssertEqual(warnings, 1)
        XCTAssertEqual(board.readCount, 0)
        board.clipboardAccessNote = nil
        service.poll()
        board.publish(board.item("allowed"))
        service.poll()
        XCTAssertEqual(received, [.text("allowed")])
        service.stop()
    }

    @MainActor func testTIFFWithLinkImportsAsOnePNGInCopyOrder() async throws {
        let board = MemoryClipboard()
        let service = ClipboardService(board: board, foreground: { nil })
        var received: [ClipContent] = []
        let ready = expectation(description: "earlier image and later text")
        ready.expectedFulfillmentCount = 2
        service.onNew = { content, _ in received.append(content); ready.fulfill() }
        service.monitor(enabled: true, excluding: [])
        let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 6, pixelsHigh: 9,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let item = board.item("https://example.org/")
        XCTAssertTrue(item.setData(try XCTUnwrap(image.tiffRepresentation), forType: .tiff))
        board.publish(item)
        service.poll()
        board.publish(board.item("text after image"))
        service.poll()
        await fulfillment(of: [ready], timeout: 3)
        XCTAssertEqual(received.count, 2)
        XCTAssertEqual(received.last, .text("text after image"))
        guard case .image(let png)? = received.first else { return XCTFail("Expected one PNG") }
        XCTAssertEqual(Array(png.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
        let decoded = try XCTUnwrap(NSBitmapImageRep(data: png))
        XCTAssertEqual(decoded.pixelsWide, 6)
        XCTAssertEqual(decoded.pixelsHigh, 9)
        service.stop()
    }

    @MainActor func testClearDuringConversionCannotRestoreClearedItems() async throws {
        let board = MemoryClipboard()
        let service = ClipboardService(board: board, foreground: { nil })
        var received: [ClipContent] = []
        let ready = expectation(description: "new copy after clear")
        service.onNew = { content, _ in received.append(content); ready.fulfill() }
        service.monitor(enabled: true, excluding: [])
        let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 6, pixelsHigh: 9,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let item = NSPasteboardItem()
        XCTAssertTrue(item.setData(try XCTUnwrap(image.tiffRepresentation), forType: .tiff))
        board.publish(item)
        service.poll()
        board.publish(board.item("pending"))
        service.poll()
        service.discardPendingCopy()
        board.publish(board.item("after clear"))
        service.poll()
        await fulfillment(of: [ready], timeout: 3)
        XCTAssertEqual(received, [.text("after clear")])
        service.stop()
    }

    @MainActor func testOneShotPasteAndFallbackForMissingTargetOrChangedFocus() async throws {
        let board = MemoryClipboard()
        let target = TestDestination()
        let service = ClipboardService(board: board, foreground: { nil }, destination: { target })
        var fallbacks = 0
        XCTAssertEqual(service.rememberTarget(), "Test")
        service.paste(.text("first")) { fallbacks += 1 }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(target.attempts, 1)
        XCTAssertEqual(target.sent, 1)
        XCTAssertEqual(fallbacks, 0)
        service.paste(.text("no target")) { fallbacks += 1 }
        XCTAssertEqual(fallbacks, 1)
        target.canRestore = false
        _ = service.rememberTarget()
        service.paste(.text("closed")) { fallbacks += 1 }
        XCTAssertEqual(fallbacks, 2)
        target.canRestore = true
        _ = service.rememberTarget()
        service.paste(.text("copied only")) { fallbacks += 1 }
        target.sameFocus = false
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(target.sent, 1)
        XCTAssertEqual(fallbacks, 3)
        XCTAssertEqual(board.pasteboardItems?.first?.string(forType: .string), "copied only")
    }

    @MainActor func testSupersededOrFailedWriteCannotTriggerPaste() async throws {
        let board = MemoryClipboard()
        let target = TestDestination()
        let service = ClipboardService(board: board, foreground: { nil }, destination: { target })
        var warnings = 0
        service.onError = { _ in warnings += 1 }
        _ = service.rememberTarget()
        service.paste(.text("first")) { XCTFail("Clipboard changed. Do not suggest manual paste.") }
        board.publish(board.item("unrelated"))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(warnings, 1)
        board.writable = false
        _ = service.rememberTarget()
        service.paste(.text("cannot copy")) { XCTFail("No copy was made.") }
        XCTAssertEqual(warnings, 2)
        XCTAssertEqual(target.sent, 0)
    }
}

extension ClipboardServiceTests {
    @MainActor private func fileItem(_ raw: String) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        XCTAssertTrue(item.setString(raw, forType: .fileURL))
        return item
    }

    @MainActor func testFinderImageFileAndFolderStayOneOrderedRecordAfterQueuedPNG() async throws {
        let board = MemoryClipboard()
        let service = ClipboardService(board: board, foreground: { nil })
        let png = try screenshotPNG(0.4)
        let image = NSPasteboardItem()
        XCTAssertTrue(image.setData(png, forType: .png))
        let first = URL(fileURLWithPath: "/tmp/测试 #1%.png", isDirectory: false)
        let second = URL(fileURLWithPath: "/tmp/资料 2", isDirectory: true)
        let file = fileItem(first.absoluteString)
        XCTAssertTrue(file.setData(png, forType: .png))
        XCTAssertTrue(file.setString("ignored alternate filename", forType: .string))
        let ready = expectation(description: "PNG, selection, text")
        ready.expectedFulfillmentCount = 3
        var received = [ClipContent]()
        service.onNew = { value, _ in received.append(value); ready.fulfill() }
        service.monitor(enabled: true, excluding: [])
        defer { service.stop() }
        board.publish(image)
        service.poll()
        board.publish(file, fileItem(second.absoluteString))
        service.poll()
        board.publish(board.item(first.absoluteString))
        service.poll()
        await fulfillment(of: [ready], timeout: 3)
        XCTAssertEqual(received, [.image(png), .files([first, second]), .text(first.absoluteString)])
    }

    @MainActor func testMixedMalformedSensitiveAndPromisedFilesNeverDegradeToText() {
        let board = MemoryClipboard()
        let service = ClipboardService(board: board, foreground: { nil })
        var received = [ClipContent]()
        service.onNew = { value, _ in received.append(value) }
        service.monitor(enabled: true, excluding: ["com.example.Blocked"])
        defer { service.stop() }
        let file = fileItem("file:///tmp/first")
        XCTAssertTrue(file.setString("do not capture this label", forType: .string))
        for invalid in [board.item("partial"), fileItem("https://example.org/not-local"),
                        fileItem("file://remote.example/test"), fileItem("file:///tmp/%00secret")] {
            board.publish(file, invalid)
            service.poll()
        }
        for marker in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
                       "org.nspasteboard.AutoGeneratedType", "app.kitpetch.internal-copy", "org.nspasteboard.source"] {
            let blocked = fileItem("file:///tmp/second")
            XCTAssertTrue(blocked.setString("com.example.blocked", forType: .init(marker)))
            board.publish(file, blocked)
            service.poll()
        }
        for type in ["NSFilesPromisePboardType", "com.apple.pasteboard.promised-file-url", "com.apple.filepromise",
                     "com.apple.pasteboard.promised-file-content-type"] {
            board.publish(board.item("placeholder"))
            board.boardTypes = [.init(type)]
            service.poll()
        }
        XCTAssertTrue(received.isEmpty)
        board.publish(file)
        service.poll()
        XCTAssertEqual(received, [.files([URL(fileURLWithPath: "/tmp/first", isDirectory: false)])])
    }

    @MainActor func testLegacyFinderListUsesAbsolutePathsAndRejectsOversizeAndPlainPaste() throws {
        let board = MemoryClipboard()
        let destination = TestDestination()
        let service = ClipboardService(board: board, foreground: { nil }, destination: { destination })
        var received = [ClipContent](), errors = [String]()
        service.onNew = { value, _ in received.append(value) }
        service.onError = { errors.append($0) }
        service.monitor(enabled: true, excluding: [])
        defer { service.stop() }
        let type = NSPasteboard.PasteboardType("NSFilenamesPboardType")
        let valid = ["/tmp/档案 #1.txt", "/tmp/dir/"]
        for paths in [["/tmp/pass", "relative"], Array(repeating: "/tmp/a", count: FileReferences.maxCount + 1), valid] {
            board.publish(board.item("not a text selection"))
            board.boardTypes = [type]
            board.legacyPaths = paths
            service.poll()
        }
        XCTAssertEqual(received, [.files(valid.map { URL(fileURLWithPath: $0, isDirectory: $0.hasSuffix("/")) })])
        XCTAssertEqual(errors.count, 1)
        let count = board.changeCount
        service.pastePlainText { XCTFail("Files cannot be pasted as text") }
        XCTAssertEqual(errors.count, 2)
        XCTAssertEqual(board.changeCount, count)
        XCTAssertEqual(destination.attempts, 0)
    }

    @MainActor func testLegacyListReadsRespectPrivacyNativePriorityAndGenerationChanges() {
        let board = MemoryClipboard()
        let service = ClipboardService(board: board, foreground: { nil })
        var received = [ClipContent]()
        service.onNew = { value, _ in received.append(value) }
        service.monitor(enabled: true, excluding: ["excluded.app"])
        defer { service.stop() }
        let legacy = NSPasteboard.PasteboardType("NSFilenamesPboardType")
        let source = NSPasteboard.PasteboardType("org.nspasteboard.source")
        board.publish()
        board.boardTypes = [legacy, .init("org.nspasteboard.ConcealedType")]
        board.legacyPaths = ["/tmp/not-readable"]
        service.poll()
        let blocked = board.item("excluded")
        XCTAssertTrue(blocked.setString("EXCLUDED.APP", forType: source))
        board.publish(blocked)
        board.boardTypes = [legacy, source]
        board.legacyPaths = ["/tmp/blocked"]
        service.poll()
        let a = URL(fileURLWithPath: "/tmp/a", isDirectory: false)
        let b = URL(fileURLWithPath: "/tmp/b", isDirectory: false)
        board.publish(fileItem(a.absoluteString), fileItem(b.absoluteString))
        board.boardTypes = [legacy, .fileURL]
        board.legacyPaths = ["/tmp/ignore"]
        service.poll()
        XCTAssertEqual(board.legacyReads, 0)
        XCTAssertEqual(received, [.files([a, b])])
        board.publish()
        board.boardTypes = [legacy]
        board.legacyPaths = [a.path]
        board.changeOnLegacyRead = true
        service.poll()
        XCTAssertEqual(board.legacyReads, 1)
        XCTAssertEqual(received, [.files([a, b])])
        board.changeOnLegacyRead = false
        service.poll()
        XCTAssertEqual(received, [.files([a, b]), .files([a])])
    }

    @MainActor func testWritingSelectionIsLocalOnlyAndMissingFilePreservesClipboard() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("报告 100% #1.pdf", isDirectory: false)
        let folder = root.appendingPathComponent("子目录", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: file)
        let board = MemoryClipboard()
        let service = ClipboardService(board: board, foreground: { nil }, destination: { nil })
        var errors = [String]()
        service.onNew = { _, _ in XCTFail("An internal write must not create another record") }
        service.onError = { errors.append($0) }
        service.monitor(enabled: true, excluding: [])
        defer { service.stop() }
        XCTAssertTrue(service.write(.files([file, folder])))
        let written = try XCTUnwrap(board.pasteboardItems)
        XCTAssertEqual(written.map { $0.string(forType: .fileURL) }, [file.absoluteString, folder.absoluteString])
        XCTAssertTrue(written.allSatisfy { !$0.types.contains(.string) && $0.types.contains(.init("app.kitpetch.internal-copy")) })
        XCTAssertEqual(board.localWrites, 1)
        service.poll()
        board.publish(board.item("keep"))
        try FileManager.default.removeItem(at: file)
        let count = board.changeCount
        XCTAssertFalse(service.write(.files([folder, file])))
        XCTAssertEqual(errors.count, 1)
        XCTAssertEqual(board.localWrites, 1)
        XCTAssertEqual(board.changeCount, count)
        XCTAssertEqual(board.pasteboardItems?.first?.string(forType: .string), "keep")
    }
}

extension ClipboardServiceTests {
    /// Exercise the entire history path with unbound AppKit items. Neither
    /// the user's pasteboard nor a screenshot application's files are read.
    @MainActor func testThirdPartyScreenshotCardsSurviveRelaunchAndPastePixels() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let dataFolder = folder.appendingPathComponent("history", isDirectory: true)
        let board = MemoryClipboard()
        let monitor = ClipboardService(board: board, foreground: { nil }, destination: { nil })
        monitor.monitor(enabled: true, excluding: [])
        defer { monitor.shutdown() }
        let schedule = try XCTUnwrap(DesignFixture.schedule().outputPNG())
        let note = try XCTUnwrap(DesignFixture.note().outputPNG())
        let file = folder.appendingPathComponent("CleanShot 2026-12-17 at 13.27.58.png", isDirectory: false)
        let source = NSPasteboard.PasteboardType("org.nspasteboard.source")
        try schedule.write(to: file)
        do {
            let cache = HistoryStore(directory: dataFolder, days: 30)
            let imports = expectation(description: "One record per external capture")
            imports.expectedFulfillmentCount = 2
            monitor.onError = { XCTFail($0) }
            monitor.onNew = { content, source in
                XCTAssertNotNil(cache.add(content, source: source))
                imports.fulfill()
            }
            let first = NSPasteboardItem()
            XCTAssertTrue(first.setData(note, forType: .png))
            XCTAssertTrue(first.setString("cc.ffitch.shottr", forType: source))
            board.publish(first)
            monitor.poll()
            let second = NSPasteboardItem()
            XCTAssertTrue(second.setString(file.absoluteString, forType: .fileURL))
            board.publish(second)
            monitor.poll()
            await fulfillment(of: [imports], timeout: 5)
            XCTAssertEqual(cache.records.count, 2)
            monitor.onNew = nil
        }
        try FileManager.default.removeItem(at: file)
        let store = HistoryStore(directory: dataFolder, days: 30)
        XCTAssertEqual(store.records.map { ClipboardSource.displayLabel($0.source) }, ["CleanShot X", "Shottr"])
        for record in store.records {
            XCTAssertTrue(HistoryFilter.all.includes(record))
            XCTAssertTrue(HistoryFilter.image.includes(record))
            XCTAssertFalse(HistoryFilter.file.includes(record))
            XCTAssertEqual(HistoryAction.primary(for: record), .paste)
            let preview = await store.loadThumbnail(record.id)
            XCTAssertNotNil(preview)
            let content = try XCTUnwrap(store.content(record.id))
            XCTAssertTrue(monitor.write(content))
            let item = try XCTUnwrap(board.pasteboardItems?.first)
            let data = try XCTUnwrap(item.data(forType: .png))
            let image = try XCTUnwrap(NSBitmapImageRep(data: data))
            XCTAssertEqual(image.pixelsWide, record == store.records.first ? 648 : 760)
            XCTAssertFalse(item.types.contains(.fileURL))
        }

        guard let dir = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] else { return }
        // Include a local capture to compare the three actual history cards.
        let cg = try XCTUnwrap(StillFormat.pixels(of: DesignFixture.schedule()))
        let detail = try XCTUnwrap(cg.cropping(to: CGRect(x: 32, y: 99, width: 584, height: 228)))
        XCTAssertNotNil(store.add(.image(try XCTUnwrap(StillFormat.pngData(detail, dpi: nil))), source: "KitPetch"))
        let view = HistoryPanelView(store: store, targetName: "备忘录", paused: false, enabled: true,
                                    filter: .image, perform: { _,_ in })
        let host = NSHostingView(rootView: view.environment(\.controlActiveState, .key).background(KP.background))
        let bounds = CGRect(x: 0, y: 0, width: 800, height: HistoryPanelView.idealHeight)
        let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        host.sizingOptions = []
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(240))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let destination = URL(fileURLWithPath: dir).appendingPathComponent("ClipboardScreenshots.png")
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: destination, options: .atomic)
    }
}

import AppKit
import XCTest
@testable import KitPetch

/// Only independent NSPasteboardItem instances. No access to the system board.
private final class ScreenshotBoard: ClipboardBoard {
    var changeCount = 0
    var clipboardAccessNote: String?
    var pasteboardItems: [NSPasteboardItem]?
    var boardTypes = [NSPasteboard.PasteboardType]()
    var boardSource: String?
    var legacyFilePaths: [String]?
    var writes = 0

    func publish(_ items: [NSPasteboardItem], types: [NSPasteboard.PasteboardType] = []) {
        changeCount += 1
        pasteboardItems = items
        boardTypes = types
    }

    func clearContents() -> Int {
        publish([])
        return changeCount
    }

    func writeObjects(_ objects: [NSPasteboardWriting]) -> Bool {
        guard let items = objects as? [NSPasteboardItem] else { return false }
        writes += 1
        publish(items)
        return true
    }
}

final class ClipboardScreenshotTests: XCTestCase {
    private let cleanShot = "pl.maketheweb.cleanshotx"
    private let fileName = "CleanShot 2026-12-17 at 13.27.58.png"
    private let sourceType = NSPasteboard.PasteboardType("org.nspasteboard.source")

    private func png(_ gray: CGFloat = 0.6) throws -> Data {
        let c = try XCTUnwrap(CGContext(data: nil, width: 17, height: 11, bitsPerComponent: 8, bytesPerRow: 0,
                                        space: CGColorSpaceCreateDeviceRGB(),
                                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        c.setFillColor(gray: gray, alpha: 1)
        c.fill(CGRect(x: 0, y: 0, width: 17, height: 11))
        return try XCTUnwrap(StillFormat.pngData(try XCTUnwrap(c.makeImage()), dpi: nil))
    }

    private func item(_ file: URL? = nil, pixels: Data? = nil, origin: String? = nil) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        if let file { XCTAssertTrue(item.setString(file.absoluteString, forType: .fileURL)) }
        if let pixels { XCTAssertTrue(item.setData(pixels, forType: .png)) }
        if let origin { XCTAssertTrue(item.setString(origin, forType: sourceType)) }
        return item
    }

    private func scratch() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    @MainActor func testSingleScreenshotPrefersEmbeddedBytesAndPastesAsOneImage() async throws {
        let board = ScreenshotBoard()
        let service = ClipboardService(board: board, foreground: { nil }, destination: { nil })
        service.monitor(enabled: true, excluding: [])
        defer { service.stop() }
        let file = try scratch().appendingPathComponent(fileName, isDirectory: false)
        let pixels = try png()
        try png(0.1).write(to: file)
        let ready = expectation(description: "One image")
        var received = [ClipContent]()
        service.onNew = { content, source in
            XCTAssertTrue(source.localizedCaseInsensitiveContains("CleanShot"))
            received.append(content)
            ready.fulfill()
        }
        board.publish([item(file, pixels: pixels, origin: cleanShot)])
        let generation = board.changeCount
        service.poll()
        service.poll()
        await fulfillment(of: [ready], timeout: 3)
        XCTAssertEqual(received, [.image(pixels)])
        XCTAssertEqual(board.changeCount, generation)
        XCTAssertEqual(board.writes, 0)
        XCTAssertTrue(service.write(try XCTUnwrap(received.first)))
        let written = try XCTUnwrap(board.pasteboardItems?.first)
        XCTAssertEqual(written.data(forType: .png), pixels)
        XCTAssertFalse(written.types.contains(.fileURL))
        service.poll()
        XCTAssertEqual(received.count, 1)
    }

    @MainActor func testSingleTemporaryScreenshotIsImportedAndSurvivesSourceRemoval() async throws {
        let file = try scratch().appendingPathComponent(fileName, isDirectory: false)
        let pixels = try png()
        try pixels.write(to: file)
        let board = ScreenshotBoard()
        let service = ClipboardService(board: board, foreground: { nil })
        service.monitor(enabled: true, excluding: [])
        defer { service.stop() }
        let ready = expectation(description: "Temporary image then later text")
        ready.expectedFulfillmentCount = 2
        var received = [ClipContent]()
        service.onNew = { content, _ in received.append(content); ready.fulfill() }
        board.publish([item(file)])
        service.poll()
        let next = NSPasteboardItem()
        XCTAssertTrue(next.setString("next", forType: .string))
        board.publish([next])
        service.poll()
        await fulfillment(of: [ready], timeout: 3)
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(received, [.image(pixels), .text("next")])
    }

    @MainActor func testFilenamePlusBitmapDoesNotInventSourceAndFinderStillWins() async throws {
        let board = ScreenshotBoard()
        let service = ClipboardService(board: board, foreground: { nil })
        service.monitor(enabled: true, excluding: [])
        defer { service.stop() }
        let file = URL(fileURLWithPath: "/Users/example/Downloads/" + fileName, isDirectory: false)
        let pixels = try png()
        let ready = expectation(description: "Unknown images and two Finder representations")
        ready.expectedFulfillmentCount = 4
        var received = [ClipContent](), sources = [String]()
        service.onNew = { content, source in received.append(content); sources.append(source); ready.fulfill() }
        board.publish([item(file, pixels: pixels)])
        service.poll()
        board.publish([item(file, pixels: pixels, origin: "")])
        service.poll()
        board.publish([item(file, pixels: pixels, origin: "com.apple.finder")])
        service.poll()
        board.publish([item(file, pixels: pixels)], types: [.init("com.apple.finder.node")])
        service.poll()
        await fulfillment(of: [ready], timeout: 3)
        XCTAssertEqual(received, [.image(pixels), .image(pixels), .files([file]), .files([file])])
        XCTAssertEqual(sources, ["来源未知", "来源未知", "访达", "访达"])
    }

    @MainActor func testBoardOnlySourceAndToolMarkersRespectExclusions() async throws {
        let board = ScreenshotBoard()
        let service = ClipboardService(board: board, foreground: { nil })
        service.monitor(enabled: true, excluding: [cleanShot])
        defer { service.stop() }
        let image = try png()
        let file = URL(fileURLWithPath: "/Users/example/Downloads/untitled.png", isDirectory: false)
        let ready = expectation(description: "Only Shottr captures")
        ready.expectedFulfillmentCount = 2
        var received = [ClipContent](), sources = [String]()
        service.onNew = { content, source in received.append(content); sources.append(source); ready.fulfill() }
        for source in [nil, cleanShot, "cc.ffitch.shottr"] {
            board.boardSource = source
            board.publish([item(file, pixels: image)], types: [sourceType])
            service.poll()
        }
        for type in ["com.cleanshot.document", "cc.ffitch.shottr.capture"] {
            board.publish([item(pixels: image)], types: [.init(type)])
            service.poll()
        }
        await fulfillment(of: [ready], timeout: 3)
        XCTAssertEqual(received, [.image(image), .image(image)])
        XCTAssertEqual(sources, ["Shottr", "Shottr"])
    }

    @MainActor func testSplitScreenshotRepresentationsRequireConsistentEvidence() async throws {
        let board = ScreenshotBoard()
        let service = ClipboardService(board: board, foreground: { nil })
        service.monitor(enabled: true, excluding: [])
        defer { service.stop() }
        let file = try scratch().appendingPathComponent(fileName, isDirectory: false)
        let pixels = try png()
        let ready = expectation(description: "One image in each item order")
        ready.expectedFulfillmentCount = 2
        var received = [ClipContent]()
        service.onNew = { payload, name in
            XCTAssertEqual(name, "CleanShot X")
            received.append(payload)
            ready.fulfill()
        }
        let unmarked = URL(fileURLWithPath: "/Users/example/Documents/example.png", isDirectory: false)
        board.publish([item(unmarked), item(pixels: pixels)])
        service.poll()
        board.publish([item(file, origin: "com.apple.finder"), item(pixels: pixels)])
        service.poll()
        board.publish([item(file, origin: cleanShot), item(pixels: pixels)])
        service.poll()
        board.publish([item(pixels: pixels), item(file)])
        service.poll()
        await fulfillment(of: [ready], timeout: 3)
        XCTAssertEqual(received, [.image(pixels), .image(pixels)])
    }

    @MainActor func testPreserveFilesWithoutScreenshotEvidenceAndAllMultifileOrMovieCopies() throws {
        let board = ScreenshotBoard()
        let service = ClipboardService(board: board, foreground: { nil })
        service.monitor(enabled: true, excluding: [])
        defer { service.stop() }
        let url = URL(fileURLWithPath: "/Users/example/Documents/original.png", isDirectory: false)
        let movie = url.deletingPathExtension().appendingPathExtension("mov")
        let pixels = try png()
        var received = [ClipContent]()
        service.onNew = { payload, _ in received.append(payload) }
        for items in [
            [item(url, pixels: pixels)],
            [item(url, origin: cleanShot)],
            [item(movie, pixels: pixels, origin: cleanShot)],
            [item(url, pixels: pixels, origin: cleanShot), item(movie)]
        ] {
            board.publish(items)
            service.poll()
        }
        XCTAssertEqual(received, [.files([url]), .files([url]), .files([movie]), .files([url, movie])])
    }

    @MainActor func testSensitivityExclusionsAndClearOverrideImagePriority() async throws {
        let file = try scratch().appendingPathComponent(fileName, isDirectory: false)
        let pixels = try png()
        try pixels.write(to: file)
        let board = ScreenshotBoard()
        let service = ClipboardService(board: board, foreground: { nil })
        service.monitor(enabled: true, excluding: [cleanShot.uppercased()])
        defer { service.stop() }
        service.onNew = { _, _ in XCTFail("Excluded or already cleared copy") }
        board.publish([item(file, pixels: pixels, origin: cleanShot)])
        service.poll()
        board.publish([item(file)])
        service.poll()
        service.monitor(enabled: true, excluding: [])
        board.publish([item(file, pixels: pixels)], types: [.init("org.nspasteboard.ConcealedType")])
        service.poll()
        board.publish([item(file, origin: cleanShot)])
        service.poll()
        service.discardPendingCopy()
        try await Task.sleep(for: .milliseconds(100))
    }

    func testTemporaryReadRejectsLinksUnrecognizedNamesAndOversize() throws {
        let root = try scratch()
        let plain = root.appendingPathComponent("ordinary.png", isDirectory: false)
        let file = root.appendingPathComponent(fileName, isDirectory: false)
        let data = try png()
        try data.write(to: plain)
        XCTAssertNil(ClipboardScreenshot.read(plain, limit: data.count))
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: plain)
        XCTAssertNil(ClipboardScreenshot.read(file, limit: data.count))
        try FileManager.default.removeItem(at: file)
        try FileManager.default.linkItem(at: plain, to: file)
        XCTAssertNil(ClipboardScreenshot.read(file, limit: data.count))
        try FileManager.default.removeItem(at: plain)
        XCTAssertNil(ClipboardScreenshot.read(file, limit: data.count - 1))
        XCTAssertEqual(ClipboardScreenshot.read(file, limit: data.count), data)
    }
}

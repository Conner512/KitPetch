import AppKit
import SwiftUI
import XCTest
@testable import KitPetch

/// Only unbound pasteboard items and temporary fixtures. No desktop drag,
/// Finder interaction, user files or global pasteboard access.
final class TrayStoreTests: XCTestCase {
    private func fixtures(_ names: [String]) throws -> [URL] {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return try names.map { name in
            let url = directory.appendingPathComponent(name, isDirectory: false)
            try Data(name.utf8).write(to: url)
            return url
        }
    }

    @MainActor private func dragItem(_ url: URL) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        XCTAssertTrue(item.setString(url.absoluteString, forType: .fileURL))
        return item
    }

    @MainActor func testFinderDropAndCopyOnlyDragPreserveFilesAndOrder() throws {
        _ = NSApplication.shared
        let urls = try fixtures(["报价 2026.xlsx", "Topology #1.pdf"])
        let store = TrayStore()
        XCTAssertTrue(store.accept(items: urls.map(dragItem)))
        XCTAssertTrue(store.allSelected)
        XCTAssertEqual(store.files, urls)
        XCTAssertEqual(store.nameList, "报价 2026.xlsx\nTopology #1.pdf")
        let items = store.dragItems(startingAt: urls[1], point: .zero)
        XCTAssertEqual(items.compactMap { $0.item as? URL }, urls)
        XCTAssertEqual(TrayStore.offeredOperation, .copy)
        XCTAssertFalse(store.isDraggingOut)
        XCTAssertEqual(store.files, urls)
        store.removeSelected()
        XCTAssertTrue(store.files.isEmpty)
        XCTAssertTrue(store.selection.isEmpty)
        for file in urls { XCTAssertEqual(try Data(contentsOf: file), Data(file.lastPathComponent.utf8)) }
        XCTAssertTrue(TrayStore().files.isEmpty)
    }

    @MainActor func testSelectionOrderDuplicateNamesAndSingleLineOutput() throws {
        _ = NSApplication.shared
        let urls = try fixtures(["一.txt", "A\nB.tar.gz", "readme"]) + fixtures(["一.txt"])
        let store = TrayStore()
        XCTAssertTrue(store.add(urls + [urls[0]]))
        XCTAssertEqual(store.files, urls)
        XCTAssertEqual(store.nameList, "一.txt\nA B.tar.gz\nreadme\n一.txt")
        store.select(urls[3])
        store.select(urls[1], modifiers: .command)
        XCTAssertEqual(store.selectedFiles, [urls[1], urls[3]])
        store.select(urls[1], modifiers: .command)
        XCTAssertEqual(store.selectedFiles, [urls[3]])
        store.select(urls[3], modifiers: .shift)
        XCTAssertEqual(store.selectedFiles, Array(urls[1...3]))
        XCTAssertEqual(store.dragItems(startingAt: urls[0], point: .zero).count, 1)
        XCTAssertEqual(store.selectedFiles, [urls[0]])
        store.toggleAll()
        XCTAssertTrue(store.allSelected)
        store.toggleAll()
        XCTAssertEqual(store.nameList, "")
        store.removeSelected()
        XCTAssertEqual(store.files, urls)
        store.select(urls[2])
        store.removeSelected()
        XCTAssertEqual(store.files, [urls[0], urls[1], urls[3]])
    }

    @MainActor func testRejectNonFilesAndStaleGroupsWithoutPartialTransfer() throws {
        _ = NSApplication.shared
        let urls = try fixtures(["work.pdf", "notes.txt"])
        let store = TrayStore()
        let text = NSPasteboardItem()
        XCTAssertTrue(text.setString(urls[0].path, forType: .string))
        XCTAssertFalse(store.accept(items: [dragItem(urls[1]), text]))
        XCTAssertFalse(store.accept(items: [dragItem(try XCTUnwrap(URL(string: "https://example.org/a.pdf")))]))
        XCTAssertTrue(store.files.isEmpty)
        XCTAssertTrue(store.add(urls))
        let moved = urls[1].appendingPathExtension("moved")
        try FileManager.default.moveItem(at: urls[1], to: moved)
        XCTAssertFalse(store.add([moved, urls[1]]))
        XCTAssertTrue(store.dragItems(startingAt: urls[0], point: .zero).isEmpty)
        XCTAssertNotNil(store.notice)
        store.select(urls[0])
        XCTAssertNil(store.notice)
        XCTAssertEqual(store.dragItems(startingAt: urls[0], point: .zero).count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.path))
    }

    @MainActor func testTrayLayoutsForCompactAndStandardWidths() throws {
        _ = NSApplication.shared
        let urls = try fixtures(["交付清单.xlsx", "网络拓扑.pdf", "交接记录.txt", "现场照片.png"])
        let store = TrayStore()
        for (name, width, height) in [("TrayEmpty", 368, 166), ("Tray", 368, 166), ("TrayCompact", 280, 148)] {
            if name == "Tray" {
                XCTAssertTrue(store.add(urls))
                store.select(urls[0])
                store.select(urls[2], modifiers: .command)
            }
            let frame = NSRect(x: 0, y: 0, width: width, height: height)
            let view = TrayView(store: store) { _ in XCTFail("Layout must not copy names") }
                .frame(width: frame.width, height: frame.height).background(Color(white: 0.095))
                .environment(\.displayScale, 2)
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            host.sizingOptions = []
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.bounds.size, frame.size)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width * 2,
                pixelsHigh: height * 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            bitmap.size = frame.size
            host.cacheDisplay(in: host.bounds, to: bitmap)
            if !store.files.isEmpty {
                let point = NSPoint(x: 52, y: frame.height - 42)
                let hit = try XCTUnwrap(host.hitTest(point))
                let source = try XCTUnwrap(hit as? TrayDragSurface.Surface, "Unexpected target \(type(of: hit))")
                XCTAssertEqual(source.file, urls.first)
                XCTAssertTrue(source.acceptsFirstMouse(for: nil))
            }
            if let folder = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"], !folder.isEmpty {
                let path = URL(fileURLWithPath: folder, isDirectory: true)
                try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: path.appendingPathComponent(name + ".png"), options: .atomic)
            }
        }
    }
}

import AppKit
import SQLite3
import XCTest
@testable import KitPetch

@MainActor final class WorkflowLoadTests: XCTestCase {
    private var extended: Bool { ProcessInfo.processInfo.environment["KITPETCH_LOAD"] == "1" }
    private var clock: Double { ProcessInfo.processInfo.systemUptime }

    // Seed a full-size database in one transaction. Subsequent reads, search,
    // insertion, retention and duplicate handling run through HistoryStore.
    private func seed(_ directory: URL, count: Int) throws {
        _ = HistoryStore(directory: directory, days: 30)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(directory.appendingPathComponent("history.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        WITH RECURSIVE rows(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM rows WHERE n < \(count))
        INSERT INTO clips(id,created,source,image,digest,payload,video,gif_media)
        SELECT printf('9F80BC02-1100-4927-904D-%012d',n),strftime('%s','now')-1,'Load',0,
            randomblob(32),CAST(printf('跨屏回归 sample-%05d 复制',n) AS BLOB),0,0 FROM rows
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }

    func testSearchAndRetentionAtCapacity() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let count = extended ? 10_000 : 100
        try seed(directory, count: count)
        let start = clock
        let store = HistoryStore(directory: directory, days: 30, recordLimit: count)
        let opened = clock
        XCTAssertEqual(store.records.count, count)
        var times: [Double] = []
        for query in ["跨屏", "SAMPLE-00007", "复制", "missing", "回归", "sample-00001"] {
            let then = clock
            let n = store.records.filter { store.matches($0.id, query: query) }.count
            times.append(clock - then)
            XCTAssertEqual(n, query == "missing" ? 0 : query.contains("-") ? 1 : count)
        }
        let oldest = try XCTUnwrap(store.records.last)
        let latest = try XCTUnwrap(store.add(.text("独立新增"), source: "Load"))
        XCTAssertFalse(store.accessible(oldest.id))
        XCTAssertEqual(store.records.count, count)
        XCTAssertTrue(store.matches(latest, query: "独立新增"))
        print("History load rows=\(count) startup=\(opened - start) queries=\(times) insert=\(clock - opened - times.reduce(0, +))")
    }

    func testRepeatedCaptureToHistoryStackCycleAndPanelTeardown() async throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
        let store = HistoryStore(directory: directory, days: 30)
        let panels = ImagePanels(availableScreens: { [] }, detect: { _ in [] })
        let app = AppController(defaults: defaults, store: store,
                                clipboard: ClipboardService(board: WorkflowBoard()), panels: panels)
        app.prefs.onboarded = true
        app.prefs.previewSeconds = 0
        let count = extended ? 100 : 6
        let start = clock
        for i in 0..<count {
            try autoreleasepool {
                let width = extended ? 1280 : 160, height = extended ? 720 : 90
                let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.setFillColor(red: CGFloat(i) / 100, green: 0.5, blue: 0.8, alpha: 1)
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                let image = NSImage(cgImage: try XCTUnwrap(context.makeImage()), size: .zero)
                app.beginStillCapture()
                app.receive(image, on: nil, restriction: nil)
                app.finishStillCapture()
                XCTAssertFalse(app.isCapturing)
            }
            if i.isMultiple(of: 5) { await Task.yield() }
        }
        let captured = clock
        let ids = panels.previewIDs
        XCTAssertEqual(ids.count, count)
        XCTAssertEqual(store.records.count, count)
        let face = try XCTUnwrap(ids.dropFirst(2).first)
        panels.cycleStack(from: face)
        panels.cycleStack(from: panels.previewIDs[2], backwards: true)
        XCTAssertEqual(panels.previewIDs, ids)
        panels.dismissPreview(face, all: false, stack: true)
        XCTAssertEqual(panels.previewIDs, Array(ids.prefix(2)))
        panels.closeAllPreviews()
        XCTAssertTrue(panels.previewIDs.isEmpty)
        XCTAssertFalse(panels.hasPendingPreview)
        for i in 0..<count {
            autoreleasepool {
                let panel = KeyPanel(contentRect: NSRect(x: 0, y: 50, width: 1120, height: 350),
                                     styleMask: .borderless, backing: .buffered, defer: false)
                panel.isReleasedWhenClosed = false
                app.panel = panel
                app.refreshPanel()
                app.historyDismissal?.beginFocus()
                app.historyMotion.present(panel, from: 0) {}
                if i.isMultiple(of: 2) { app.historyMotion.settle(panel) }
                app.historyDismissal?.outsideClick()
                app.closeHistory(animated: false)
                XCTAssertNil(panel.contentView)
                XCTAssertNil(app.historyDismissal)
                XCTAssertNil(app.historyPlayback.current)
                XCTAssertNil(app.panel)
            }
            await Task.yield()
        }
        print("Workflow load captures=\(count) captureSeconds=\(captured - start) panelSeconds=\(clock - captured) previews=\(panels.previewIDs.count)")
    }
}

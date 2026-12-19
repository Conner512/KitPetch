import AppKit
import SwiftUI
import XCTest
@testable import KitPetch

@MainActor
final class RecentPreviewBrowserTests: XCTestCase, PreviewFixtures {
    private func item(at date: Date, record: ClipRecord? = nil) -> RecentPreviews.Item {
        .init(reference: ShotReference(id: record?.id, capturedAt: date), record: record,
              file: nil, savedImage: nil, format: nil, contentRect: nil)
    }

    func testCountAndDayScopesUseDifferentLimitsAndFilterQuickRestore() {
        let calendar = Calendar.current
        let now = calendar.startOfDay(for: Date()).addingTimeInterval(3600)
        let options = (0..<24).map { item(at: now.addingTimeInterval(-Double($0))) }
        let browser = RecentPreviewBrowser(options: options, now: now, calendar: calendar)
        for (scope, count): (RecentPreviewScope, Int) in [(.five, 5), (.ten, 10), (.twenty, 20), (.today, 24)] {
            browser.setScope(scope)
            XCTAssertEqual(browser.visible.map(\.id), options.prefix(count).map(\.id))
        }
        XCTAssertEqual(browser.activate(options[6]), .only(options[6].id))
        browser.setScope(.five)
        XCTAssertNil(browser.activate(options[6]))
        XCTAssertEqual(browser.resolve(.first(3)), .multiple(Set(options.prefix(3).map(\.id))))
        XCTAssertNil(browser.resolve(.first(6)))
        XCTAssertNil(browser.resolve(.first(0)))
        let empty = RecentPreviewBrowser(options: [])
        XCTAssertNil(empty.resolve(.first(1)))
        XCTAssertEqual(empty.resolve(.cancel), .cancel)
    }

    func testLocalMidnightBoundariesAcrossDaylightSavingTime() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        // The previous day has 25 hours. Subtracting 24-hour intervals
        // would exclude the first hour of the oldest day in each scope.
        let midnight = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 2)))
        func start(_ day: Int) throws -> Date {
            try XCTUnwrap(calendar.date(byAdding: .day, value: day, to: midnight))
        }
        let dates = try [start(1), midnight, midnight.addingTimeInterval(-1), start(-2),
                         start(-2).addingTimeInterval(-1), start(-6), start(-6).addingTimeInterval(-1)]
        let options = dates.map { item(at: $0) }
        let browser = RecentPreviewBrowser(options: options, scope: .today, now: midnight, calendar: calendar)
        XCTAssertEqual(browser.visible.map(\.id), [options[1].id])
        XCTAssertEqual(browser.resolve(.first(5)), .multiple([options[1].id]))
        browser.setScope(.threeDays)
        XCTAssertEqual(browser.groups.compactMap(\.title).prefix(2), ["今天", "昨天"])
        XCTAssertEqual(browser.groups.flatMap(\.items).map(\.id), options[1...3].map(\.id))
        XCTAssertEqual(browser.timestamp(options[2]), "23:59")
        browser.setScope(.sevenDays)
        XCTAssertEqual(browser.visible.map(\.id), options[1...5].map(\.id))
    }

    func testMultiSelectionPersistsAcrossFiltersAndCannotSilentlyReplaceAnotherChoice() {
        let now = Date()
        let options = (0..<10).map { item(at: now.addingTimeInterval(-Double($0))) }
        let browser = RecentPreviewBrowser(options: options, scope: .ten)
        XCTAssertNil(browser.activate(options[8], extending: true))
        XCTAssertTrue(browser.selecting)
        browser.setScope(.five)
        for index in [4, 0, 3, 1] { XCTAssertNil(browser.activate(options[index])) }
        let selected = Set([8, 4, 0, 3, 1].map { options[$0].id })
        XCTAssertNil(browser.activate(options[2]))
        XCTAssertEqual(browser.selection, selected)
        XCTAssertEqual(browser.confirmation, .multiple(selected))
        XCTAssertNil(browser.resolve(.first(2)))
        XCTAssertEqual(browser.resolve(.cancel), .cancel)
        browser.activate(options[4])
        browser.activate(options[2])
        XCTAssertEqual(browser.confirmation?.selected(from: options).map(\.id), [0, 1, 2, 3, 8].map { options[$0].id })
        browser.toggleSelectionMode()
        XCTAssertFalse(browser.selecting)
        XCTAssertTrue(browser.selection.isEmpty)
        XCTAssertNil(browser.confirmation)
        browser.toggleSelectionMode()
        XCTAssertNil(browser.confirmation)
    }

    func testNonAdjacentRestoreLeavesOpenPreviewAndClipboardUntouched() async throws {
        let (app, board) = try owner(history: true)
        defer { app.panels.closeAllPreviews() }
        for scale in 1...3 { app.receive(DesignFixture.schedule(scale: scale), on: nil, restriction: nil) }
        let recent = app.panels.recent
        app.panels.closeAllPreviews()
        app.receive(DesignFixture.note(), on: nil, restriction: nil)
        let existing = app.panels.previewIDs
        let records = app.store.records
        let generation = board.changeCount
        let options = recent.choices(for: app)
        let browser = RecentPreviewBrowser(options: options)
        let newest = try XCTUnwrap(options.first)
        let oldest = try XCTUnwrap(options.last)
        browser.toggleSelectionMode()
        browser.activate(oldest)
        browser.activate(newest)
        let choice = try XCTUnwrap(browser.confirmation)
        await recent.restore(choice.selected(from: options), in: app)
        XCTAssertEqual(app.panels.previewIDs, existing + [newest.reference.sessionID, oldest.reference.sessionID])
        XCTAssertEqual(board.changeCount, generation)
        XCTAssertEqual(app.store.records, records)
    }

    func testMultiSelectButtonsAndRestoreDispatchOnlyOneChoice() async throws {
        _ = NSApplication.shared
        try XCTSkipUnless(NSScreen.screens.isEmpty, "仅测试离屏窗口。")
        let (app, _) = try owner(history: true)
        let today = Calendar.current.startOfDay(for: Date())
        let options = (0..<8).map { item(at: today.addingTimeInterval(TimeInterval(100 - $0))) }
        let browser = RecentPreviewBrowser(options: options)
        var choices: [RecentPreviews.Choice] = []
        let picker = RecentPreviewPicker(browser: browser, store: app.store) { choices.append($0) }
        let host = NSHostingView(rootView: picker)
        let frame = RecentPreviewLayout.frame(for: browser, in: NSRect(x: 0, y: 0, width: 1440, height: 900))
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        host.sizingOptions = []
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        func click(_ x: CGFloat, top: CGFloat) async throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type,
                    location: NSPoint(x: x, y: frame.height - top), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(60))
            host.layoutSubtreeIfNeeded()
        }
        try await click(frame.width - 104, top: 31)
        XCTAssertTrue(browser.selecting)
        try await click(130, top: 120)
        try await click(596, top: 120)
        XCTAssertEqual(browser.selection, [options[0].id, options[2].id])
        try await click(477, top: 31)
        XCTAssertEqual(browser.scope, .ten)
        XCTAssertTrue(choices.isEmpty)
        try await click(frame.width - 78, top: frame.height - 29)
        XCTAssertEqual(choices, [.multiple([options[0].id, options[2].id])])
    }

    func testTwoDaysOfPreviewsOnRegularAndNarrowDisplays() async throws {
        _ = NSApplication.shared
        let (app, _) = try owner(history: true)
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: today))
        var options: [RecentPreviews.Item] = []
        for (index, image) in try samples().enumerated() {
            let png = try XCTUnwrap(image.outputPNG())
            let id = try XCTUnwrap(app.store.add(.image(png), source: "KitPetch"))
            let minutes = [1115, 995, 904, 513, 1194, 958, 818, 612][index]
            let date = (index < 4 ? today : yesterday).addingTimeInterval(Double(minutes * 60))
            options.append(item(at: date, record: try XCTUnwrap(app.store.record(id))))
            let thumbnail = await app.store.loadThumbnail(id)
            XCTAssertNotNil(thumbnail)
        }
        let browser = RecentPreviewBrowser(options: options, scope: .threeDays, calendar: calendar)
        XCTAssertEqual(browser.groups.map { $0.items.count }, [4, 4])
        browser.toggleSelectionMode()
        for index in [0, 2, 5] { browser.activate(options[index]) }
        for (width, height, scheme): (CGFloat, CGFloat, ColorScheme) in [(1440, 900, .light), (800, 600, .dark)] {
            let screen = CGRect(x: -width, y: -100, width: width, height: height)
            let frame = RecentPreviewLayout.frame(for: browser, in: screen)
            XCTAssertTrue(screen.contains(frame))
            let picker = RecentPreviewPicker(browser: browser, store: app.store, choose: { _ in XCTFail("No action") })
            let host = NSHostingView(rootView: picker.environment(\.controlActiveState, .key).environment(\.colorScheme, scheme))
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            host.sizingOptions = []
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(180))
            host.layoutSubtreeIfNeeded()
            XCTAssertFalse(window.isVisible)
            XCTAssertEqual(host.bounds.size, frame.size)
            XCTAssertEqual(browser.selection.count, 3)
            guard let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"], !path.isEmpty else { continue }
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let name = scheme == .light ? "RecentPreviewBrowser.png" : "RecentPreviewBrowserCompact.png"
            try png.write(to: folder.appendingPathComponent(name), options: .atomic)
        }
    }

    // Application-like samples, including wide and portrait shapes. Never
    // read a user's screenshots, pasteboard, recordings or desktop.
    private func samples() throws -> [NSImage] {
        func screen<V: View>(_ width: CGFloat, _ height: CGFloat, _ color: Color,
                             @ViewBuilder content: () -> V) throws -> NSImage {
            let renderer = ImageRenderer(content: content().frame(width: width, height: height)
                .background(color).environment(\.colorScheme, .light))
            renderer.scale = 2
            return NSImage(cgImage: try XCTUnwrap(renderer.cgImage), size: NSSize(width: width, height: height))
        }
        let chart = try screen(360, 220, .white) {
            VStack(alignment: .leading, spacing: 16) {
                Text("本周访问量").font(.system(size: 21, weight: .semibold))
                HStack(alignment: .bottom, spacing: 14) {
                    ForEach([54, 82, 64, 110, 92, 75, 100], id: \.self) { value in
                        RoundedRectangle(cornerRadius: 5).fill(Color.blue.opacity(value == 110 ? 1 : 0.42))
                            .frame(width: 30, height: CGFloat(value))
                    }
                }
            }
        }
        let console = try screen(390, 206, Color(white: 0.12)) {
            Text("$ swift test\n\nBuild complete\n8 tests passed\n0 failures").lineSpacing(6)
                .font(.system(size: 20, design: .monospaced)).foregroundStyle(.mint)
                .frame(width: 324, alignment: .leading)
        }
        let message = try screen(320, 200, Color(white: 0.97)) {
            VStack(spacing: 16) {
                Text("明天几点开会？").padding(12).background(.white, in: Capsule()).frame(width: 280, alignment: .leading)
                Text("上午十点，会议室 A").padding(12).foregroundStyle(.white)
                    .background(.blue, in: Capsule()).frame(width: 280, alignment: .trailing)
            }.font(.system(size: 18))
        }
        let colors = try screen(340, 210, .white) {
            HStack(spacing: 0) {
                ForEach([Color.indigo, .purple, .pink, .orange, .yellow], id: \.self) { $0 }
            }.frame(width: 284, height: 152).clipShape(RoundedRectangle(cornerRadius: 14))
        }
        let calendar = try screen(210, 278, .white) {
            VStack(spacing: 12) {
                Text("星期五").font(.system(size: 24, weight: .medium)).foregroundStyle(.red)
                Text("18").font(.system(size: 96, weight: .light))
                Text("下午 3 点   设计评审").font(.system(size: 18))
            }
        }
        let weather = try screen(366, 220, .blue) {
            VStack(spacing: 8) {
                Image(systemName: "cloud.sun.fill").symbolRenderingMode(.multicolor).font(.system(size: 46))
                Text("18°").font(.system(size: 56, weight: .medium))
                Text("多云   最高 21°   最低 12°").font(.system(size: 18))
            }.foregroundStyle(.white)
        }
        return [chart, DesignFixture.schedule(), message, console, DesignFixture.note(), weather, calendar, colors]
    }
}

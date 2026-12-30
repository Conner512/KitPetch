import AppKit
import Combine
import SwiftUI
import XCTest
@testable import KitPetch

final class HistoryMergePanelTests: XCTestCase {
    @MainActor func testSyntheticMergePanels() async throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(directory: dir, days: 30)
        let details = try XCTUnwrap(store.add(.text("准备资料\n\n设备清单、测试记录和使用说明"), source: "文本编辑"))
        let address = try XCTUnwrap(store.add(.text("https://example.com/docs"), source: "Safari"))
        let png = try XCTUnwrap(DesignFixture.note().outputPNG())
        let imageID = try XCTUnwrap(store.add(.image(png), source: "预览"))
        let image = try XCTUnwrap(store.record(imageID))
        let schedule = try XCTUnwrap(store.add(.text("交付会议\n\n周一 上午 10:00\n会议室 A"), source: "备忘录"))
        let original = store.records
        var draft = HistoryTextSelection()
        for id in [schedule, details, address] {
            XCTAssertTrue(draft.toggle(try XCTUnwrap(store.record(id)), in: store))
        }
        func render(_ name: String, width: CGFloat, selected: HistoryTextSelection,
                    paste: Bool = true, dark: Bool = false) async throws {
            let panel = HistoryPanelView(store: store, targetName: "备忘录", paused: false, enabled: true,
                                         recognizedText: [image: "项目交付清单"],
                                         canPasteConfirmedText: paste,
                                         useRecognizedText: { _, _ in XCTFail("多选时不可使用 OCR") },
                                         requestRecognition: { _ in XCTFail("多选时无需识图") },
                                         mergeText: { _ in XCTFail("显示多选面板不能执行合并"); return false },
                                         merging: selected,
                                         perform: { _, _ in XCTFail("多选时不可执行单项操作") })
            XCTAssertNil(panel.recognition(for: image))
            panel.sendRecognizedText(image, paste: true)
            let frame = NSRect(x: 0, y: 0, width: width, height: HistoryPanelView.idealHeight)
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            defer { window.close() }
            let host = NSHostingView(rootView: panel.environment(\.controlActiveState, .key)
                .background(KP.glass, in: ClipboardGlass.shape))
            host.sizingOptions = []
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(120))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.bounds.size, frame.size)
            XCTAssertFalse(window.isVisible)
            guard let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"], !path.isEmpty else { return }
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(png.count, 3000)
            try png.write(to: folder.appendingPathComponent(name + ".png"), options: .atomic)
        }
        try await render("HistoryMerge", width: 1024, selected: draft)
        try await render("HistoryMergeDark", width: 1024, selected: draft, paste: false, dark: true)
        try await render("HistoryMergeNarrow", width: 424, selected: draft)
        try await render("HistoryMergeMinimum", width: 220, selected: draft, paste: false)
        try await render("HistoryMergeEmpty", width: 720, selected: HistoryTextSelection())
        XCTAssertEqual(store.records, original)
    }

    @MainActor func testSyntheticMergeClicks() async throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(directory: dir, days: 30)
        let first = try XCTUnwrap(store.add(.text("甲"), source: "测试"))
        let second = try XCTUnwrap(store.add(.text("乙"), source: "测试"))
        let png = try XCTUnwrap(DesignFixture.note().outputPNG())
        _ = try XCTUnwrap(store.add(.image(png), source: "测试"))
        let third = try XCTUnwrap(store.add(.text("丙"), source: "测试"))
        _ = try XCTUnwrap(store.saveTemplate(first, name: "模板"))
        let original = store.records
        var submissions = [[UUID]]()
        let plainText = PassthroughSubject<Void, Never>()
        let panel = HistoryPanelView(store: store, targetName: "模拟输入框", paused: false, enabled: true,
                                     pasteSelectedText: plainText, canPasteConfirmedText: true,
                                     mergeText: { items in
                                         submissions.append(items.map(\.id))
                                         return submissions.count > 1
                                     }, perform: { _, _ in XCTFail("不应触发单条操作") })
        let frame = NSRect(x: 0, y: 0, width: 1024, height: HistoryPanelView.idealHeight)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: panel.environment(\.locale, Locale(identifier: "zh-Hans")))
        host.sizingOptions = []
        window.contentView = host
        window.alphaValue = 0
        window.order(.below, relativeTo: 0)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(160))
        // Send events directly to this fixture window, never to the desktop.
        func click(_ x: CGFloat, _ row: CGFloat? = nil) async throws {
            let y = row ?? (host.bounds.height - HistoryPanelView.headerHeight / 2)
            host.layoutSubtreeIfNeeded()
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(60))
        }
        try await click(900) // 多选
        try await click(960, 39) // 空选择
        plainText.send()
        for index in [3, 0, 1, 2, 0, 0] { try await click(120, 353 - 62 * CGFloat(index)) }
        try await click(430)  // 切换到文本
        try await click(659) // 收藏模板不可选
        try await click(120, 353)
        XCTAssertTrue(submissions.isEmpty)
        try await click(960, 39)
        XCTAssertEqual(submissions, [[first, second, third]])
        XCTAssertEqual(store.records, original)
        try await click(375) // 全部
        try await click(982) // 取消
        try await click(900)
        try await click(960, 39)
        XCTAssertEqual(submissions.count, 1)
        try await click(120, 229)
        try await click(120, 353)
        store.delete(second)
        try await Task.sleep(for: .milliseconds(80))
        try await click(960, 39) // 失效后不可只提交其余项
        try await click(960, 39)
        XCTAssertEqual(submissions.count, 1)
        try await click(120, 353)
        try await click(960, 39)
        try await click(960, 39) // 成功后不可重复提交
        XCTAssertEqual(submissions, [[first, second, third], [third]])
    }
}

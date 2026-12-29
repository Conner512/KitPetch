import AppKit
import SwiftUI
import XCTest
@testable import KitPetch

final class HistoryTextPanelTests: XCTestCase {
    @MainActor func testRecognitionRequiresExplicitActionAndCurrentRevision() throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(directory: dir, days: 7)
        let id = try XCTUnwrap(store.add(.image(try XCTUnwrap(DesignFixture.note().outputPNG())), source: "测试"))
        let item = try XCTUnwrap(store.record(id))
        let message = "连接失败：端口无响应\nERR_O0I1 — 192.0.2.17:443"
        var sent = [Bool]()
        func panel(_ target: String?, allow: Bool = true,
                   destination: PasteDestination = .activeApp) -> HistoryPanelView {
            HistoryPanelView(store: store, targetName: target, paused: false, enabled: true,
                             destination: destination, recognizedText: [item: message],
                             canPasteConfirmedText: allow, useRecognizedText: {
                XCTAssertEqual($0, item)
                sent.append($1)
            }, perform: { _,_ in XCTFail("OCR must not trigger an ordinary image action") })
        }
        let active = panel("备忘录")
        XCTAssertEqual(active.recognition(for: item), message)
        XCTAssertEqual(HistoryAction.primary(for: item), .paste)
        XCTAssertEqual(store.records, [item])
        XCTAssertTrue(sent.isEmpty)
        for fallback in [panel(nil), panel("备忘录", allow: false), panel("备忘录", destination: .clipboard)] {
            fallback.sendRecognizedText(item, paste: true)
        }
        XCTAssertTrue(sent.isEmpty)
        panel(nil).sendRecognizedText(item, paste: false)
        active.sendRecognizedText(item, paste: true)
        XCTAssertEqual(sent, [false, true])
        XCTAssertTrue(store.replaceImage(id: id, png: try XCTUnwrap(DesignFixture.schedule().outputPNG())))
        XCTAssertNil(active.recognition(for: item))
        let changed = try XCTUnwrap(store.record(id))
        XCTAssertNil(active.recognition(for: changed))
        active.sendRecognizedText(item, paste: false)
        store.delete(id)
        active.sendRecognizedText(item, paste: true)
        XCTAssertEqual(sent, [false, true])
    }

    @MainActor func testTemplateDraftDoesNotAlterSourceOrReviveAStaleSelection() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(directory: dir, days: 7)
        let text = "今天完成\n\n明天计划\n\n后续跟进\n"
        let source = try XCTUnwrap(store.add(.text(text), source: "备忘录"))
        let draft = HistoryTemplateDraft(item: try XCTUnwrap(store.record(source)))
        for invalid in ["  ", "日报\n模板", String(repeating: "字", count: 81)] {
            XCTAssertNil(draft.apply(in: store, name: invalid))
        }
        for n in 1...8 { XCTAssertNotNil(store.add(.text("临时文本 \(n)"), source: "备忘录")) }
        XCTAssertEqual(store.records.last?.id, source)
        let id = try XCTUnwrap(draft.apply(in: store, name: " 日报模板 "))
        XCTAssertEqual(store.templateID(for: source), id)
        XCTAssertTrue(store.matches(id, query: "日报模板"))
        XCTAssertEqual(store.content(source), .text(text))
        let saved = try XCTUnwrap(store.record(id))
        XCTAssertEqual(HistoryAction.primary(for: saved), .paste)
        XCTAssertTrue(store.clear())
        XCTAssertNil(draft.apply(in: store, name: "旧记录"))
        let rename = HistoryTemplateDraft(item: saved)
        XCTAssertEqual(rename.apply(in: store, name: "日常总结"), id)
        XCTAssertTrue(store.matches(id, query: "后续跟进"))
        XCTAssertEqual(store.content(id), .text(text))
        XCTAssertNil(rename.apply(in: store, name: "过期名称"))
        XCTAssertEqual(store.templateName(id), "日常总结")
    }

    @MainActor func testTextFeaturesAtRegularAndShortDockWidths() async throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(directory: dir, days: 30)
        let sample = "今天完成\n\n明天计划\n\n后续跟进"
        let source = try XCTUnwrap(store.add(.text(sample), source: "备忘录"))
        let template = try XCTUnwrap(store.saveTemplate(source, name: "日报模板"))
        let note = try XCTUnwrap(store.add(.image(try XCTUnwrap(DesignFixture.note().outputPNG())), source: "预览"))
        let plan = try XCTUnwrap(store.add(.image(try XCTUnwrap(DesignFixture.schedule().outputPNG())), source: "KitPetch"))
        var data = [try XCTUnwrap(store.record(plan)): "本周安排\n周一 准备资料\n周二 联调验证\n周三 整理记录",
                    try XCTUnwrap(store.record(note)): "项目交付清单\n设备清单\n测试记录\n使用说明"]
        func render<V: View>(_ view: V, _ name: String, _ width: CGFloat, dark: Bool = false) async throws {
            let size = CGSize(width: width, height: HistoryPanelView.idealHeight)
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless,
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            defer { window.close() }
            let host = NSHostingView(rootView: view.environment(\.controlActiveState, .key)
                .background(KP.glass, in: ClipboardGlass.shape))
            host.sizingOptions = []
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(120))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.bounds.size, size)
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
        var requests = Set<ClipRecord>()
        func panel(paste: Bool, templates: Bool = false) -> HistoryPanelView {
            HistoryPanelView(store: store, targetName: paste ? "备忘录" : nil, paused: false, enabled: true,
                             recognizedText: data, canPasteConfirmedText: paste,
                             useRecognizedText: { _, _ in XCTFail("Presentation cannot paste text") },
                             requestRecognition: { requests.insert($0) }, showingTemplates: templates,
                             perform: { _, _ in XCTFail("Presentation cannot activate a card") })
        }
        try await render(panel(paste: true), "HistoryRecognition", 846)
        XCTAssertEqual(requests, Set(data.keys))
        try await render(panel(paste: false), "HistoryRecognitionCompact", 220, dark: true)
        try await render(panel(paste: true), "HistoryRecognitionNarrow", 424)
        // Seven distinct records exercise the six-row viewport and the
        // overflow path without writing anything to the system pasteboard.
        for value in ["待办清单\n校对文档\n导出 PDF", "会议记录\n确认工作安排\n准备会议材料", "https://example.org/project/kitpetch"] {
            _ = try XCTUnwrap(store.add(.text(value), source: "备忘录"))
        }
        let latest = try XCTUnwrap(store.add(.image(try XCTUnwrap(DesignFixture.schedule(scale: 3).outputPNG())),
                                             source: "KitPetch"))
        data[try XCTUnwrap(store.record(latest))] = "本周安排\n周一 准备资料\n周二 联调验证\n周三 整理记录"
        XCTAssertEqual(store.records.count, 7)
        let thumbnail = await store.loadThumbnail(latest)
        let pixels = try XCTUnwrap(try XCTUnwrap(thumbnail).cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertGreaterThanOrEqual(pixels.width, 620) // Two pixels per point even at a 2048 pt Dock.
        XCTAssertLessThanOrEqual(pixels.width, 672)
        try await render(panel(paste: true), "HistorySixCards", 1524)
        try await render(panel(paste: false), "HistorySixCardsDark", 1440, dark: true)
        for (name, value) in [("会议纪要", "会议主题\n主要结论\n待办事项"), ("现场交接", "交接内容\n接收人\n备注")] {
            let id = try XCTUnwrap(store.add(.text(value), source: "备忘录"))
            XCTAssertNotNil(store.saveTemplate(id, name: name))
        }
        _ = try XCTUnwrap(store.add(.text("https://example.org/\r\nproject/kitpetch/\nquick-start"), source: "预览"))
        try await render(panel(paste: true), "HistorySingleLine", 640)
        try await render(panel(paste: false), "HistorySingleLineCompact", 220, dark: true)
        XCTAssertTrue(store.clear())
        try await render(panel(paste: true, templates: true), "HistoryTemplates", 640)
        let draft = HistoryTemplateDraft(item: try XCTUnwrap(store.record(template)))
        let editor = HistoryTemplateEditor(draft: draft, store: store, dismiss: { _ in })
            .modifier(ClipboardGlass(solid: true))
        try await render(editor, "HistoryTemplateName", 424)
        try await render(editor, "HistoryTemplateNameCompact", 220, dark: true)
    }
}


extension HistoryTextPanelTests {
    @MainActor func testSyntheticRecognitionAndTemplateClicks() async throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(directory: dir, days: 30)
        let source = try XCTUnwrap(store.add(.text("今天完成\n明天计划\n后续跟进"), source: "测试"))
        let template = try XCTUnwrap(store.saveTemplate(source, name: "日报模板"))
        let png = try XCTUnwrap(DesignFixture.note().outputPNG())
        let id = try XCTUnwrap(store.add(.image(png), source: "测试"))
        let item = try XCTUnwrap(store.record(id))
        let original = store.records
        var recognized = [Bool]()
        var actions = [HistoryAction]()
        var targets = [UUID?]()
        let panel = HistoryPanelView(store: store, targetName: "模拟输入框", paused: false, enabled: true,
                                     recognizedText: [item: "项目交付清单\n设备清单"],
                                     canPasteConfirmedText: true, useRecognizedText: { record, paste in
            XCTAssertEqual(record, item)
            recognized.append(paste)
        }, perform: { action, id in
            actions.append(action)
            targets.append(id)
        })
        let host = NSHostingView(rootView: panel.environment(\.locale, Locale(identifier: "zh-Hans")))
        let frame = NSRect(x: 0, y: 0, width: 1024, height: HistoryPanelView.idealHeight)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        host.sizingOptions = []
        window.contentView = host
        window.alphaValue = 0
        window.order(.below, relativeTo: 0)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(160))

        // Dispatch to this test window only. The callbacks above record
        // intent without accessing the system clipboard or posting keys.
        func click(_ x: CGFloat, _ y: CGFloat) async throws {
            host.layoutSubtreeIfNeeded()
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(60))
        }
        XCTAssertTrue(recognized.isEmpty)
        try await click(420, 89)   // 查看识别文字
        try await click(420, 89)   // 返回原图
        XCTAssertTrue(recognized.isEmpty)
        try await click(854, 89)  // 粘贴图片中的文字
        XCTAssertEqual(recognized, [true])
        try await click(948, 89)  // 复制文字
        XCTAssertEqual(recognized, [true, false])
        XCTAssertTrue(actions.isEmpty)
        try await click(120, 291) // 选中第二行文本
        XCTAssertTrue(actions.isEmpty)
        try await click(475, 39)  // 去换行粘贴
        XCTAssertEqual(actions, [.pasteSingleLine])
        XCTAssertEqual(targets, [source])
        XCTAssertEqual(store.records, original)
        XCTAssertEqual(store.content(id), .image(png))
        try await click(659, host.bounds.height - HistoryPanelView.headerHeight / 2) // 收藏
        try await click(475, 39)   // 去换行粘贴
        XCTAssertEqual(actions, [.pasteSingleLine, .pasteSingleLine])
        XCTAssertEqual(targets, [source, template])
        try await click(855, 39)   // 复制选中的模板
        XCTAssertEqual(actions, [.pasteSingleLine, .pasteSingleLine, .copy])
        XCTAssertEqual(targets, [source, template, template])
        XCTAssertEqual(recognized, [true, false])
    }
}

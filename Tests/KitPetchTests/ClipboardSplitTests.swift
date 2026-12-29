import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import KitPetch

@MainActor
final class ClipboardSplitTests: XCTestCase {
    func testLocaleAndSourceLabelsDoNotChangeStoredValues() {
        let en = HistoryLabels(Locale(identifier: "en-US"))
        let zh = HistoryLabels(Locale(identifier: "zh-Hans"))
        XCTAssertEqual(en.source("前台 · Safari"), "Frontmost · Safari")
        XCTAssertEqual(zh.source("前台 · Safari"), "前台 · Safari")
        XCTAssertEqual(en.filter(nil), "Favorites")
        XCTAssertEqual(zh.filter(.video), "视频")
        XCTAssertEqual(en.pause(.custom), "Pause for…")
        XCTAssertEqual(zh.pause(.resume), "恢复记录")
        let date = Date(timeIntervalSinceReferenceDate: 0)
        XCTAssertEqual(en.age(date, now: date.addingTimeInterval(125)), "2m ago")
        XCTAssertEqual(zh.age(date, now: date.addingTimeInterval(125)), "2 分钟前")
    }

    /// NSHostingView renders only this fixture. No screen, pasteboard or
    /// application-support directory is read for these tests.
    func testSplitPanelsAndMotion() async throws {
        _ = NSApplication.shared
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let folder = ProcessInfo.processInfo.environment["KITPETCH_CLIPBOARD_ART"].map { URL(fileURLWithPath: $0) }
        if let folder { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let now = Date()
        var clock = now.addingTimeInterval(-1800)
        let store = HistoryStore(directory: base, days: 30, now: { clock })
        func add(_ value: ClipContent, _ source: String, minutes: Int) throws -> ClipRecord {
            clock = now.addingTimeInterval(-Double(minutes * 60 + 15))
            let id = try XCTUnwrap(store.add(value, source: source))
            return try XCTUnwrap(store.record(id))
        }
        _ = try add(.text("Notes for the next meeting"), "Notes", minutes: 26)
        _ = try add(.files([base.appendingPathComponent("Demo 10.09.00.mp4")]), "Finder", minutes: 15)
        _ = try add(.files(["KitPetch.pdf", "Sample.xlsx", "Sample.png", "Archive.zip"].map { base.appendingPathComponent($0) }),
                    "Finder", minutes: 12)
        let url = try add(.text("https://example.com/docs"), "Safari", minutes: 10)
        let note = try add(.text("Weekly design review\n\nMonday · 10:00\n\nBring the new screenshots and a sample recording."), "Notes", minutes: 5)
        let favorite = try add(.text("KitPetch · 发布前检查\n\n核对截图和录制\n验证编辑与导出\n回归测试"), "Notes", minutes: 2)
        _ = try XCTUnwrap(store.saveTemplate(favorite.id, name: "发布前检查"))
        let image = try add(.image(try XCTUnwrap(DesignFixture.schedule().outputPNG())), "KitPetch", minutes: 0)
        let original = store.records
        let templates = store.templates
        let draft = try XCTUnwrap(HistoryTextSelection(validating: [url, favorite, note]))
        func render(_ name: String, width: CGFloat = 960, english: Bool = false, dark: Bool = false,
                    filter: HistoryFilter = .all, merge: HistoryTextSelection? = nil) async throws {
            let view = HistoryPanelView(store: store, targetName: "Notes", paused: false, enabled: true,
                                        recognizedText: [image: "本周安排\n周一 准备资料\n周二 联调验证\n周三 整理记录"],
                                        canPasteConfirmedText: true, filter: filter, merging: merge,
                                        perform: { _, _ in XCTFail("Rendering cannot perform any clipboard action") })
            let host = NSHostingView(rootView: view
                .environment(\.locale, Locale(identifier: english ? "en-US" : "zh-Hans"))
                .environment(\.controlActiveState, .key)
                .background(KP.glass, in: ClipboardGlass.shape))
            let bounds = CGRect(x: 0, y: 0, width: width, height: HistoryPanelView.idealHeight)
            let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.backgroundColor = .clear
            window.isOpaque = false
            defer { window.close() }
            host.sizingOptions = []
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(180))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.bounds.size, bounds.size)
            XCTAssertFalse(window.isVisible)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(png.count, 3000)
            guard let folder else { return }
            try png.write(to: folder.appendingPathComponent(name + ".png"))
            if name == "Clipboard-Light" {
                try renderSlide(host: host, window: window, at: folder.appendingPathComponent("Clipboard-Slide.gif"))
            }
        }

        try await render("Clipboard-Light")
        try await render("Clipboard-Dark", dark: true)
        try await render("Clipboard-English", english: true, dark: true, filter: .text)
        try await render("Clipboard-Merge", merge: draft)
        try await render("Clipboard-Narrow", width: 420, english: true, filter: .file)
        try await render("Clipboard-Minimum", width: 220, english: true)
        XCTAssertEqual(store.records, original)
        XCTAssertEqual(store.templates, templates)
    }

    /// Evaluate the production slide curve on an offscreen, clipped AppKit
    /// viewport, sampling the native view instead of the user's desktop.
    private func renderSlide(host: NSView, window: NSWindow, at url: URL) throws {
        let size = host.bounds.size
        let viewport = NSView(frame: host.bounds)
        viewport.clipsToBounds = true
        viewport.wantsLayer = true
        viewport.layer?.backgroundColor = NSColor(srgbRed: 0.80, green: 0.85, blue: 0.91, alpha: 1).cgColor
        window.contentView = viewport
        host.autoresizingMask = []
        viewport.addSubview(host)
        let slide = HistorySlide(target: CGRect(origin: .zero, size: size), screenBottom: 0)
        let output = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, 23, nil))
        CGImageDestinationSetProperties(output, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        for index in 0...22 {
            let closing = index > 12
            let t = closing ? CGFloat(index - 12) / 10 : CGFloat(index) / 12
            let fraction = HistorySlide.fraction(at: t, closing: closing, start: closing ? 1 : 0)
            host.frame = slide.content(at: fraction)
            viewport.layoutSubtreeIfNeeded()
            let snapshot = try XCTUnwrap(viewport.bitmapImageRepForCachingDisplay(in: viewport.bounds))
            viewport.cacheDisplay(in: viewport.bounds, to: snapshot)
            let delay: Double = index == 12 ? 1.4 : index == 22 ? 0.4 : 0.02
            CGImageDestinationAddImage(output, try XCTUnwrap(snapshot.cgImage),
                                       [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(output))
    }
}

extension ClipboardSplitTests {
    func testSingleDoubleClickAndFooterUseCurrentRevisionOnly() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HistoryStore(directory: directory, days: 7)
        let file = try XCTUnwrap(store.add(.files([directory.appendingPathComponent("example.pdf")]), source: "Finder"))
        let text = try XCTUnwrap(store.add(.text("First\nSecond"), source: "Notes"))
        let image = try XCTUnwrap(store.add(.image(try XCTUnwrap(DesignFixture.note().outputPNG())), source: "KitPetch"))
        let original = store.records
        var actions = [HistoryAction]()
        var targets = [UUID]()
        let panel = HistoryPanelView(store: store, targetName: "Fixture", paused: false, enabled: true,
                                     canPasteConfirmedText: true) { action, id in
            actions.append(action)
            if let id { targets.append(id) }
        }
        let bounds = CGRect(x: 0, y: 0, width: 1024, height: HistoryPanelView.idealHeight)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: panel.environment(\.locale, Locale(identifier: "zh-Hans")))
        host.sizingOptions = []
        window.contentView = host
        window.alphaValue = 0
        window.order(.below, relativeTo: 0)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        func click(x: CGFloat, y: CGFloat, count: Int = 1) async throws {
            for index in 1...count {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y),
                        modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, eventNumber: index, clickCount: index, pressure: 1))
                    window.sendEvent(event)
                }
                try await Task.sleep(for: .milliseconds(55))
            }
            host.layoutSubtreeIfNeeded()
        }
        try await click(x: 125, y: 291)
        XCTAssertTrue(actions.isEmpty)
        try await click(x: 960, y: 39)
        XCTAssertEqual(actions, [.paste])
        XCTAssertEqual(targets, [text])
        try await click(x: 120, y: 229, count: 2)
        XCTAssertEqual(actions, [.paste, .copy])
        try await click(x: 120, y: 353, count: 2)
        XCTAssertEqual(actions, [.paste, .copy, .paste])
        XCTAssertEqual(targets, [text, file, image])
        XCTAssertEqual(store.records, original)
        XCTAssertTrue(store.replaceImage(id: image, png: try XCTUnwrap(DesignFixture.schedule().outputPNG())))
        try await Task.sleep(for: .milliseconds(130))
        XCTAssertFalse(store.isCurrentAndAccessible(try XCTUnwrap(original.first)))
        try await click(x: 960, y: 39)
        XCTAssertEqual(actions, [.paste, .copy, .paste, .paste])
        XCTAssertEqual(targets.last, image)
        XCTAssertEqual(store.records.map(\.id), original.map(\.id))
    }
}

extension ClipboardSplitTests {
    func testPanelKeyRoutingRespectsSearchAndRepeat() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HistoryStore(directory: directory, days: 7)
        for i in 1...12 { XCTAssertNotNil(store.add(.text("Sample item \(i)"), source: "Fixture")) }
        let original = store.records
        var actions = [HistoryAction]()
        var targets = [UUID]()
        let panel = HistoryPanelView(store: store, targetName: "Fixture", paused: false, enabled: true) { action, id in
            actions.append(action)
            if let id { targets.append(id) }
        }
        let bounds = CGRect(x: 0, y: 0, width: 1024, height: HistoryPanelView.idealHeight)
        let window = KeyPanel(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: panel.environment(\.locale, Locale(identifier: "zh-Hans")))
        host.sizingOptions = []
        window.contentView = host
        window.alphaValue = 0
        window.order(.below, relativeTo: 0)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        // Exercise the live panel's handler directly. XCTest may have no
        // key window, and no event should ever reach a desktop app.
        func observer(in view: NSView) -> HistoryKeyEvents.Observer? {
            if let keys = view as? HistoryKeyEvents.Observer { return keys }
            for child in view.subviews {
                if let keys = observer(in: child) { return keys }
            }
            return nil
        }
        func key(_ code: UInt16, _ string: String, flags: NSEvent.ModifierFlags = [],
                 repeated: Bool = false, editing: Bool = false) async throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: string, charactersIgnoringModifiers: string, isARepeat: repeated, keyCode: code))
            let handle = try XCTUnwrap(observer(in: host)?.handler)
            XCTAssertEqual(handle(event, editing), !editing || code == 48)
            try await Task.sleep(for: .milliseconds(45))
            host.layoutSubtreeIfNeeded()
        }
        for _ in 0..<8 { try await key(125, "\u{F701}") }
        try await key(49, " ")
        try await key(8, "c", flags: .command)
        try await key(36, "\r")
        XCTAssertEqual(actions, [.preview, .copy, .paste])
        XCTAssertEqual(targets, Array(repeating: original[8].id, count: 3))
        try await key(51, "\u{7f}", repeated: true)
        try await key(3, "f", flags: .command)
        try await key(51, "\u{7f}", editing: true)
        XCTAssertEqual(actions, [.preview, .copy, .paste])
        try await key(48, "\t", editing: true)
        try await key(126, "\u{F700}")
        try await key(36, "\r")
        XCTAssertEqual(targets.last, original[7].id)
        try await key(53, "\u{1b}")
        XCTAssertEqual(actions, [.preview, .copy, .paste, .paste, .close])
        XCTAssertEqual(store.records, original)
    }
}

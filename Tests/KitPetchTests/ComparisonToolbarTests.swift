import AppKit
import SwiftUI
import XCTest
@testable import KitPetch

@MainActor
final class ComparisonToolbarTests: XCTestCase {
    private func pair() throws -> ComparisonWorkspace {
        let old = try XCTUnwrap(StillFormat.pixels(of: DesignFixture.note()))
        let current = try XCTUnwrap(StillFormat.pixels(of: DesignFixture.schedule()))
        return ComparisonWorkspace(old: old, current: current)
    }

    func testActiveInkFollowsSelectionChangesBothSidesAndCommitsTextOnlyOnce() throws {
        let pair = try pair()
        let left = pair.canvas(.history), right = pair.canvas(.current)
        let a = CGPoint(x: 40, y: 90), b = CGPoint(x: 140, y: 120)
        let box = EditorMark(kind: .rect, a: a, b: b, ink: .green, weight: 8)
        let arrow = EditorMark(kind: .arrow, a: a, b: b, ink: .orange, weight: 5)
        left.document.put(box)
        right.document.put(arrow)
        left.selected = box.id
        XCTAssertEqual(pair.ink, .green)
        pair.ink = .blue
        XCTAssertEqual(left.document.state.marks.first?.ink, .blue)
        XCTAssertEqual(right.document.state.marks.first?.ink, .orange)
        pair.undo()
        XCTAssertEqual(left.document.state.marks, [box])
        pair.redo()
        XCTAssertEqual(left.document.state.marks.first?.ink, .blue)
        right.selected = arrow.id
        XCTAssertEqual(pair.ink, .orange)
        pair.ink = .purple
        XCTAssertEqual(right.document.state.marks.first?.ink, .purple)
        XCTAssertEqual(left.document.state.marks.first?.ink, .blue)
        pair.choose(.text)
        let text = EditorMark(kind: .text("说明"), a: a, b: a, ink: .blue, weight: 18)
        left.editText(text)
        XCTAssertEqual(pair.ink, .blue)
        pair.ink = .white
        pair.ink = .orange
        XCTAssertEqual(left.textDraft.wrappedValue?.ink, .orange)
        XCTAssertEqual(left.document.state.marks.count, 1)
        pair.commitText()
        XCTAssertEqual(left.document.state.marks.last?.ink, .orange)
        pair.undo()
        XCTAssertEqual(left.document.state.marks.count, 1)
        pair.choose(.ellipse)
        XCTAssertEqual(pair.canvas(.history).brush.ink, .orange)
    }

    func testColorChangesNeverAlterRedactionTools() throws {
        let pair = try pair()
        pair.ink = .purple
        for tool in [ComparisonWorkspace.Tool.cover, .mosaic] {
            pair.choose(tool)
            XCTAssertFalse(pair.canChangeInk)
            XCTAssertEqual(pair.ink, .black)
            let pane = pair.canvas(.current)
            let mark = try XCTUnwrap(pane.brush.mark(at: .zero, scale: 1))
            pane.document.put(mark)
            pair.choose(.move)
            pane.selected = mark.id
            XCTAssertFalse(pair.canChangeInk)
            pair.ink = .white
            XCTAssertEqual(pair.ink, .black)
            XCTAssertEqual(pane.document.state.marks.last, mark)
        }
        pair.choose(.rectangle)
        XCTAssertTrue(pair.canChangeInk)
        XCTAssertEqual(pair.ink, .purple)
    }

    private func click(_ window: NSWindow, at point: CGPoint) async throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            window.sendEvent(event)
        }
        try await Task.sleep(for: .milliseconds(120))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    func testLinkButtonRestoresBothVisiblePanesInOneClick() async throws {
        _ = NSApplication.shared
        try XCTSkipUnless(NSScreen.screens.isEmpty, "仅在无显示器的离屏测试窗口中模拟点击。")
        let pair = try pair()
        let mark = EditorMark(kind: .ellipse, a: CGPoint(x: 18, y: 38), b: CGPoint(x: 68, y: 94),
                              ink: .green, weight: 6)
        pair.canvas(.history).document.put(mark)
        var copies = 0
        let view = VStack(spacing: 0) {
            ComparisonTools(pair: pair, canSlide: false, sideBySide: .constant(true),
                            compact: true, busy: false, copy: { copies += 1 }, export: { XCTFail() })
                .frame(height: 46)
            ComparisonPairStage(pair: pair, historyDate: "历史日期", currentDate: "当前日期", density: 2)
        }
        let host = NSHostingView(rootView: view.environment(\.controlActiveState, .key))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 740, height: 360),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        host.sizingOptions = []
        window.contentView = host
        window.orderFrontRegardless()
        func panes(_ root: NSView) -> [ComparisonPane.Surface] {
            if let pane = root as? ComparisonPane.Surface { return [pane] }
            return root.subviews.flatMap { panes($0) }
        }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(130))
        let surfaces = panes(host)
        XCTAssertEqual(surfaces.count, 2)
        let viewport = try XCTUnwrap(surfaces.first?.bounds.size)
        let initial = surfaces.map { $0.editor.frame }
        pair.zoom(.current, to: 4, size: viewport, density: 2)
        pair.pan(.history, by: CGPoint(x: 75, y: 35), size: viewport, density: 2)
        try await Task.sleep(for: .milliseconds(100))
        for (pane, origin) in zip(surfaces, initial) { XCTAssertNotEqual(pane.editor.frame, origin) }
        try await click(window, at: CGPoint(x: 128, y: 337))
        XCTAssertFalse(pair.linked)
        XCTAssertEqual(surfaces.map { $0.editor.frame }, initial)
        XCTAssertEqual(pair.document(.history).state.marks, [mark])
        XCTAssertEqual(pair.camera(.history), .init())
        XCTAssertEqual(pair.camera(.current), .init())
        pair.zoom(.history, to: 2, size: viewport, density: 2)
        XCTAssertNil(pair.camera(.current).zoom)
        try await click(window, at: CGPoint(x: 128, y: 337))
        XCTAssertTrue(pair.linked)
        XCTAssertEqual(pair.camera(.current).zoom, 2)
        try await click(window, at: CGPoint(x: 603, y: 337))
        XCTAssertEqual(copies, 1)
    }

    func testOneClickOpensSevenDistinctColorsAndAppliesThePickedSwatch() async throws {
        let app = NSApplication.shared
        try XCTSkipUnless(NSScreen.screens.isEmpty, "仅在无显示器时测试弹出色盘。")
        let pair = try pair()
        pair.choose(.rectangle)
        let mark = EditorMark(kind: .rect, a: .zero, b: .init(x: 120, y: 80), ink: .purple, weight: 8)
        let canvas = pair.canvas(.history)
        canvas.document.put(mark)
        canvas.selected = mark.id
        let tools = ComparisonTools(pair: pair, canSlide: true, sideBySide: .constant(true),
                            compact: true, busy: false, copy: { XCTFail() }, export: { XCTFail() })
        let host = NSHostingView(rootView: tools.environment(\.controlActiveState, .key).background(KP.background))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 740, height: 46),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        host.sizingOptions = []
        window.contentView = host
        window.orderFrontRegardless()

        func render(_ view: NSView, _ name: String) throws -> NSBitmapImageRep {
            view.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            if let dir = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] {
                let folder = URL(fileURLWithPath: dir, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                try data.write(to: folder.appendingPathComponent(name + ".png"))
            }
            return rep
        }

        // Compare original samples, avoiding any display profile applied by colorAt.
        func matches(_ rep: NSBitmapImageRep, x: Int, y: Int, ink: EditorInk) -> Bool {
            var pixel = [Int](repeating: 0, count: rep.samplesPerPixel)
            rep.getPixel(&pixel, atX: x, y: y)
            let sample = ink.color
            return zip(pixel, [sample.redComponent, sample.greenComponent, sample.blueComponent])
                .allSatisfy { abs(CGFloat($0) / 255 - $1) < 0.04 }
        }

        for (scheme, name, choice) in [(NSAppearance.Name.aqua, "Light", EditorInk.blue), (.darkAqua, "Dark", .green)] {
            window.appearance = NSAppearance(named: scheme)
            try await Task.sleep(for: .milliseconds(120))
            let rep = try render(host, "ComparisonToolbar" + name)
            let density = CGFloat(rep.pixelsWide) / host.bounds.width
            let pixels = (rep.pixelsWide/2..<rep.pixelsWide*3/4).filter {
                matches(rep, x: $0, y: rep.pixelsHigh/2, ink: pair.ink)
            }
            let middle = try XCTUnwrap(pixels.dropFirst(pixels.count / 2).first)
            let visible = app.windows.filter(\.isVisible)
            try await click(window, at: CGPoint(x: CGFloat(middle) / density, y: host.bounds.midY))
            let popover = try XCTUnwrap(app.windows.first { $0.isVisible && !visible.contains($0) })
            let view = try XCTUnwrap(popover.contentView)
            let swatches = try render(view, "ComparisonPalette" + name)
            let scale = CGFloat(swatches.pixelsWide) / view.bounds.width
            let step = (EditorPalette.width - 24) / CGFloat(EditorInk.allCases.count - 1)
            for (i, ink) in EditorInk.allCases.enumerated() {
                let x = view.bounds.midX + CGFloat(i - 3) * step
                XCTAssertTrue(matches(swatches, x: Int(x * scale),
                    y: Int((view.bounds.midY - 6) * scale), ink: ink), ink.rawValue)
            }
            let index = try XCTUnwrap(EditorInk.allCases.firstIndex(of: choice))
            try await click(popover, at: CGPoint(x: view.bounds.midX + CGFloat(index - 3) * step, y: view.bounds.midY))
            XCTAssertEqual(pair.ink, choice)
            XCTAssertEqual(canvas.document.state.marks.first?.ink, choice)
            try await Task.sleep(for: .milliseconds(180))
            XCTAssertFalse(popover.isVisible)
        }
    }
}

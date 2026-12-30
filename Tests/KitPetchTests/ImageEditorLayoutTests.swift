import SwiftUI
import XCTest
@testable import KitPetch

final class ImageEditorLayoutTests: XCTestCase {
    func testRailKeepsAllToolsInOrderAtMinimumHeight() {
        let groups = ImageEditorLayout.groups
        let allTools = groups.flatMap { $0 }
        XCTAssertEqual(groups.count, 3)
        XCTAssertEqual(Set(allTools), Set(EditorTool.allCases))
        XCTAssertEqual(allTools.count, EditorTool.allCases.count)
        XCTAssertEqual(groups.first, [.select, .crop])
        for height: CGFloat in [440, 619, 620, 720] {
            let layout = ImageEditorLayout(size: CGSize(width: 760, height: height))
            let rows = groups.flatMap { layout.rows($0) }
            let controls = rows.flatMap { $0 }
            XCTAssertEqual(controls.filter { $0 == .pickColor }.count, 1)
            XCTAssertEqual(controls.filter { $0 != .pickColor }, allTools.map(ImageEditorLayout.Control.tool))
            XCTAssertEqual(rows.count, height < 620 ? 8 : 15)
            let railHeight = CGFloat(rows.count) * layout.buttonSize + 24 + 2 * 11
            XCTAssertLessThan(railHeight, layout.viewport.height + layout.styleHeight)
            XCTAssertGreaterThan(layout.viewport.width, 600)
            XCTAssertGreaterThanOrEqual(layout.buttonSize, 28)
            for tool in [EditorTool.highlighter, .highlight] {
                XCTAssertNotNil(layout.controlPoint(.tool(tool)))
            }
        }
    }

    @MainActor func testHighlightInspectorsFitNarrowestCanvasAndKeepStyleSelectorStable() {
        _ = NSApplication.shared
        for language in ["zh-Hans", "en"] {
            let locale = Locale(identifier: language)
            let label = BackgroundText(locale)
            XCTAssertEqual(label(EditorTool.highlighter.rawValue), language == "en" ? "Highlighter" : "荧光笔")
            XCTAssertEqual(label(EditorTool.highlight.rawValue), language == "en" ? "Area Highlight" : "区域高亮")
            XCTAssertEqual(label(EditorInk.yellow.rawValue), language == "en" ? "Yellow" : "黄色")
            XCTAssertTrue(RecordingStrings.text("highlighter.hint", table: "Editor", language: language).contains("⇧"))
            XCTAssertTrue(RecordingStrings.text("highlight.hint", table: "Editor", language: language).contains("⌥"))
            for height: CGFloat in [440, 720] {
                let layout = ImageEditorLayout(size: CGSize(width: 760, height: height))
                for selected in [false, true] {
                    var focusSize: CGSize?
                    for (tool, style) in [(EditorTool.highlighter, EditorHighlightStyle.tint),
                                          (.highlight, .spotlight), (.highlight, .tint)] {
                        let bar = EditorHighlightOptions(tool: tool, mode: .constant(style), ink: .constant(.yellow),
                                                         width: .constant(18), opacity: .constant(0.42),
                                                         compact: layout.compact, delete: selected ? {} : nil)
                        let size = NSHostingView(rootView: bar.environment(\.locale, locale)).fittingSize
                        // Compact background panel adds 8pt outer and 9pt inner padding on each side.
                        XCTAssertLessThanOrEqual(size.width, layout.viewport.width - 34)
                        XCTAssertLessThanOrEqual(size.height, layout.styleHeight)
                        if tool == .highlight {
                            if let focusSize { XCTAssertEqual(size, focusSize) }
                            focusSize = size
                        }
                    }
                }
            }
        }
    }

    /// Selecting a mark at mouse-down must keep it under the pointer, even
    /// when it brings up the longest set of controls in the shortest window.
    @MainActor func testContextBarDoesNotShiftCanvas() async throws {
        _ = NSApplication.shared
        func viewport(in view: NSView) -> EditorViewport? {
            if let found = view as? EditorViewport { return found }
            for child in view.subviews {
                if let found = viewport(in: child) { return found }
            }
            return nil
        }
        for compact in [false, true] {
            let size = compact ? CGSize(width: 760, height: 440) : CGSize(width: 1060, height: 720)
            let editor = ImageEditorView(image: DesignFixture.schedule(scale: 4),
                                         output: { _, _ in false }, cancel: {}, copyOnly: { _ in true })
            let host = NSHostingView(rootView: editor.ignoresSafeArea(.container, edges: .top)
                .environment(\.colorScheme, compact ? .dark : .light))
            host.sizingOptions = []
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.integrateContentWithTitlebar()
            window.contentView = host
            window.setContentSize(size)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(80))
            host.layoutSubtreeIfNeeded()
            let view = try XCTUnwrap(viewport(in: host))
            let initial = view.surface.convert(view.surface.bounds, to: host)
            XCTAssertGreaterThan(initial.width, 200)
            let mark = EditorMark(kind: compact ? .text("待确认") : .arrow,
                                  a: CGPoint(x: 910, y: 385), b: CGPoint(x: 820, y: 290),
                                  ink: .red, weight: compact ? 56 : 16)
            let stage = try XCTUnwrap(view.surface.stage)
            stage.document.put(mark)
            stage.selected = mark.id
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(view.surface.stage?.selected, mark.id)
            XCTAssertEqual(view.surface.convert(view.surface.bounds, to: host), initial)
            func snapshot(_ name: String) throws {
                guard let dir = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] else { return }
                let root = URL(fileURLWithPath: dir)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: root.appendingPathComponent(name + ".png"))
            }
            try snapshot(compact ? "EditorTextCompact" : "EditorArrow")

            let cover = EditorMark(kind: .solid, a: CGPoint(x: 470, y: 235), b: CGPoint(x: 850, y: 350),
                                   ink: .black, weight: 4)
            stage.document.delete(id: mark.id)
            stage.document.put(cover)
            stage.selected = cover.id
            for (mode, name) in [(EditorMaskMode.solid, "Solid"), (.mosaic, "Mosaic"), (.blur, "Blur")] {
                stage.document.changeMask(cover.id, to: mode, using: stage.brush)
                try await Task.sleep(for: .milliseconds(85))
                host.layoutSubtreeIfNeeded()
                XCTAssertEqual(view.surface.stage?.selected, cover.id)
                XCTAssertEqual(view.surface.convert(view.surface.bounds, to: host), initial)
                try snapshot("EditorMask" + name + (compact ? "Compact" : ""))
            }
        }
    }
}

// Centre of a control in the one- or two-column rail of a private
// test window. The spacing includes the two group dividers.
extension ImageEditorLayout {
    func controlPoint(_ control: Control) -> CGPoint? {
        let groups = Self.groups.map { rows($0) }
        let count = groups.reduce(0) { $0 + $1.count }
        let total = CGFloat(count) * buttonSize + CGFloat(groups.count - 1) * 11
        var y = footerHeight + (viewport.height + styleHeight + total - buttonSize) / 2
        for group in groups {
            for row in group {
                if let column = row.firstIndex(of: control) {
                    let offset = CGFloat(column) - CGFloat(row.count - 1) / 2
                    return CGPoint(x: 10 + viewport.width + railWidth / 2 + offset * buttonSize, y: y)
                }
                y -= buttonSize
            }
            y -= 11
        }
        return nil
    }
}

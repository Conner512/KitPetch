import SwiftUI
import XCTest
@testable import KitPetch

/// Exercises the production SwiftUI rail and AppKit surface in the same
/// private test window. All input is local to that window and its sample image.
@MainActor
final class EditorHighlightProofTests: XCTestCase {
    func testHighlightToolsFromRegularAndCompactRails() async throws {
        _ = NSApplication.shared
        for compact in [false, true] {
            let size = compact ? CGSize(width: 760, height: 440) : CGSize(width: 1060, height: 720)
            let layout = ImageEditorLayout(size: size)
            let image = DesignFixture.schedule(scale: 4)
            let editor = ImageEditorView(image: image, output: { _, _ in false },
                                         cancel: {}, copyOnly: { _ in true })
            let host = NSHostingView(rootView: editor.ignoresSafeArea(.container, edges: .top)
                .environment(\.colorScheme, compact ? .dark : .light)
                .environment(\.locale, Locale(identifier: compact ? "en" : "zh-Hans")))
            host.sizingOptions = []
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.integrateContentWithTitlebar()
            window.contentView = host
            window.setContentSize(size)
            if NSScreen.screens.isEmpty { window.orderFrontRegardless() }

            func refresh() async throws {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(100))
                host.layoutSubtreeIfNeeded()
            }
            func find(_ view: NSView) -> EditorSurface? {
                if let surface = view as? EditorSurface { return surface }
                for child in view.subviews { if let result = find(child) { return result } }
                return nil
            }
            try await refresh()
            let surface = try XCTUnwrap(find(host))
            let stage = try XCTUnwrap(surface.stage)
            let initialFrame = surface.convert(surface.bounds, to: host)
            XCTAssertEqual(stage.brush.tool, .rect)
            func event(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            }
            func pick(_ tool: EditorTool) async throws {
                let point = try XCTUnwrap(layout.controlPoint(.tool(tool)))
                window.sendEvent(try event(.leftMouseDown, point))
                window.sendEvent(try event(.leftMouseUp, point))
                try await refresh()
                XCTAssertEqual(surface.stage?.brush.tool, tool)
                XCTAssertNil(stage.selected)
                XCTAssertEqual(surface.convert(surface.bounds, to: host), initialFrame)
            }
            // Input is in the schedule fixture's logical points. Use several
            // intermediate samples to distinguish a free stroke from a line.
            func drag(_ points: [(CGFloat, CGFloat)]) async throws {
                let frame = surface.contentFrame
                for (i, p) in points.enumerated() {
                    let local = CGPoint(x: frame.minX + p.0 * frame.width / image.size.width,
                                        y: frame.minY + p.1 * frame.height / image.size.height)
                    let at = surface.convert(local, to: nil)
                    if i == 0 { surface.mouseDown(with: try event(.leftMouseDown, at)) }
                    else if i == points.count - 1 { surface.mouseUp(with: try event(.leftMouseUp, at)) }
                    else { surface.mouseDragged(with: try event(.leftMouseDragged, at)) }
                }
                try await refresh()
            }
            func snapshot(_ name: String) throws {
                guard let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] else { return }
                let dir = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                let filename = name + (compact ? "CompactDark.png" : "Light.png")
                try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    .write(to: dir.appendingPathComponent(filename))
            }

            try await pick(.highlighter)
            try await drag([(126, 71), (148, 73), (173, 74), (192, 73), (205, 72)])
            let stroke = try XCTUnwrap(stage.document.state.marks.first)
            guard case .highlighter(let samples) = stroke.kind else { return XCTFail("Expected a highlighter stroke") }
            XCTAssertFalse(samples.isEmpty)
            XCTAssertEqual(stage.selected, stroke.id)
            let marked = try XCTUnwrap(stage.document.flattened()?.outputPNG())
            XCTAssertNotEqual(marked, image.outputPNG())
            try snapshot("EditorHighlighter")

            try await pick(.highlight)
            try await drag([(301, 56), (180, 69), (23, 90)])
            let area = try XCTUnwrap(stage.document.state.marks.last)
            XCTAssertEqual(stage.document.state.marks.count, 2)
            XCTAssertEqual(stage.selected, area.id)
            XCTAssertEqual(area.kind, .highlight)
            XCTAssertEqual(area.highlightStyle, .spotlight)
            XCTAssertTrue(area.bounds.contains(stroke.bounds))
            XCTAssertEqual(surface.convert(surface.bounds, to: host), initialFrame)
            try snapshot("EditorHighlight")
            let output = try XCTUnwrap(stage.document.flattened()?.outputPNG())
            XCTAssertNotEqual(output, marked)
            if !compact, let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] {
                try output.write(to: URL(fileURLWithPath: path).appendingPathComponent("EditorHighlightsOutput.png"))
            }
            stage.document.undo()
            XCTAssertEqual(stage.document.flattened()?.outputPNG(), marked)
            stage.document.redo()
            XCTAssertEqual(stage.document.flattened()?.outputPNG(), output)

            // Switch the selected region in place using its inspector.
            // Native AppKit segments enter a tracking loop on mouseDown.
            func segments(_ view: NSView) -> NSSegmentedControl? {
                if let control = view as? NSSegmentedControl { return control }
                for child in view.subviews { if let control = segments(child) { return control } }
                return nil
            }
            try await refresh()
            if let control = segments(host) {
                control.selectedSegment = 1
                XCTAssertTrue(control.sendAction(control.action, to: control.target))
            } else {
                let tint = CGPoint(x: 10 + layout.viewport.width / 2 - (compact ? 156 : 180),
                                   y: layout.footerHeight + (compact ? 30 : 39))
                window.sendEvent(try event(.leftMouseDown, tint))
                window.sendEvent(try event(.leftMouseUp, tint))
            }
            try await refresh()
            let tinted = try XCTUnwrap(stage.document.state.marks.last)
            XCTAssertEqual(tinted.id, area.id)
            XCTAssertEqual(tinted.highlightStyle, .tint)
            XCTAssertEqual(tinted.bounds, area.bounds)
            XCTAssertNotEqual(try XCTUnwrap(stage.document.flattened()?.outputPNG()), output)
            try snapshot("EditorTint")
            stage.document.undo()
            XCTAssertEqual(stage.document.flattened()?.outputPNG(), output)
        }
    }
}

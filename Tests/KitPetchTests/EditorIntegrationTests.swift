import SwiftUI
import XCTest
@testable import KitPetch

final class EditorIntegrationTests: XCTestCase {
    @MainActor func testBackgroundPanelAndPhotoShareTheExportGeometry() async throws {
        _ = NSApplication.shared
        let style = ShotBackground(style: .gradient(2), padding: 38, cornerRadius: 13, shadow: 25, ratio: 16 / 9)
        let note = try XCTUnwrap(StillFormat.pixels(of: DesignFixture.note()))
        let trimmed = try XCTUnwrap(note.cropping(to: CGRect(x: 0, y: 10, width: 760, height: 360)))
        let original = StillFormat.image(trimmed, logicalSize: CGSize(width: 380, height: 180))
        let other = try XCTUnwrap(StillFormat.pixels(of: DesignFixture.schedule()))
        for compact in [false, true] {
            let frame = CGRect(x: 0, y: 0, width: compact ? 760 : 1140, height: compact ? 440 : 816)
            let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.integrateContentWithTitlebar()
            var dirty = false
            let editor = ImageEditorView(image: original, output: { _, _ in false },
                                         cancel: {}, copyOnly: { _ in true },
                                         onDirty: { dirty = $0 }, background: style, backgroundPanelOpen: true)
            let host = NSHostingView(rootView: editor.ignoresSafeArea(.container, edges: .top)
                .environment(\.colorScheme, compact ? .dark : .light))
            host.sizingOptions = []
            window.contentView = host
            window.setContentSize(frame.size)
            func refresh() async throws {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(120))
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
            XCTAssertFalse(dirty)
            let baseline = try XCTUnwrap(style.applying(to: original))
            XCTAssertEqual(baseline.size, stage.document.flattened()?.size)
            let id = try stage.document.insert([EditorPhoto(pixels: other)], placement: .right)
            stage.selected = id
            try await refresh()
            XCTAssertTrue(dirty)
            let result = try XCTUnwrap(stage.document.flattened())
            let pixels = try XCTUnwrap(StillFormat.pixels(of: result))
            XCTAssertEqual(CGSize(width: pixels.width, height: pixels.height), stage.document.layout.size)
            XCTAssertEqual(surface.contentFrame.width / surface.bounds.width,
                           stage.document.state.crop.width / CGFloat(pixels.width), accuracy: 0.001)
            let rect = surface.convert(surface.bounds, to: host)
            // A bottom filmstrip now spans the viewport. Check both edges
            // against the rail and inspector instead of the retired left sidebar.
            let layout = ImageEditorLayout(size: frame.size)
            let view = try XCTUnwrap(surface.enclosingScrollView)
            let viewport = view.convert(view.bounds, to: host)
            XCTAssertEqual(viewport.width, layout.viewport.width, accuracy: 1)
            XCTAssertGreaterThanOrEqual(rect.minX, viewport.minX - 1)
            XCTAssertLessThanOrEqual(rect.maxX, viewport.maxX + 1)
            XCTAssertGreaterThanOrEqual(rect.minY, viewport.minY - 1)
            XCTAssertLessThanOrEqual(rect.maxY, viewport.maxY + 1)
            XCTAssertLessThanOrEqual(viewport.height, layout.viewport.height + layout.styleHeight
                                      - EditorBackgroundPanel.height(compact: compact))
            XCTAssertEqual(rect.midX, viewport.midX, accuracy: 1)
            XCTAssertGreaterThan(rect.width, 300)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown,
                location: surface.convert(CGPoint(x: 2, y: 2), to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            if let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] {
                let dir = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let name = compact ? "EditorCompositeCompact.png" : "EditorComposite.png"
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: dir.appendingPathComponent(name))
                if !compact { try XCTUnwrap(result.outputPNG()).write(to: dir.appendingPathComponent("Joined.png")) }
            }
            surface.stage?.brush.tool = .text
            surface.mouseDown(with: event)
            XCTAssertNil(surface.stage?.textDraft.wrappedValue)
            stage.document.undo()
            try await refresh()
            XCTAssertFalse(dirty)
            stage.document.setBackground(.none)
            try await refresh()
            XCTAssertEqual(stage.document.flattened()?.size, original.size)
            XCTAssertEqual(surface.contentFrame, surface.bounds)
            XCTAssertTrue(dirty)
        }
    }

    @MainActor func testPrivatePasteboardAndMultipleLocalFiles() throws {
        let board = WorkflowBoard()
        XCTAssertThrowsError(try ClipboardService.editorInput(board: board))
        let png = try XCTUnwrap(DesignFixture.note().outputPNG())
        let local = ClipboardService(board: board, foreground: { nil })
        XCTAssertTrue(local.write(.image(png)))
        let photo = try XCTUnwrap(ClipboardService.editorInput(board: board).decode().first)
        XCTAssertEqual(photo.pixels.width, 760)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = ["一.png", "二.png"].map { directory.appendingPathComponent($0) }
        try png.write(to: files[0])
        try XCTUnwrap(DesignFixture.schedule().outputPNG()).write(to: files[1])
        XCTAssertEqual(try EditorImageInput.files(files).decode().map { $0.pixels.width }, [760, 648])
        XCTAssertTrue(local.write(.files(files)))
        XCTAssertEqual(try ClipboardService.editorInput(board: board).decode().map { $0.pixels.width }, [760, 648])
        let privateItem = NSPasteboardItem()
        XCTAssertTrue(privateItem.setData(png, forType: .png))
        XCTAssertTrue(privateItem.setString("1", forType: .init("org.nspasteboard.ConcealedType")))
        XCTAssertTrue(board.writeObjects([privateItem]))
        XCTAssertThrowsError(try ClipboardService.editorInput(board: board))
    }
}

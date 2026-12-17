import AppKit
import SwiftUI
import XCTest
@testable import KitPetch

final class ComparisonEntryTests: XCTestCase {
    /// Send synthetic clicks only to a test panel, without a clipboard,
    /// capture service, global input event or a real comparison cache.
    @MainActor func testComparisonButtonAndItsNeighbours() async throws {
        _ = NSApplication.shared
        try XCTSkipUnless(NSScreen.screens.isEmpty, "仅验证离屏窗口。")
        let frame = CGRect(origin: .zero, size: CapturePreviewLayout.size)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let image = DesignFixture.note()
        var actions: [PreviewAction] = []
        func mount(canCompare: Bool) async throws {
            let card = CaptureCard(image: image, copyStatus: nil, hovered: true,
                                   canCompare: canCompare, action: { actions.append($0) },
                                   dismiss: { XCTFail("The command strip must not dismiss the preview") })
            let host = NSHostingView(rootView: card)
            host.sizingOptions = []
            panel.contentView = host
            panel.orderFrontRegardless()
            panel.setFrame(frame, display: false)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(75))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.bounds.size, frame.size)
        }
        func click(_ x: CGFloat) async throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: 28),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                panel.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(24))
        }

        try await mount(canCompare: true)
        // Second of five 34 pt hit areas on a 210 pt preview.
        try await click(71)
        XCTAssertEqual(actions, [.compare])
        try await click(37)
        try await click(105)
        try await click(139)
        try await click(173)
        XCTAssertEqual(actions, [.compare, .edit, .copy, .save, .pin])
        actions.removeAll()
        try await click(24)
        try await click(186)
        XCTAssertEqual(actions, [.edit, .pin])

        try await mount(canCompare: false)
        actions.removeAll()
        try await click(71)
        XCTAssertFalse(actions.contains(.compare))
        actions.removeAll()
        for x: CGFloat in [54, 88, 122, 156] { try await click(x) }
        XCTAssertEqual(actions, [.edit, .copy, .save, .pin])
        actions.removeAll()
        try await click(41)
        try await click(169)
        XCTAssertEqual(actions, [.edit, .pin])
    }

    @MainActor func testSecondButtonRendersTheSplitSymbolOrPrivacyLock() throws {
        _ = NSApplication.shared
        let size = CapturePreviewLayout.size
        let image = DesignFixture.note()
        func bitmap(_ view: some View) throws -> NSBitmapImageRep {
            let renderer = ImageRenderer(content: view.environment(\.colorScheme, .light))
            renderer.scale = 2
            return NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        }
        for (status, name) in [(ShotCopyStatus.recorded, "rectangle.split.2x1"), (.excluded, "lock")] {
            let actual = try bitmap(CaptureCard(image: image, copyStatus: status, hovered: true, canCompare: true,
                                                action: { _ in XCTFail() }, dismiss: {})
                .frame(width: size.width, height: size.height))
            // Compare with this OS's SF Symbol, not a fixed snapshot of one font release.
            let expected = try bitmap(Image(systemName: name).font(.system(size: 14, weight: .medium))
                .foregroundStyle(.white).frame(width: 34, height: 34).background(.black))
            let originX = (71 - 17) * 2, originY = (Int(size.height) - 28 - 17) * 2
            var strokes = 0, matched = 0
            for y in 8..<60 {
                for x in 8..<60 {
                    let source = try XCTUnwrap(expected.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                    let result = try XCTUnwrap(actual.colorAt(x: originX + x, y: originY + y)?.usingColorSpace(.sRGB))
                    let reference = source.redComponent > 0.5
                    let rendered = result.redComponent > 0.65
                    if reference || rendered { strokes += 1 }
                    if reference && rendered { matched += 1 }
                }
            }
            XCTAssertGreaterThan(strokes, 0, name)
            XCTAssertGreaterThan(Double(matched) / Double(max(1, strokes)), 0.80, name)
        }
    }

    @MainActor func testToolHighlightsStayConcentricInBothLayouts() throws {
        _ = NSApplication.shared
        let size = CapturePreviewLayout.size
        let image = DesignFixture.note()
        func card(_ enabled: Bool, _ action: PreviewAction?, _ pressed: Bool = false) -> some View {
            CaptureCard(image: image, copyStatus: nil, hovered: true, canCompare: enabled,
                        highlight: action.map { ($0, pressed) }, action: { _ in XCTFail() }, dismiss: {})
                .frame(width: size.width, height: size.height)
        }
        func bitmap(_ enabled: Bool, _ action: PreviewAction?, _ pressed: Bool = false) throws -> NSBitmapImageRep {
            let renderer = ImageRenderer(content: card(enabled, action, pressed))
            renderer.scale = 2
            return NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        }
        for enabled in [false, true] {
            let actions: [PreviewAction] = enabled ? [.edit, .compare, .copy, .save, .pin] : [.edit, .copy, .save, .pin]
            let idle = try bitmap(enabled, nil)
            for (index, action) in actions.enumerated() {
                let hovered = try bitmap(enabled, action)
                let pressed = try bitmap(enabled, action, true)
                let centerX = (enabled ? 37 : 54) + 34 * index
                let centerY = Int(size.height) - 28
                // Sample all four sides, outside the glyph and inside the plate.
                // A 30 pt highlight should leave a uniform 2 pt ring around it.
                for (dx, dy) in [(-1, 0), (1, 0), (0, -1), (0, 1)] {
                    func red(_ image: NSBitmapImageRep, _ radius: Int) throws -> CGFloat {
                        let x = (centerX + radius * dx) * 2 + min(0, dx)
                        let y = (centerY + radius * dy) * 2 + min(0, dy)
                        return try XCTUnwrap(image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)).redComponent
                    }
                    XCTAssertGreaterThan(try red(hovered, 14), try red(idle, 14) + 0.05)
                    XCTAssertGreaterThan(try red(pressed, 14), try red(hovered, 14) + 0.03)
                    XCTAssertEqual(try red(hovered, 16), try red(idle, 16), accuracy: 0.01)
                    XCTAssertEqual(try red(pressed, 16), try red(idle, 16), accuracy: 0.01)
                    if (index == 0 && dx == -1) || (index == actions.count - 1 && dx == 1) {
                        // The plate must also end at radius 17. Extra horizontal
                        // padding would move its end cap away from the highlight.
                        XCTAssertLessThan(try red(idle, 16), 0.6)
                        XCTAssertGreaterThan(try red(idle, 18), 0.7)
                    }
                }
            }
        }
        guard let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] else { return }
        let proof = VStack(spacing: 18) {
            ForEach([false, true], id: \.self) { enabled in
                HStack(spacing: 20) {
                    card(enabled, .edit)
                    card(enabled, .pin)
                }
                .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
            }
        }
        .padding(24)
        .background(LinearGradient(colors: [Color(red: 0.75, green: 0.86, blue: 1),
                                            Color(red: 0.89, green: 0.85, blue: 0.97)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
        .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: proof)
        renderer.scale = 2
        let photo = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let png = try XCTUnwrap(photo.representation(using: .png, properties: [:]))
        try png.write(to: directory.appendingPathComponent("PreviewToolHighlights.png"), options: .atomic)
    }

    @MainActor func testOnlyAnEligibleHoveredScreenshotShowsTheEntry() throws {
        _ = NSApplication.shared
        let image = DesignFixture.note()
        let size = CapturePreviewLayout.size
        func render(enabled: Bool, hover: Bool = true, media: RecordingInfo? = nil) throws -> Data {
            let card = CaptureCard(image: image, copyStatus: nil, hovered: hover,
                                   canCompare: enabled, recording: media, action: { _ in XCTFail() }, dismiss: {})
                .frame(width: size.width, height: size.height)
                .shadow(color: .black.opacity(0.18), radius: 9, y: 4)
                .padding(25)
                .background(LinearGradient(colors: [Color(red: 0.75, green: 0.86, blue: 1),
                                                    Color(red: 0.89, green: 0.85, blue: 0.97)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing))
                .environment(\.colorScheme, .light)
            let renderer = ImageRenderer(content: card)
            renderer.scale = 2
            let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        }
        let hovered = try render(enabled: true)
        XCTAssertNotEqual(hovered, try render(enabled: false))
        XCTAssertEqual(try render(enabled: true, hover: false), try render(enabled: false, hover: false))
        for format in [RecordingFormat.gif, .mp4, .mov] {
            let media = RecordingInfo(format: format, duration: 5, phase: .ready)
            XCTAssertEqual(try render(enabled: true, media: media), try render(enabled: false, media: media))
        }
        if let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] {
            let directory = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try hovered.write(to: directory.appendingPathComponent("ComparisonEntry.png"), options: .atomic)
        }
    }
}

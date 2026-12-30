import SwiftUI
import XCTest
@testable import KitPetch

final class EditorBackgroundPanelTests: XCTestCase {
    @MainActor func testCustomColorPreservesAllThreeSRGBChannels() {
        for rgb: UInt32 in [0x000000, 0xFFFFFF, 0xED4139, 0x0180FE, 0x4B9A25, 0xDE0782] {
            XCTAssertEqual(EditorBackgroundPanel.rgb(EditorBackgroundPanel.color(rgb)), rgb)
        }
    }

    @MainActor func testPanelFitsCompactAndTallEditorsWithoutReadingTheDesktop() async throws {
        _ = NSApplication.shared
        for compact in [false, true] {
            var background = ShotBackground(style: .gradient(3))
            background.ratio = compact ? nil : 16/9
            let size = CGSize(width: compact ? 628 : 1040, height: EditorBackgroundPanel.height(compact: compact) + 16)
            let document = EditorDocument(image: DesignFixture.note(), background: background)
            let panel = EditorBackgroundPanel(background: .constant(background), document: document,
                                              compact: compact, close: {}, remember: .constant(!compact))
                .padding(8).background(KP.canvas)
                .environment(\.colorScheme, compact ? .dark : .light)
                .environment(\.controlActiveState, .key)
            let host = NSHostingView(rootView: panel)
            host.sizingOptions = []
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = host
            window.setContentSize(size)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.bounds.size, size)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(png.count, 5_000)
            if let directory = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] {
                let root = URL(fileURLWithPath: directory)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                try png.write(to: root.appendingPathComponent(compact ? "EditorBackgroundCompact.png" : "EditorBackgroundPanel.png"))
            }
        }
    }
}

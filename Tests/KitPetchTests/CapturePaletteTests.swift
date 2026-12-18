import AppKit
import SwiftUI
import XCTest
@testable import KitPetch

final class CapturePaletteTests: XCTestCase {
    @MainActor func testLayoutFitsVisibleFrameOnBothSidesOfMainDisplay() {
        for visible in [
            CGRect(x: -1920, y: 60, width: 1920, height: 1020),
            CGRect(x: 1512, y: -810, width: 720, height: 630),
            CGRect(x: 80, y: 0, width: 460, height: 700),
            CGRect(x: -170, y: -40, width: 300, height: 80)
        ] {
            let frame = CapturePaletteStrip.frame(in: visible)
            XCTAssertTrue(visible.contains(frame))
            XCTAssertEqual(visible.midX, frame.midX, accuracy: 1)
            XCTAssertGreaterThan(frame.width, 0)
            XCTAssertGreaterThan(frame.minY, visible.minY)
            XCTAssertLessThanOrEqual(frame.minY - visible.minY, 52)
        }
    }

    @MainActor func testCompactStripPreservesTileSizeAndColumnWhenMovingVertically() {
        let compact = PaletteLayout(in: CGRect(x: -460, y: 0, width: 460, height: 700))
        XCTAssertEqual(compact.frame.size, CGSize(width: 354, height: 180))
        XCTAssertEqual(compact.columns, 3)
        XCTAssertEqual(compact.scale, 1)
        let regular = PaletteLayout(in: CGRect(x: 0, y: 0, width: 720, height: 700))
        XCTAssertEqual(regular.frame.size, CGSize(width: 530, height: 98))
        XCTAssertEqual(regular.columns, 5)
        let state = PaletteSelection(columns: compact.columns)
        state.highlighted = .window
        XCTAssertTrue(state.handle(125, modifiers: []) { _ in XCTFail() })
        XCTAssertEqual(state.highlighted, .video)
        XCTAssertTrue(state.handle(126, modifiers: []) { _ in XCTFail() })
        XCTAssertEqual(state.highlighted, .window)
        state.highlighted = .screen
        XCTAssertTrue(state.handle(125, modifiers: []) { _ in XCTFail() })
        XCTAssertEqual(state.highlighted, .video)
        XCTAssertTrue(state.handle(23, modifiers: []) { XCTAssertEqual($0, .video) })
    }

    @MainActor func testNumberKeysFollowVisibleTools() {
        let state = PaletteSelection()
        XCTAssertEqual(Set(PaletteSelection.tools), Set(CaptureTool.allCases))
        for row: [UInt16] in [[18, 19, 20, 21, 23], [83, 84, 85, 86, 87]] {
            var results = [CaptureTool?]()
            for code in row {
                XCTAssertTrue(state.handle(code, modifiers: [.numericPad]) { results.append($0) })
            }
            XCTAssertEqual(results, [.area, .window, .screen, .scroll, .video])
        }
        XCTAssertFalse(state.handle(22, modifiers: []) { _ in XCTFail() })
        XCTAssertFalse(state.handle(88, modifiers: [.numericPad]) { _ in XCTFail() })
        XCTAssertFalse(state.handle(18, modifiers: .command) { _ in XCTFail() })
        XCTAssertFalse(state.handle(0, modifiers: []) { _ in XCTFail() })
    }

    @MainActor func testArrowsWrapAndEscapeCancels() {
        let state = PaletteSelection()
        var results = [CaptureTool?]()
        func key(_ code: UInt16) {
            XCTAssertTrue(state.handle(code, modifiers: []) { results.append($0) })
        }
        key(123)
        XCTAssertEqual(state.highlighted, .video)
        key(124)
        XCTAssertEqual(state.highlighted, .area)
        key(124)
        XCTAssertTrue(results.isEmpty)
        key(36)
        key(53)
        XCTAssertEqual(results, [.window, nil])
    }

    @MainActor func testPaletteProof() throws {
        guard let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] else {
            throw XCTSkip("Set KITPETCH_LAYOUT_DIR to export the capture palette.")
        }
        _ = NSApplication.shared
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (dark, compact) in [(false, false), (true, false), (false, true)] {
            let state = PaletteSelection(columns: compact ? 3 : PaletteLayout.regularColumns)
            state.highlighted = dark ? .video : .scroll
            // ImageRenderer cannot sample the desktop behind a live glass panel.
            let surface = RoundedRectangle(cornerRadius: 29, style: .continuous)
            let proof = CapturePaletteStrip(selection: state, choose: { _ in })
                .background(Color(white: dark ? 0.12 : 1).opacity(0.86), in: surface)
                .overlay(surface.strokeBorder(.white.opacity(dark ? 0.2 : 0.9), lineWidth: 1))
                .shadow(color: .black.opacity(dark ? 0.32 : 0.18), radius: 14, y: 8)
                .padding(.horizontal, 42).padding(.vertical, 46)
                .background {
                    LinearGradient(colors: dark
                        ? [Color(red: 0.04, green: 0.10, blue: 0.21), .indigo, .teal]
                        : [Color(red: 0.65, green: 0.85, blue: 1), Color(red: 0.8, green: 0.8, blue: 1),
                           Color(red: 0.97, green: 0.82, blue: 0.86)],
                        startPoint: .topLeading, endPoint: .bottomTrailing)
                }
                .environment(\.controlActiveState, .key)
                .environment(\.colorScheme, dark ? .dark : .light)
            let renderer = ImageRenderer(content: proof)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.cgImage)
            let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            try png.write(to: directory.appendingPathComponent(compact ? "PaletteCompact.png" : dark ? "PaletteDark.png" : "Palette.png"), options: .atomic)
        }
    }
}

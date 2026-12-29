import AppKit
import SwiftUI
import XCTest
@testable import KitPetch

final class PreviewSurfaceTests: XCTestCase {
    func testOverflowSheetsAreCenteredAndNarrowerWhenThereIsRoomAbove() throws {
        let screen = CGRect(x: -720, y: 0, width: 720, height: 600)
        for left in [true, false] {
            let layout = CapturePreviewLayout.placements(count: 8, in: screen, onLeft: left)
            let front = try XCTUnwrap(layout.first { $0.stackCount > 1 })
            XCTAssertNil(front.sheetInset)
            var previous = front.frame
            for slot in layout where slot.depth > 0 {
                let inset = try XCTUnwrap(slot.sheetInset)
                let sheet = slot.frame.insetBy(dx: inset, dy: 0)
                XCTAssertEqual(sheet.midX, front.frame.midX)
                XCTAssertLessThan(sheet.width, previous.width)
                XCTAssertGreaterThan(sheet.maxY, previous.maxY)
                XCTAssertTrue(screen.contains(sheet))
                previous = sheet
            }
        }
    }

    @MainActor func testStackCountPersistsAtRestAndEditingShowsRestore() throws {
        _ = NSApplication.shared
        let image = DesignFixture.note()
        func sample(_ count: Int, hovered: Bool, editing: Bool = false) throws -> Data {
            let size = CapturePreviewLayout.size
            let card = CaptureCard(image: image, copyStatus: .recorded, hovered: hovered,
                                   stackCount: count, editing: editing, action: { _ in }, dismiss: {})
                .frame(width: size.width, height: size.height)
                .environment(\.colorScheme, .light)
            let renderer = ImageRenderer(content: card)
            renderer.scale = 2
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            if editing {
                // The restore label has bright lettering on a dark central plate.
                var light = 0, dark = 0
                for x in stride(from: 132, to: 288, by: 2) {
                    for y in stride(from: 134, to: 166, by: 2) {
                        let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                        if color.redComponent > 0.85 { light += 1 }
                        if color.redComponent < 0.40 { dark += 1 }
                    }
                }
                XCTAssertGreaterThan(light, 20)
                XCTAssertGreaterThan(dark, 500)
                // The original black-on-white heading must no longer be legible.
                var low: CGFloat = 1, high: CGFloat = 0
                for x in stride(from: 36, to: 204, by: 3) {
                    for y in stride(from: 52, to: 100, by: 3) {
                        let c = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                        low = min(low, c.redComponent)
                        high = max(high, c.redComponent)
                    }
                }
                XCTAssertLessThan(high - low, 0.25)
            }
            return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        }
        XCTAssertEqual(try sample(0, hovered: false), try sample(1, hovered: false))
        XCTAssertNotEqual(try sample(0, hovered: false), try sample(5, hovered: false))
        XCTAssertNotEqual(try sample(5, hovered: false), try sample(8, hovered: false))
        XCTAssertNotEqual(try sample(0, hovered: true), try sample(5, hovered: true))
        XCTAssertEqual(try sample(0, hovered: false, editing: true),
                       try sample(0, hovered: true, editing: true))
    }
}

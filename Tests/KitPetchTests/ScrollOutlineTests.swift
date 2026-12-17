import AppKit
import XCTest
@testable import KitPetch

final class ScrollOutlineTests: XCTestCase {
    @MainActor func testCapturePanelsAreFourShadowlessClickThroughEdges() throws {
        _ = NSApplication.shared
        let display = CGRect(x: 0, y: 0, width: 1280, height: 720)
        for selection in [display, display.insetBy(dx: 60, dy: 80)] {
            let guide = ScrollOutline.guide(around: selection, on: display)
            let edges = CaptureHUD().outlinePanels(around: selection, on: display, scale: 2)
            defer { edges.forEach { $0.close() } }
            XCTAssertEqual(edges.count, 4)
            for edge in edges {
                XCTAssertTrue(edge.contentView is ScrollEdgeView)
                XCTAssertTrue(edge.ignoresMouseEvents)
                XCTAssertFalse(edge.hasShadow)
                XCTAssertFalse(edge.isVisible)
                XCTAssertTrue(edge.frame.intersection(guide).isEmpty)
                XCTAssertTrue(display.contains(edge.frame))
            }
        }
    }

    func testGuideStaysOnSelectedDisplayAndClearOfWheelTarget() {
        let display = CGRect(x: -1440, y: -300, width: 1440, height: 900)
        for area in [display, display.insetBy(dx: 5.5, dy: 11),
                     CGRect(x: -1440, y: 85, width: 260.5, height: 277),
                     CGRect(x: -32.5, y: 568, width: 32, height: 32)] {
            let guide = ScrollOutline.guide(around: area, on: display)
            let edges = CaptureHUD.scrollEdges(around: guide)
            XCTAssertTrue(guide.contains(CGPoint(x: area.midX, y: area.midY)))
            for edge in edges {
                XCTAssertTrue(display.contains(edge))
                XCTAssertTrue(guide.intersection(edge).isEmpty)
                XCTAssertTrue(area.intersection(edge).intersection(display.insetBy(dx: 2, dy: 2)).isEmpty)
            }
        }
    }

    @MainActor func testFourIndependentEdgesMatchPickerWithTwoPixelHairlines() throws {
        for scale: CGFloat in [1, 2] {
            let px = 1 / scale
            let guide = CGRect(x: 8 + px, y: 8, width: 110, height: 92 + px)
            let size = Int(128 * scale)
            func render(split: Bool) throws -> CGImage {
                let context = try XCTUnwrap(CGContext(data: nil, width: size, height: size,
                    bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.scaleBy(x: scale, y: scale)
                NSGraphicsContext.saveGraphicsState()
                defer { NSGraphicsContext.restoreGraphicsState() }
                NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
                if split {
                    for edge in CaptureHUD.scrollEdges(around: guide) {
                        context.saveGState()
                        context.clip(to: edge)
                        context.translateBy(x: edge.minX, y: edge.minY)
                        let view = ScrollEdgeView(edge: edge, guide: guide, scale: scale)
                        view.draw(view.bounds)
                        context.restoreGState()
                    }
                } else {
                    ScrollOutline.draw(around: guide, scale: scale, in: context)
                }
                return try XCTUnwrap(context.makeImage())
            }
            let picker = try render(split: false)
            let edges = try render(split: true)
            let expected = try XCTUnwrap(picker.dataProvider?.data) as Data
            let actual = try XCTUnwrap(edges.dataProvider?.data) as Data
            XCTAssertEqual(expected.count, actual.count)
            // Clipping a curved join to different windows can round coverage by one level.
            XCTAssertTrue(zip(expected, actual).allSatisfy { abs(Int($0) - Int($1)) <= 1 })
            let running = NSBitmapImageRep(cgImage: edges)
            let midline = try (0..<size).compactMap { x -> NSColor? in
                let color = try XCTUnwrap(running.colorAt(x: x, y: size / 2))
                return color.alphaComponent > 0 ? color.usingColorSpace(.sRGB) : nil
            }
            XCTAssertEqual(midline.count, 4)
            XCTAssertLessThan(try XCTUnwrap(midline.first).redComponent, 0.1)
            XCTAssertGreaterThan(try XCTUnwrap(midline.dropFirst().first).redComponent, 0.9)
        }
    }
}

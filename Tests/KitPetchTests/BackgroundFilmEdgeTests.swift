import XCTest
import AppKit
@testable import KitPetch

/// The red rectangle and the solid mask
/// have identical edges. An unmasked control must detect the same pixels.
@MainActor
final class BackgroundFilmEdgeTests: XCTestCase {
    private func visibleRed(_ image: CGImage) throws -> Int {
        let size = CGSize(width: image.width, height: image.height)
        let ctx = try XCTUnwrap(ShotBackground.bitmap(size, space: nil))
        ctx.draw(image, in: CGRect(origin: .zero, size: size))
        let bytes = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
        var count = 0
        for y in 0..<ctx.height {
            for x in 0..<ctx.width {
                let o = y * ctx.bytesPerRow + 4 * x
                if Int(bytes[o]) > 8 + Int(bytes[o + 1]) { count += 1 }
            }
        }
        return count
    }

    func testFilmstripEdgesAtEveryPadding() throws {
        let size = CGSize(width: 1408, height: 792)
        let ctx = try XCTUnwrap(ShotBackground.bitmap(size, space: nil))
        let rect = CGRect(x: 391, y: 92, width: 329, height: 56)
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(origin: .zero, size: size))
        ctx.setFillColor(NSColor.red.cgColor)
        ctx.fill(rect)
        let image = StillFormat.image(try XCTUnwrap(ctx.makeImage()), logicalSize: .init(width: 704, height: 396))
        var clear = EditorDocument(image: image)
        var masked = EditorDocument(image: image)
        masked.put(EditorMark(kind: .solid, a: rect.origin, b: .init(x: rect.maxX, y: rect.maxY), ink: .black, weight: 1))
        for i in 0..<180 {
            let background = ShotBackground(style: .gradient(i % 15), padding: CGFloat(i), cornerRadius: 0, shadow: 0)
            clear.setBackground(background)
            masked.setBackground(background)
            let frame = BackgroundFilmFrame(clear)
            XCTAssertNil(frame.render(masked))
            let before = try XCTUnwrap(frame.render(clear))
            let after = try XCTUnwrap(BackgroundFilmFrame(masked).render(masked))
            XCTAssertGreaterThan(try visibleRed(before), 0, "Unmasked control at padding \(i)")
            XCTAssertEqual(try visibleRed(after), 0, "Masked pixels at padding \(i)")
        }
    }
}

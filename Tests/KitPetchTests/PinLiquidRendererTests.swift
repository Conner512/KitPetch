import AppKit
import QuartzCore
import XCTest
@testable import KitPetch

final class PinLiquidRendererTests: XCTestCase {
    private let pin = CGRect(x: 145, y: 190, width: 496, height: 310)
    private let viewport = CGRect(x: 15, y: 20, width: 1152, height: 648)

    @MainActor func testEveryLayerProjectsOntoSharedEdgesForBothAxes() throws {
        _ = NSApplication.shared
        let image = DesignFixture.note()
        for target in [CGPoint(x: 1096, y: 259), CGPoint(x: 48, y: 209),
                       CGPoint(x: 393, y: 630), CGPoint(x: 425, y: 45)] {
            let motion = PinLiquidMotion(frame: pin, destination: target, menu: false, restoring: false)
            let renderer = PinLiquidRenderer(image: image, frame: pin, viewport: viewport,
                                             horizontal: motion.horizontal, backingScale: 2)
            let strips = try XCTUnwrap(renderer.layer.sublayers)
            XCTAssertGreaterThan(strips.count, 1)
            let texture = try XCTUnwrap(strips.first?.contents)
            XCTAssertTrue(strips.allSatisfy { ($0.contents as AnyObject) === (texture as AnyObject) })
            for t: CGFloat in [0, 0.12, 0.46, 0.65, 0.87] {
                let sample = motion.sample(t)
                renderer.display(sample)
                for (index, layer) in strips.enumerated() {
                    let m = layer.transform
                    for x: CGFloat in [0, 1] {
                        for y: CGFloat in [0, 1] {
                            let u = x * layer.bounds.width, v = y * layer.bounds.height
                            let w = m.m14 * u + m.m24 * v + 1
                            XCTAssertGreaterThan(w, 0)
                            let actual = CGPoint(x: viewport.minX + layer.position.x + (m.m11 * u + m.m21 * v) / w,
                                                 y: viewport.minY + layer.position.y + (m.m12 * u + m.m22 * v) / w)
                            let uv = CGPoint(x: layer.contentsRect.minX + x * layer.contentsRect.width,
                                             y: layer.contentsRect.minY + y * layer.contentsRect.height)
                            let point = sample.point(uv)
                            XCTAssertEqual(actual.x, point.x, accuracy: 0.0001, "strip \(index)")
                            XCTAssertEqual(actual.y, point.y, accuracy: 0.0001, "strip \(index)")
                        }
                    }
                }
            }
            renderer.display(motion.sample(1))
            XCTAssertEqual(renderer.layer.opacity, 0)
        }
    }

    @MainActor func testCancelledReturnCannotCallCompletionOrKeepOverlay() {
        _ = NSApplication.shared
        let flight = AssistantPinFlight(image: DesignFixture.note(), from: pin,
                                        to: CGPoint(x: 780, y: 108), restoring: true)
        var completions = 0
        flight.start { completions += 1 }
        flight.advance(to: 0.42)
        XCTAssertTrue(flight.isVisible && flight.ignoresMouseEvents)
        XCTAssertGreaterThan(flight.progress, 0)
        XCTAssertLessThan(flight.progress, 1)
        flight.cancel()
        flight.advance(to: 1)
        XCTAssertFalse(flight.isVisible)
        XCTAssertNil(flight.contentView)
        XCTAssertEqual(completions, 0)
    }
}

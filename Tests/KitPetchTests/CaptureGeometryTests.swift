import XCTest
@testable import KitPetch

final class CaptureGeometryTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)

    func testRetinaBackwardsDragSnapsBothEdgesBeforeScaling() {
        let area = CaptureGeometry.selection(from: CGPoint(x: 702.3, y: 553.1),
                                             to: CGPoint(x: 100.2, y: 140.6), bounds: screen, scale: 2)
        XCTAssertEqual(area, CGRect(x: 100, y: 140.5, width: 602.5, height: 412.5))
        XCTAssertEqual(CaptureGeometry.flipped(area, height: screen.height),
                       CGRect(x: 100, y: 347, width: 602.5, height: 412.5))
        XCTAssertEqual(CaptureGeometry.pixels(area.size, scale: 2), CGSize(width: 1205, height: 825))
    }

    func testSelectionOutsideStartingScreenClipsAtItsBounds() {
        let area = CaptureGeometry.selection(from: CGPoint(x: 50, y: 100),
                                             to: CGPoint(x: -50, y: 1450), bounds: screen, scale: 1)
        XCTAssertEqual(area, CGRect(x: 0, y: 100, width: 50, height: 800))
        XCTAssertEqual(CaptureGeometry.flipped(area, height: screen.height),
                       CGRect(x: 0, y: 0, width: 50, height: 800))
        XCTAssertEqual(CaptureGeometry.pixels(area.size, scale: 1), area.size)
    }

    func testQuartzWindowOnMonitorAboveAndLeft() {
        let quartz = CGRect(x: -1200, y: -800, width: 720, height: 540)
        let global = CaptureGeometry.flipped(quartz, height: 900)
        XCTAssertEqual(global, CGRect(x: -1200, y: 1160, width: 720, height: 540))
        XCTAssertEqual(CaptureGeometry.flipped(global, height: 900), quartz)
    }

    func testClickWithoutDragIsEmpty() {
        let p = CGPoint(x: 50.5, y: 45)
        XCTAssertTrue(CaptureGeometry.selection(from: p, to: p, bounds: screen, scale: 2).isEmpty)
    }
}

import XCTest
@testable import KitPetch

final class DockGeometryTests: XCTestCase {
    private let display = CGRect(x: 0, y: 0, width: 1512, height: 982)
    private let visible = CGRect(x: 0, y: 82, width: 1512, height: 870)

    func testRealBarIsSelectedOverFullDisplayTrackingSurfaceAndBadge() throws {
        let bar = CGRect(x: 275.5, y: 902, width: 961, height: 74)
        let dock = try XCTUnwrap(DockGeometry.bottomDock([
            display, CGRect(x: 0, y: 900, width: 1512, height: 82),
            CGRect(x: 704, y: 932, width: 104, height: 27), bar
        ], on: display, visible: visible, primaryTop: display.maxY))
        let frame = DockGeometry.panelFrame(visible: visible, dock: dock, height: 270)
        XCTAssertEqual(frame, CGRect(x: 275.5, y: 92, width: 961, height: 270))
    }

    func testMultiDisplayUsesPrimaryTopInPointsAndActualBarCenter() throws {
        let upper = CGRect(x: -1500, y: 550, width: 1500, height: 1000)
        let upperVisible = CGRect(x: -1500, y: 612, width: 1500, height: 915)
        let lower = CGRect(x: 0, y: -1080, width: 1960, height: 1080)
        let lowerVisible = CGRect(x: 0, y: -1008, width: 1960, height: 985)
        let both = [CGRect(x: -1100, y: 370, width: 800, height: 62),
                    CGRect(x: 390, y: 1990, width: 1180, height: 72)]
        for (display, visible, x, width) in [(upper, upperVisible, -1100.0, 800.0),
                                            (lower, lowerVisible, 390.0, 1180.0)] {
            let dock = try XCTUnwrap(DockGeometry.bottomDock(both, on: display, visible: visible, primaryTop: 982))
            let result = DockGeometry.panelFrame(visible: visible, dock: dock, height: 270)
            XCTAssertEqual(result.minX, x)
            XCTAssertEqual(result.width, width)
            XCTAssertEqual(result.minY, visible.minY + 10)
        }
    }

    func testNoDockOrSideDockIsCenteredInsideVisibleArea() {
        let work = CGRect(x: 86, y: 0, width: 1426, height: 954)
        let invalid = [display, CGRect(x: 0, y: 118, width: 86, height: 740),
                       CGRect(x: 290, y: 981, width: 932, height: 65),
                       CGRect(x: 626, y: 170, width: 260, height: 45)]
        XCTAssertNil(DockGeometry.bottomDock(invalid, on: display, visible: work, primaryTop: 982))
        let panel = DockGeometry.panelFrame(visible: work, dock: nil, height: 270)
        XCTAssertEqual(panel.midX, work.midX)
        XCTAssertEqual(panel.minY, 10)
        XCTAssertEqual(panel.width, (work.width * 0.72).rounded())
        XCTAssertTrue(work.contains(panel))
    }

    func testRevealedAutoHiddenDockDoesNotOverlapPanel() throws {
        let dock = try XCTUnwrap(DockGeometry.bottomDock([CGRect(x: 400, y: 907, width: 712, height: 75)],
                                                       on: display, visible: display, primaryTop: 982))
        let panel = DockGeometry.panelFrame(visible: display, dock: dock, height: 270)
        XCTAssertEqual(panel.width, 712)
        XCTAssertEqual(panel.minY, 85)
    }

    func testMinimumWidthAndClampingNeverPushPanelOffScreen() {
        let edge = CGRect(x: 1460, y: 0, width: 45, height: 72)
        let panel = DockGeometry.panelFrame(visible: visible, dock: edge, height: 270)
        XCTAssertEqual(panel.width, 220)
        XCTAssertEqual(panel.maxX, visible.maxX)
        let tiny = CGRect(x: -201, y: 87, width: 175, height: 99)
        XCTAssertEqual(DockGeometry.panelFrame(visible: tiny, dock: nil, height: 270), tiny)
    }
}

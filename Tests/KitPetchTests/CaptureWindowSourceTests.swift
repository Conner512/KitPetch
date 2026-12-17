import XCTest
@testable import KitPetch

/// Synthetic shareable-content geometry. No screen enumeration or capture.
final class CaptureWindowSourceTests: XCTestCase {
    private let display = CGRect(x: -1440, y: -300, width: 1440, height: 900)

    func testRegionCountsOverlappingOwnersOnceIncludingNonFrontmostApplications() {
        let area = CGRect(x: 100, y: 650, width: 300, height: 200)
        let region = CGRect(x: -1340, y: -250, width: 300, height: 200)
        let windows: [CaptureWindowSource] = [
            .init(bundleID: "front", frame: region),
            .init(bundleID: "front", frame: region.insetBy(dx: 10, dy: 10)),
            .init(bundleID: "sensitive", frame: region.offsetBy(dx: 299.5, dy: 0)),
            .init(bundleID: "touchesEdge", frame: region.offsetBy(dx: 300, dy: 0)),
            .init(bundleID: "wrongY", frame: region.offsetBy(dx: 0, dy: 600)),
            .init(bundleID: "otherDisplay", frame: CGRect(origin: .zero, size: display.size))
        ]
        let ids = CaptureWindowSource.owners(mode: .area, selected: nil, display: display,
                                             screenSize: display.size, area: area, windows: windows)
        XCTAssertEqual(ids, ["front", "sensitive"])
    }

    func testFullScreenIgnoresInactiveWindowsOverlaysAndOtherScreens() {
        let windows: [CaptureWindowSource] = [
            .init(bundleID: "hidden", frame: display, onScreen: false),
            .init(bundleID: "overlay", frame: display, layer: 1),
            .init(bundleID: "wallpaper", frame: display, layer: -1),
            .init(bundleID: "neighbor", frame: display.offsetBy(dx: 1440, dy: 0)),
            .init(bundleID: "spansDisplays", frame: display.offsetBy(dx: 1410, dy: 0)),
            .init(bundleID: "visible", frame: display.insetBy(dx: 20, dy: 20)),
            .init(bundleID: nil, frame: display), .init(bundleID: "", frame: display)
        ]
        XCTAssertEqual(CaptureWindowSource.owners(mode: .screen, selected: nil, display: display,
                                                  screenSize: display.size, area: nil, windows: windows),
                       ["spansDisplays", "visible"])
    }

    func testFractionalSelectionOnScaledDisplayWithPositiveOrigin() {
        let screen = CGSize(width: 1440, height: 900)
        let monitor = CGRect(x: 1700, y: 180, width: 2880, height: 1800)
        let area = CGRect(x: 17.5, y: 55, width: 100, height: 25.5)
        // Top-left in display coordinates is (1735, 1819).
        let windows: [CaptureWindowSource] = [
            .init(bundleID: "inside", frame: CGRect(x: 1735, y: 1819, width: 2, height: 2)),
            .init(bundleID: "outside", frame: CGRect(x: 1735, y: 1817, width: 2, height: 2))
        ]
        XCTAssertEqual(CaptureWindowSource.owners(mode: .area, selected: nil, display: monitor,
                                                  screenSize: screen, area: area, windows: windows), ["inside"])
    }

    func testWindowModeChecksOnlyTheSelectedOwnerAndTextDoesNotCollectOwners() {
        func unexpected() -> [CaptureWindowSource] {
            XCTFail("Single-window capture or screen text should not inspect other owners")
            return []
        }
        for id in ["selected", "", nil] as [String?] {
            let sources = CaptureWindowSource.owners(mode: .window, selected: id, display: display,
                                                     screenSize: display.size, area: nil, windows: unexpected())
            XCTAssertEqual(sources, id == "selected" ? ["selected"] : [])
        }
        XCTAssertTrue(CaptureWindowSource.owners(mode: .screenText, selected: nil, display: display,
                                                screenSize: display.size, area: nil, windows: unexpected()).isEmpty)
    }
}

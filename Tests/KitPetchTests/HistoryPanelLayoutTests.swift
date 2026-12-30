import XCTest
@testable import KitPetch

final class HistoryPanelLayoutTests: XCTestCase {
    @MainActor func testBothPanesFitIncludingCompactDockWidths() {
        for points in 220...2560 {
            let size = CGSize(width: points, height: 440)
            let layout = HistoryPanelLayout(size: size, header: HistoryPanelView.headerHeight)
            let width = size.width - 2 * HistoryPanelLayout.inset
            let height = size.height - HistoryPanelView.headerHeight - HistoryPanelLayout.inset
            XCTAssertGreaterThanOrEqual(layout.preview.width, 196)
            XCTAssertGreaterThanOrEqual(layout.list.width, 194)
            if layout.stacked {
                XCTAssertEqual(layout.preview.width, width)
                XCTAssertEqual(layout.list.width, width)
                XCTAssertEqual(layout.preview.height + HistoryPanelLayout.spacing + layout.list.height, height)
            } else {
                XCTAssertEqual(layout.preview.width + HistoryPanelLayout.spacing + layout.list.width, width)
                XCTAssertEqual(layout.preview.height, height)
                XCTAssertEqual(layout.list.height, height)
            }
        }
    }

    func testShortDockExpandsOnItsOwnDisplayWithoutMovingUp() {
        for width: CGFloat in [248, 424, 560, 900, 1024, 1440, 2048] {
            let visible = CGRect(x: -2048, y: -1030, width: width, height: 980)
            let dock = CGRect(x: visible.maxX - 220, y: -1020, width: 220, height: 440)
            let panel = HistoryPanelLayout.panelFrame(docked: dock, visible: visible)
            XCTAssertTrue(visible.contains(panel))
            XCTAssertEqual(panel.minY, dock.minY)
            XCTAssertEqual(panel.width, min(960, width - 24))
        }
    }

    func testLinksStayTextWithoutNetworkAccess() {
        XCTAssertTrue(HistoryPanelLayout.isWebLink("https://example.com/docs"))
        for value in ["hello", "https://example.com/docs\ntext", "https://", "file:///tmp"] {
            XCTAssertFalse(HistoryPanelLayout.isWebLink(value))
        }
    }
}

import XCTest
@testable import KitPetch

final class HistoryPanelLayoutTests: XCTestCase {
    func testShortDockKeepsCardsWithinBothInsets() {
        for points in 220...2560 {
            let width = CGFloat(points)
            let card = HistoryPanelLayout.cardWidth(panelWidth: width)
            XCTAssertGreaterThanOrEqual(card, 196)
            let count = HistoryPanelLayout.columns(panelWidth: width)
            XCTAssertTrue((1...6).contains(count))
            if count == 1 {
                XCTAssertLessThanOrEqual(card, 270)
            } else {
                let occupied = CGFloat(count) * card + CGFloat(count - 1) * HistoryPanelLayout.spacing
                XCTAssertEqual(occupied + 2 * HistoryPanelLayout.inset, width, accuracy: 0.001)
            }
            XCTAssertLessThanOrEqual(card + 2 * HistoryPanelLayout.inset, width)
        }
    }

    func testWholeCardsFitAtReviewWidths() {
        let gap = HistoryPanelLayout.spacing
        for (width, columns): (CGFloat, CGFloat) in [
            (2048, 6), (1524, 6), (1440, 6), (1408, 6), (1407, 5), (1200, 5), (1080, 4),
            (978, 4), (846, 3), (716, 3), (424, 2), (248, 1), (220, 1)
        ] {
            let card = HistoryPanelLayout.cardWidth(panelWidth: width)
            XCTAssertEqual(card * columns + gap * (columns - 1) + 2 * HistoryPanelLayout.inset,
                           width, accuracy: 0.001)
        }
    }
}

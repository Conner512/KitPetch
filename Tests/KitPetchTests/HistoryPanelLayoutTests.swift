import XCTest
@testable import KitPetch

final class HistoryPanelLayoutTests: XCTestCase {
    func testShortDockKeepsCardsWithinBothInsets() {
        for points in 220...1600 {
            let width = CGFloat(points)
            let card = HistoryPanelLayout.cardWidth(panelWidth: width)
            XCTAssertGreaterThanOrEqual(card, 196)
            XCTAssertLessThanOrEqual(card, 270)
            XCTAssertLessThanOrEqual(card + 2 * HistoryPanelLayout.inset, width)
        }
    }

    func testWholeCardsFitAtReviewWidths() {
        let gap = HistoryPanelLayout.spacing
        for (width, columns): (CGFloat, CGFloat) in [(978, 4), (716, 3), (424, 2), (248, 1), (220, 1)] {
            let card = HistoryPanelLayout.cardWidth(panelWidth: width)
            XCTAssertEqual(card * columns + gap * (columns - 1) + 2 * HistoryPanelLayout.inset,
                           width, accuracy: 0.001)
        }
    }
}

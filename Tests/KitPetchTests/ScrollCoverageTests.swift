import ApplicationServices
import XCTest
@testable import KitPetch

final class ScrollCoverageTests: XCTestCase {
    private let area = CGRect(x: -900, y: -700, width: 720, height: 480)

    func testQuartzSelectionOnSecondDisplayAndMissingFooter() throws {
        let screen = CGRect(x: -1440, y: 900, width: 1440, height: 900)
        let selection = CGRect(x: 540, y: 300, width: 720, height: 400)
        for scale: CGFloat in [1, 2] {
            let viewport = try XCTUnwrap(ScrollViewport(selection: selection, display: screen,
                                                        primaryTop: 900, scale: scale))
            XCTAssertEqual(viewport.globalSource, CGRect(x: -900, y: -700, width: 720, height: 400))
            XCTAssertEqual(ScrollCoverage(selection: viewport.globalSource, viewport: area), .bottom)
            XCTAssertEqual(viewport.pixels.height, 400 * scale, "Detection must not expand the selected area.")
        }
    }

    func testClassifiesEdgesButIgnoresRoundingBordersAndScrollbar() {
        func gap(_ rect: CGRect) -> ScrollCoverage? { ScrollCoverage(selection: rect, viewport: area) }
        XCTAssertNil(gap(area))
        XCTAssertNil(gap(area.insetBy(dx: -20, dy: -20)))
        XCTAssertNil(gap(area.insetBy(dx: 16, dy: 2)))
        XCTAssertNil(gap(.null))
        XCTAssertNil(gap(.infinite))
        XCTAssertNil(gap(area.offsetBy(dx: 1000, dy: 0)))
        XCTAssertEqual(gap(area.offsetBy(dx: 0, dy: 8)), .top)
        XCTAssertEqual(gap(area.offsetBy(dx: 0, dy: -8)), .bottom)
        XCTAssertEqual(gap(area.insetBy(dx: 0, dy: 14)), .both)
        XCTAssertEqual(gap(area.insetBy(dx: 100, dy: 0)), .sides)
        XCTAssertEqual(gap(area.insetBy(dx: 100, dy: 0).offsetBy(dx: 0, dy: -8)), .bottom)
    }

    func testUsesClippedNestedScrollContainerNotDocumentOrWindowBounds() {
        let window = area.insetBy(dx: -90, dy: -80)
        let nested = CGRect(x: -800, y: -720, width: 400, height: 435)
        let point = CGPoint(x: -600, y: -500)
        func visible(_ containers: [CGRect]) -> CGRect? {
            ScrollAXWindow.visibleArea(at: point, window: window, containers: containers)
        }
        XCTAssertEqual(visible([nested, area]), CGRect(x: -800, y: -700, width: 400, height: 415))
        XCTAssertEqual(visible([area]), area)
        XCTAssertNil(visible([]))
        XCTAssertNil(visible([area, .zero]))
        XCTAssertNil(visible([area, .infinite]))
        XCTAssertNil(visible([area, area.offsetBy(dx: 800, dy: 0)]))
        let page = CGRect(x: area.minX, y: area.minY, width: area.width, height: 16_000)
        XCTAssertFalse(ScrollAXWindow.isContainer(role: "AXWebArea", frame: page, window: window, verticalBar: true))
        XCTAssertTrue(ScrollAXWindow.isContainer(role: "AXWebArea", frame: area, window: window, verticalBar: false))
        XCTAssertTrue(ScrollAXWindow.isContainer(role: kAXScrollAreaRole, frame: area, window: window, verticalBar: false))
        XCTAssertFalse(ScrollAXWindow.isContainer(role: kAXGroupRole, frame: area, window: window, verticalBar: false))
    }

    func testNonBlockingAdviceNeverHidesRecoveryOrChangesStep() {
        for automatic in [true, false] {
            var plan = ScrollProgress(automatic: automatic, now: 0)
            XCTAssertEqual(ScrollCoverage.bottom.hint(plan, elapsed: 0.1), ScrollCoverage.bottom.rawValue)
            XCTAssertEqual(ScrollCoverage.bottom.hint(plan, elapsed: 4), plan.hint)
            XCTAssertEqual(plan.advance(.appended, count: 1, now: 0.1, finishing: false), automatic ? .scroll : .wait)
            XCTAssertFalse(plan.blocked)
            XCTAssertEqual(plan.advance(.noMatch, count: 1, now: 0.4, finishing: false), .wait)
            XCTAssertEqual(ScrollCoverage.bottom.hint(plan, elapsed: 0.4), plan.hint)
            if automatic {
                plan.block("鼠标已移开")
                XCTAssertEqual(ScrollCoverage.bottom.hint(plan, elapsed: 0.5), "鼠标已移开")
            }
        }
    }

    func testEveryNoticeIsLocalizedAndOffersAnAction() {
        let zh = CaptureLabels(language: "zh-Hans"), en = CaptureLabels(language: "en")
        for notice in ScrollCoverage.allCases {
            XCTAssertTrue(zh(notice.rawValue).contains("重截"))
            XCTAssertTrue(en(notice.rawValue).contains("Reselect"))
        }
        XCTAssertTrue(zh(ScrollCoverage.bottom.rawValue).contains("向下"))
        XCTAssertTrue(en(ScrollCoverage.bottom.rawValue).contains("Bottom"))
    }
}

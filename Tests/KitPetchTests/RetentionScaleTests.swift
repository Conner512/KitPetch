import XCTest
@testable import KitPetch

final class RetentionScaleTests: XCTestCase {
    func testPresetsAndEndpointsRoundTrip() {
        let scale = RetentionScale()
        XCTAssertEqual(scale.marks, [1, 7, 30, 365, 0])
        XCTAssertEqual(scale.day(at: -0.3), 1)
        XCTAssertEqual(scale.day(at: 1.3), 0)
        for day in scale.marks {
            XCTAssertEqual(scale.day(at: scale.position(for: day)), day)
        }
        XCTAssertEqual(scale.neighbor(of: 1, forward: false), 1)
        XCTAssertEqual(scale.neighbor(of: 0, forward: true), 0)
    }

    func testCustomDaysSitBetweenPresetsAndArrowKeysGoToAdjacentMarks() {
        let scale = RetentionScale()
        XCTAssertGreaterThan(scale.position(for: 58), scale.position(for: 30))
        XCTAssertLessThan(scale.position(for: 58), scale.position(for: 365))
        XCTAssertEqual(scale.neighbor(of: 58, forward: false), 30)
        XCTAssertEqual(scale.neighbor(of: 58, forward: true), 365)
        XCTAssertEqual(scale.neighbor(of: 365, forward: true), 0)
        XCTAssertEqual(scale.neighbor(of: 0, forward: false), 365)
        XCTAssertEqual(scale.day(at: 0.874), 365)
        XCTAssertEqual(scale.day(at: 0.876), 0)
        XCTAssertEqual(RetentionScale.label(0), "永久")
    }

    func testAllDurationsAreAvailableOnFirstLaunch() {
        var prefs = Preferences()
        XCTAssertEqual(prefs.days, 30)
        for n in 0...365 {
            prefs.setRetention(days: n)
            XCTAssertEqual(prefs.days, n)
        }
        prefs.setRetention(days: -1)
        XCTAssertEqual(prefs.days, 1)
        prefs.setRetention(days: 999)
        XCTAssertEqual(prefs.days, 365)
    }
}

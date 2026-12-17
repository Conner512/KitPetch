import XCTest
@testable import KitPetch

final class ClipboardGlassTests: XCTestCase {
    func testNormalAppearanceLeavesGlassToTheSystem() {
        XCTAssertFalse(ClipboardGlass.needsSolidBackground(reduceTransparency: false, increasedContrast: false))
    }

    func testEitherAccessibilityPreferenceTakesPriority() {
        for (reduce, high) in [(true, false), (false, true), (true, true)] {
            XCTAssertTrue(ClipboardGlass.needsSolidBackground(reduceTransparency: reduce, increasedContrast: high))
        }
    }
}

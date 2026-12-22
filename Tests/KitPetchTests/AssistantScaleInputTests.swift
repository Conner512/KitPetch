import XCTest
@testable import KitPetch

final class AssistantScaleInputTests: XCTestCase {
    func testManualEntryMatchesEverySliderPercentage() {
        for percent in 67...150 {
            let scale = AssistantScaleInput.scale(forPercent: Double(percent))
            XCTAssertEqual(scale, percent == 67 ? 1 / 1.5 : Double(percent) / 100)
            var input = AssistantScaleInput()
            XCTAssertEqual(input.text(for: scale), "\(percent)%")
            input.draft = input.text(for: scale)
            XCTAssertEqual(input.commit(), scale)
            XCTAssertNil(input.draft)
        }
    }

    func testPastedPercentagesAndBounds() {
        for (text, expected) in [(" 80 ", 0.8), ("８０％", 0.8), (" 125 %\n", 1.25),
                                 ("99.5%", 1), ("0", 1 / 1.5), ("155%", 1.5)] {
            var input = AssistantScaleInput(draft: text)
            XCTAssertEqual(input.commit(), expected, text)
            XCTAssertNil(input.draft)
        }
    }

    func testTypingCancelAndInvalidEntryRestoreSavedValue() {
        var input = AssistantScaleInput()
        for draft in ["", "1", "12", "125"] {
            input.draft = draft
            XCTAssertEqual(input.text(for: 0.8), draft)
        }
        input.draft = nil
        XCTAssertNil(input.commit())
        XCTAssertEqual(input.text(for: 0.8), "80%")
        for invalid in ["", "  ", "%", "％％", "12 5", "NaN", "1e2", "80%%", "67px", "1.2.3"] {
            input.draft = invalid
            XCTAssertNil(input.commit(), invalid)
            XCTAssertEqual(input.text(for: 0.8), "80%")
        }
        XCTAssertEqual(input.text(for: 1.5), "150%")
    }
}

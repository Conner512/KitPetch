import Foundation
import XCTest
@testable import KitPetch

final class PreviewTimeTests: XCTestCase {
    func testOneMinuteDefaultAndValidatedCustomDurations() {
        XCTAssertEqual(Preferences().previewSeconds, 60)
        XCTAssertEqual(PreviewTiming.label(60), "1 分钟")
        XCTAssertEqual(PreviewTiming.label(90), "1 分 30 秒")
        XCTAssertEqual(PreviewTiming.label(0), "手动关闭")
        XCTAssertTrue(PreviewTiming.presets.contains(60))
        for s in ["", "-3", "1.5", "0", "3601", "aa"] { XCTAssertNil(PreviewTiming.parse(s)) }
        XCTAssertEqual(PreviewTiming.parse(" 90 "), 90)
        XCTAssertEqual(PreviewTiming.parse("3600"), 3600)
    }
    func testMigratingLegacyPreferencesKeepsExistingHistoryAndExplicitDurations() throws {
        let name = "KitPetchTests.Duration." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        for previous in [0,3,5,8,15] {
            var p = Preferences()
            p.previewSeconds = previous
            p.previewTimingVersion = nil
            p.history = false
            p.onboarded = true
            p.autoSave = true
            p.showPreview = false
            p.excluded.insert("test.exclude")
            p.save(defaults)
            let loaded = Preferences.load(defaults)
            p.previewTimingVersion = 1
            if previous == 5 { p.previewSeconds = 60 }
            XCTAssertEqual(loaded, p)
            XCTAssertEqual(Preferences.load(defaults), p)
        }
    }
    func testNewFiveSecondsAndCustomSecondsSurviveRestart() throws {
        let name = "KitPetchTests.Duration." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        for duration in [5, 37, 123, 3600, 0] {
            var p = Preferences()
            p.previewSeconds = duration
            p.save(defaults)
            XCTAssertEqual(Preferences.load(defaults).previewSeconds, duration)
        }
    }
}

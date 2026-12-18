import Foundation
import XCTest
@testable import KitPetch

final class UpdateScheduleTests: XCTestCase {
    private func calendar(_ identifier: String = "Asia/Shanghai") -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: identifier)!
        return calendar
    }

    private func date(_ value: String) -> Date {
        ISO8601DateFormatter().date(from: value)!
    }

    func testIntervalUsesNativeSchedulerAndClockUsesLocalTime() {
        let now = date("2026-12-18T08:59:59+08:00")
        var schedule = UpdateSchedule()
        XCTAssertNil(schedule.next(after: now))
        schedule.frequency = .daily
        let nine = date("2026-12-18T09:00:00+08:00")
        XCTAssertEqual(schedule.next(after: now, calendar: calendar()), nine)
        XCTAssertEqual(schedule.next(after: nine, calendar: calendar()), nine.addingTimeInterval(86400))
        XCTAssertEqual(schedule.next(after: now, calendar: calendar("Europe/London")),
                       date("2026-12-18T09:00:00Z"))
        schedule.frequency = .weekly
        schedule.minuteOfDay = 0
        schedule.weekday = 2
        let monday = date("2026-12-21T00:00:00+08:00")
        XCTAssertEqual(schedule.next(after: now, calendar: calendar()), monday)
        XCTAssertEqual(schedule.next(after: monday, calendar: calendar()), monday.addingTimeInterval(7 * 86400))
    }

    func testDaylightSavingGapAndRepeatedHourAreCheckedOnce() {
        let pacific = calendar("America/Los_Angeles")
        let missing = UpdateSchedule(frequency: .daily, minuteOfDay: 150)
        let before = date("2026-03-08T01:59:59-08:00")
        let firstValid = date("2026-03-08T03:00:00-07:00")
        XCTAssertEqual(missing.next(after: before, calendar: pacific), firstValid)
        XCTAssertEqual(missing.next(after: firstValid, calendar: pacific), date("2026-03-09T02:30:00-07:00"))
        let repeated = UpdateSchedule(frequency: .daily, minuteOfDay: 90)
        let first = date("2026-11-01T01:30:00-07:00")
        XCTAssertEqual(repeated.next(after: first.addingTimeInterval(-60), calendar: pacific), first)
        XCTAssertEqual(repeated.next(after: first, calendar: pacific), date("2026-11-02T01:30:00-08:00"))
    }

    func testReopenWakeAndDelayedTimerShareOneCatchUpCheck() throws {
        let name = "KitPetchTests.UpdateClock." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let schedule = UpdateSchedule(frequency: .daily)
        let start = date("2026-12-12T08:00:00+08:00")
        let now = date("2026-12-18T10:00:00+08:00")
        var clock = UpdateClock(schedule: schedule, enabled: true, anchor: start)
        let result = clock.advance(now: now, lastCheck: nil, calendar: calendar())
        XCTAssertTrue(result.due)
        XCTAssertEqual(result.next, date("2026-12-19T09:00:00+08:00"))
        clock.save(to: defaults)
        var restored = try XCTUnwrap(UpdateClock.load(from: defaults))
        XCTAssertEqual(restored, clock)
        XCTAssertFalse(restored.advance(now: now, lastCheck: nil, calendar: calendar()).due)
        XCTAssertTrue(restored.advance(now: try XCTUnwrap(result.next), lastCheck: nil, calendar: calendar()).due)
    }

    func testManualCheckAlreadyCoveredSlotAndDisabledClockNeverFires() {
        let schedule = UpdateSchedule(frequency: .daily)
        let start = date("2026-12-18T06:30:00+08:00")
        let now = date("2026-12-18T10:00:00+08:00")
        var clock = UpdateClock(schedule: schedule, enabled: true, anchor: start)
        let manual = date("2026-12-18T09:00:00+08:00")
        XCTAssertFalse(clock.advance(now: now, lastCheck: manual, calendar: calendar()).due)
        let earlier = start.addingTimeInterval(-3600)
        XCTAssertFalse(clock.advance(now: earlier, lastCheck: manual, calendar: calendar()).due)
        XCTAssertEqual(clock.anchor, earlier)
        var disabled = UpdateClock(schedule: schedule, enabled: false, anchor: start)
        let step = disabled.advance(now: now, lastCheck: nil, calendar: calendar())
        XCTAssertFalse(step.due)
        XCTAssertNil(step.next)
    }

    @MainActor func testFrequencyChangesAndOptOutPersistWithoutLosingAnOffer() async throws {
        let name = "KitPetchTests.UpdateSchedule." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let updates = AppUpdates(defaults: defaults, installedBuild: 8)
        XCTAssertTrue(updates.automatic)
        XCTAssertEqual(updates.schedule.frequency, .interval)
        XCTAssertEqual(updates.intervalHours, 24)
        updates.found(build: "9", version: "1.0")
        var weekly = UpdateSchedule(frequency: .weekly, weekday: 7)
        weekly.pickerTime = date("2026-01-03T23:59:00Z")
        XCTAssertEqual(weekly.minuteOfDay, 1439)
        XCTAssertEqual(weekly.pickerTime, date("2001-01-01T23:59:00Z"))
        updates.setSchedule(weekly)
        updates.setSchedule(UpdateSchedule(frequency: .daily, minuteOfDay: 1440))
        updates.setSchedule(UpdateSchedule(frequency: .weekly, weekday: 0))
        updates.setAutomatic(false)
        let restored = AppUpdates(defaults: defaults, installedBuild: 8)
        XCTAssertEqual(restored.schedule, weekly)
        XCTAssertFalse(restored.automatic)
        XCTAssertTrue(restored.reminder)
        restored.setAutomatic(true)
        restored.setSchedule(UpdateSchedule())
        XCTAssertNil(UpdateClock.load(from: defaults))
        XCTAssertTrue(restored.reminder)
    }
}

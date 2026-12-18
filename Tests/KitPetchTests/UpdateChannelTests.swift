import Foundation
import XCTest
@testable import KitPetch

@MainActor
final class UpdateChannelTests: XCTestCase {
    private func preferences() throws -> UserDefaults {
        let suite = "KitPetch.Test.UpdateChannel." + UUID().uuidString
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    func testMainIsDefaultAndBetaOnlyChangesTheGitBranch() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Resources/Info.plist"))
        let info = try XCTUnwrap(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let main = try XCTUnwrap((info["SUFeedURL"] as? String).flatMap(URL.init(string:)))
        let defaults = try preferences()
        let updates = AppUpdates(defaults: defaults)
        XCTAssertFalse(updates.betaEnabled)
        XCTAssertEqual(updates.channel.feedURL(from: main).absoluteString,
                       "https://raw.githubusercontent.com/Conner512/KitPetch/main/appcast.xml")
        updates.setBetaEnabled(true)
        XCTAssertEqual(updates.channel.feedURL(from: main).absoluteString,
                       "https://raw.githubusercontent.com/Conner512/KitPetch/beta/appcast.xml")
        let restored = AppUpdates(defaults: defaults)
        XCTAssertEqual(restored.channel, .beta)
        restored.setBetaEnabled(false)
        XCTAssertEqual(AppUpdates(defaults: defaults).channel.feedURL(from: main), main)
        for term in ["beta", "Beta 版本", "测试版", "更新通道"] {
            XCTAssertEqual(SettingsSection.results(for: term), [.updates])
        }
    }

    func testExistingMainBadgeAndBetaBadgeAreIndependentAcrossSwitchAndRestart() async throws {
        let defaults = try preferences()
        let main = AppUpdates.Offer(build: 21, version: "1.1")
        defaults.set(try JSONEncoder().encode(main), forKey: "updates.pending.v1")
        let updates = AppUpdates(defaults: defaults, installedBuild: 20)
        XCTAssertEqual(updates.offer, main)
        updates.setBetaEnabled(true)
        XCTAssertFalse(updates.reminder)
        updates.found(build: "22", version: "1.2-beta.1")
        let restored = AppUpdates(defaults: defaults, installedBuild: 20)
        XCTAssertEqual(restored.offer?.version, "1.2-beta.1")
        restored.setBetaEnabled(false)
        XCTAssertEqual(restored.offer, main)
        restored.skipped(build: "21")
        XCTAssertFalse(restored.reminder)
        restored.setBetaEnabled(true)
        XCTAssertEqual(restored.offer?.build, 22)
        restored.setBetaEnabled(false)
        XCTAssertFalse(restored.reminder)
    }

    func testLeavingBetaWaitsForANewerMainBuild() async throws {
        let defaults = try preferences()
        let before = AppUpdates(defaults: defaults, installedBuild: 100)
        before.found(build: "101", version: "1.1")
        before.setBetaEnabled(true)
        before.found(build: "102", version: "1.2-beta.1")
        let after = AppUpdates(defaults: defaults, installedBuild: 102)
        XCTAssertFalse(after.reminder)
        after.setBetaEnabled(false)
        XCTAssertFalse(after.reminder)
        after.found(build: "101", version: "1.1")
        after.found(build: "102", version: "1.2")
        XCTAssertFalse(after.reminder)
        after.found(build: "103", version: "1.2")
        XCTAssertEqual(after.offer?.build, 103)
    }

    func testSwitchPreservesDisabledScheduleAndRestoresEachCheckDate() async throws {
        let defaults = try preferences()
        let schedule = UpdateSchedule(frequency: .weekly, minuteOfDay: 1090, weekday: 6)
        let earlier = Date(timeIntervalSinceReferenceDate: 551_000_000)
        let later = earlier.addingTimeInterval(3600)
        let clock = UpdateClock(schedule: schedule, enabled: false, anchor: earlier)
        clock.save(to: defaults)
        defaults.set(earlier, forKey: UpdateChannel.main.dateKey)
        defaults.set(later, forKey: UpdateChannel.beta.dateKey)
        let updates = AppUpdates(defaults: defaults)
        XCTAssertEqual(updates.lastCheck, earlier)
        updates.setBetaEnabled(true)
        XCTAssertEqual(updates.lastCheck, later)
        XCTAssertFalse(updates.automatic)
        let restored = AppUpdates(defaults: defaults)
        XCTAssertEqual(restored.lastCheck, later)
        restored.setBetaEnabled(false)
        XCTAssertEqual(restored.lastCheck, earlier)
        XCTAssertEqual(restored.schedule, schedule)
        XCTAssertFalse(restored.automatic)
        XCTAssertEqual(UpdateClock.load(from: defaults), clock)
    }
}

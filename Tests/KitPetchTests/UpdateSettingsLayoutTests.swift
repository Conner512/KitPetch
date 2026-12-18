import AppKit
import SwiftUI
import XCTest
@testable import KitPetch

@MainActor
final class UpdateSettingsLayoutTests: XCTestCase {
    func testChannelLockKeepsBetaRowSize() async {
        _ = NSApplication.shared
        for isOn in [true, false] {
            let idle = measure(BetaUpdateRow(isOn: .constant(isOn), isLocked: false), width: 540)
            let busy = measure(BetaUpdateRow(isOn: .constant(isOn), isLocked: true), width: 540)
            XCTAssertEqual(busy, idle)
            XCTAssertEqual(busy.height, SettingsStyle.rowHeight, accuracy: 0.5)
        }
    }

    func testUpdateSettingsHaveOneHeightAcrossSchedulesAndOffers() async throws {
        _ = NSApplication.shared
        let suite = "KitPetch.UpdateSettingsLayout." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Date(timeIntervalSinceReferenceDate: 770_000_000), forKey: UpdateChannel.beta.dateKey)
        for window in [SettingsStyle.minimumSize, SettingsStyle.defaultSize] {
            let updates = AppUpdates(defaults: defaults, installedBuild: 50)
            let width = window.width - 56
            func size() -> CGSize {
                measure(UpdateSettingsPane(updates: updates, version: "0.7.4 (50)"), width: width)
            }
            let initial = size()
            XCTAssertLessThanOrEqual(initial.width, width)
            XCTAssertLessThanOrEqual(initial.height + 44, window.height)
            updates.setAutomatic(false)
            updates.setBetaEnabled(true)
            XCTAssertTrue(updates.betaEnabled)
            XCTAssertNotNil(updates.lastCheck)
            XCTAssertEqual(size(), initial)
            updates.setAutomatic(true)
            for kind in UpdateSchedule.Frequency.allCases {
                updates.setSchedule(UpdateSchedule(frequency: kind, minuteOfDay: 1110, weekday: 4))
                XCTAssertEqual(size(), initial)
                updates.found(build: "51", version: "0.7.4 Beta 3")
                XCTAssertEqual(size(), initial)
                updates.skipped(build: "51")
                XCTAssertEqual(size(), initial)
            }
            updates.setSchedule(UpdateSchedule())
            updates.setBetaEnabled(false)
        }
    }

    private func measure<V: View>(_ view: V, width: CGFloat) -> NSSize {
        let host = NSHostingController(rootView: view.font(SettingsStyle.body).tint(KP.accent))
        return host.sizeThatFits(in: NSSize(width: width, height: 1024))
    }
}

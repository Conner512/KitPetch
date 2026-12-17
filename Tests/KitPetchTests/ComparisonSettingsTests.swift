import AppKit
import SwiftUI
import XCTest
@testable import KitPetch

final class ComparisonSettingsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testDefaultsFollowCopyModeAndIndependentChoicesSurviveRestart() throws {
        let suite = "KitPetch.CompareSettings." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var prefs = Preferences()
        prefs.setRetention(days: 30)
        prefs.storageLimitMB = 2048
        // Simulate the previous version, with no serialized comparison key.
        prefs.save(defaults)
        var loaded = Preferences.load(defaults)
        XCTAssertFalse(loaded.comparison.enabled)
        XCTAssertEqual(loaded.comparison.savingRule, .system)
        XCTAssertEqual(loaded.comparison.days(loaded), 30)
        XCTAssertEqual(loaded.comparison.limitMB(loaded), 2048)
        loaded.comparison.enabled = true
        loaded.autoCopy = false
        XCTAssertEqual(loaded.comparison.days(loaded), 1)
        XCTAssertEqual(loaded.comparison.limitMB(loaded), 512)
        loaded.comparison.customDays = 0
        loaded.comparison.customLimitMB = 123
        loaded.autoCopy = true
        loaded.save(defaults)
        var restored = Preferences.load(defaults)
        XCTAssertTrue(restored.comparison.enabled)
        XCTAssertEqual(restored.comparison.savingRule, .custom)
        XCTAssertEqual(restored.comparison.days(restored), 0)
        XCTAssertEqual(restored.comparison.limitMB(restored), 123)
        XCTAssertEqual(restored.storageLimitMB, 2048)
        XCTAssertEqual(restored.days, 30)
        restored.comparison.customLimitMB = nil
        XCTAssertEqual(restored.comparison.limitMB(restored), 2048)
        XCTAssertEqual(restored.comparison.days(restored), 0)
    }

    func testSelectingCustomPinsBothValuesAndSwitchingToSystemPreservesThem() throws {
        var prefs = Preferences()
        prefs.autoCopy = false
        prefs.comparison.enabled = true
        prefs.comparison = prefs.comparison.selecting(.custom, in: prefs)
        prefs.autoCopy = true
        prefs.setRetention(days: 20)
        prefs.storageLimitMB = 4_096
        XCTAssertEqual(prefs.comparison.days(prefs), 1)
        XCTAssertEqual(prefs.comparison.limitMB(prefs), 512)

        prefs.comparison.customDays = 0
        prefs.comparison.customLimitMB = 89
        prefs.comparison = prefs.comparison.selecting(.system, in: prefs)
        XCTAssertEqual(prefs.comparison.days(prefs), 20)
        XCTAssertEqual(prefs.comparison.limitMB(prefs), 4_096)
        let saved = try JSONEncoder().encode(prefs)
        var restored = try JSONDecoder().decode(Preferences.self, from: saved)
        XCTAssertEqual(restored.comparison.savingRule, .system)
        restored.autoCopy = false
        XCTAssertEqual(restored.comparison.days(restored), 1)
        XCTAssertEqual(restored.comparison.limitMB(restored), 512)
        restored.comparison = restored.comparison.selecting(.custom, in: restored)
        XCTAssertEqual(restored.comparison.days(restored), 0)
        XCTAssertEqual(restored.comparison.limitMB(restored), 89)
    }

    func testMigratedPartialRulesKeepTheOtherInheritedValue() throws {
        var prefs = Preferences()
        prefs.setRetention(days: 11)
        prefs.storageLimitMB = 1_024
        let legacy = try JSONDecoder().decode(ComparisonPolicy.self,
            from: Data(#"{"enabled":true,"customLimitMB":256}"#.utf8))
        XCTAssertEqual(legacy.savingRule, .custom)
        XCTAssertEqual(legacy.limitMB(prefs), 256)
        XCTAssertEqual(legacy.days(prefs), 11)
        prefs.autoCopy = false
        XCTAssertEqual(legacy.days(prefs), 1)
        let future = try JSONDecoder().decode(ComparisonPolicy.self,
            from: Data(#"{"enabled":true,"storedSavingRule":"future","customDays":-5,"customLimitMB":0}"#.utf8))
        XCTAssertEqual(future.savingRule, .system)
        XCTAssertEqual(future.days(prefs), 1)
        XCTAssertEqual(future.limitMB(prefs), 512)
    }

    private func record(age: TimeInterval, bytes: Int, expires: TimeInterval? = nil) -> ComparisonRecord {
        ComparisonRecord(id: UUID(), date: now.addingTimeInterval(-age), source: nil, width: 12, height: 12,
                         scale: 1, expiresAt: expires.map { now.addingTimeInterval($0) }, bytes: bytes)
    }

    func testCapacityEstimatesMatchStorePruningForTiedTimestamps() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ComparisonStore(directory: root, now: { self.now })
        for age: TimeInterval in [200, 100, 100, 50] {
            let shot = record(age: age, bytes: 0)
            try store.save(shot, png: Data(repeating: 1, count: 1000), thumbnail: Data([2]), limit: 100_000)
        }
        let before = store.records
        let total = store.bytes
        let limit = before.prefix(2).reduce(0) { $0 + $1.bytes }
        let preview = ComparisonImpact.capacity(records: before, bytes: total, limit: limit, now: now)
        XCTAssertEqual(store.records, before)
        XCTAssertEqual(preview.removed.count, 2)
        store.prune(now: now, limit: limit, excluded: [])
        XCTAssertEqual(preview.bytes, total - store.bytes)
        XCTAssertEqual(Set(preview.removed.keys), Set(before.map(\.id)).subtracting(store.records.map(\.id)))
    }

    func testCapacityPrefersExpiredRecordsBeforeOldestAndRechecksIdentities() {
        let old = record(age: 900, bytes: 200)
        let expiring = record(age: 120, bytes: 100, expires: 0)
        let fresh = record(age: 10, bytes: 100)
        let plan = ComparisonImpact.capacity(records: [fresh, expiring, old], bytes: 400, limit: 300, now: now)
        XCTAssertEqual(plan.removed, [expiring.id: 100])
        let later = ComparisonImpact.capacity(records: [fresh, old], bytes: 300, limit: 299, now: now)
        XCTAssertEqual(later.removed, [old.id: 200])
        let different = ComparisonImpact.capacity(records: [fresh, record(age: 950, bytes: 200)],
                                                   bytes: 300, limit: 299, now: now)
        XCTAssertNotEqual(later, different)
    }

    func testApplyingDurationSeparatesImmediateDeletesFromFutureEarlierExpiry() {
        let expired = record(age: 86_400, bytes: 300)
        let unlimited = record(age: 60, bytes: 400)
        let shorter = record(age: 30, bytes: 200, expires: 10)
        let records = [shorter, unlimited, expired]
        let plan = ComparisonImpact.retention(records: records, days: 1, now: now)
        XCTAssertEqual(plan.removed, [expired.id: 300])
        XCTAssertEqual(plan.shortened, [unlimited.id: 400])
        XCTAssertEqual(ComparisonImpact.retention(records: records, days: 0, now: now), ComparisonImpact())
    }

    @MainActor func testEnabledComparisonSettingsFitAtMinimumWidth() async throws {
        _ = NSApplication.shared
        let suite = "KitPetch.ComparisonLayout." + UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        var prefs = Preferences()
        prefs.completeOnboarding(history: true)
        prefs.autoCopy = false
        prefs.comparison.enabled = true
        prefs.save(defaults)
        let store = HistoryStore(directory: root, days: prefs.days)
        let comparisons = ComparisonService(directory: root.appendingPathComponent("Comparison"))
        let controller = AppController(defaults: defaults, store: store, comparisons: comparisons)
        let compact = try await render(controller, name: "ComparisonSettings")
        XCTAssertEqual(controller.prefs.comparison.savingRule, .system)
        var custom = controller.prefs
        custom.comparison = custom.comparison.selecting(.custom, in: custom)
        custom.comparison.customDays = 14
        custom.comparison.customLimitMB = 2048
        XCTAssertTrue(controller.updateComparisonPreferences(custom))
        let expanded = try await render(controller, name: "ComparisonSettingsCustom")
        XCTAssertGreaterThan(expanded, compact + 120)
        XCTAssertEqual(controller.prefs.comparison.savingRule, .custom)
        var follow = controller.prefs
        follow.comparison = follow.comparison.selecting(.system, in: follow)
        XCTAssertTrue(controller.updateComparisonPreferences(follow))
        let collapsed = try await render(controller)
        XCTAssertEqual(collapsed, compact, accuracy: 1)
    }

    @MainActor func testSavingRulePickerRestoresCustomValues() async throws {
        _ = NSApplication.shared
        try XCTSkipUnless(NSScreen.screens.isEmpty, "仅在离屏窗口中测试点按。")
        let suite = "KitPetch.ComparisonPicker." + UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = HistoryStore(directory: root, days: 30)
        let comparisons = ComparisonService(directory: root.appendingPathComponent("Comparison"))
        let controller = AppController(defaults: defaults, store: store, comparisons: comparisons)
        controller.prefs.comparison.enabled = true
        let host = NSHostingView(rootView: ComparisonSettings(controller: controller, usage: comparisons, store: store)
            .font(SettingsStyle.body).padding(28).frame(maxHeight: .infinity, alignment: .top)
            .environment(\.controlActiveState, .key))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: SettingsStyle.minimumSize),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        host.sizingOptions = []
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        func segments(_ view: NSView) -> NSSegmentedControl? {
            if let control = view as? NSSegmentedControl { return control }
            for child in view.subviews {
                if let control = segments(child) { return control }
            }
            return nil
        }
        func pick(_ rule: ComparisonPolicy.SavingRule) async throws {
            if let control = segments(host) {
                control.selectedSegment = rule == .system ? 0 : 1
                XCTAssertTrue(control.sendAction(control.action, to: control.target))
            } else {
                let p = CGPoint(x: host.bounds.width - (rule == .system ? 202 : 98), y: host.bounds.height - 142)
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: p, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                    window.sendEvent(event)
                }
            }
            try await Task.sleep(for: .milliseconds(240))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(Preferences.load(defaults).comparison.savingRule, rule)
        }
        try await pick(.custom)
        controller.prefs.comparison.customDays = 45
        controller.prefs.comparison.customLimitMB = 100
        try await pick(.system)
        XCTAssertEqual(controller.prefs.comparison.days(controller.prefs), controller.prefs.days)
        try await pick(.custom)
        XCTAssertEqual(controller.prefs.comparison.days(controller.prefs), 45)
        XCTAssertEqual(controller.prefs.comparison.limitMB(controller.prefs), 100)
    }

    @MainActor private func render(_ controller: AppController, name: String? = nil) async throws -> CGFloat {
        let width = SettingsStyle.minimumSize.width
        let view = ComparisonSettings(controller: controller, usage: controller.comparisons, store: controller.store)
            .font(SettingsStyle.body).padding(28).background(KP.background)
            .environment(\.controlActiveState, .key)
        let measured = NSHostingController(rootView: view)
        let size = measured.sizeThatFits(in: .init(width: width, height: 1024))
        XCTAssertLessThanOrEqual(size.width, width)
        XCTAssertLessThan(size.height, SettingsStyle.minimumSize.height)
        XCTAssertGreaterThan(size.height, 148)
        guard let name, let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] else { return size.height }
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        let frame = NSRect(origin: .zero, size: NSSize(width: width, height: ceil(size.height)))
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(data.count, 5000)
        let output = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try data.write(to: output.appendingPathComponent(name + ".png"))
        return size.height
    }
}

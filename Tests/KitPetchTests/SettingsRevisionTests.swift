import AppKit
import XCTest
@testable import KitPetch

final class SettingsRevisionTests: XCTestCase {
    private let suite = "KitPetchTests.Settings." + UUID().uuidString
    private var defaults: UserDefaults!
    private var directory: URL!

    override func setUpWithError() throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: directory)
    }

    func testPreviousVersionMigrationAndSettingsRoundTrip() throws {
        var old = Preferences()
        old.onboarded = true
        old.history = false
        old.setRetention(days: 0)
        old.excluded = ["com.example.notes"]
        old.pasteDestination = .clipboard
        old.previewOnLeft = true
        old.appearance = .dark
        old.save(defaults)
        let json = try XCTUnwrap(defaults.data(forKey: "preferences.v1"))
        var dict = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        XCTAssertNil(dict["savedStorageLimitMB"])
        XCTAssertNil(dict["savedGlassOpacity"])
        // An installed 0.1.8 build may have saved a custom tint. Upgrading
        // drops only that obsolete key, regardless of its previous value.
        dict["savedGlassOpacity"] = 0.84
        defaults.set(try JSONSerialization.data(withJSONObject: dict), forKey: "preferences.v1")
        var prefs = Preferences.load(defaults)
        XCTAssertEqual(prefs, old)
        XCTAssertEqual(prefs.storageLimitMB, 512)
        prefs.storageLimitMB = 2048
        prefs.save(defaults)
        let restored = Preferences.load(defaults)
        XCTAssertEqual(restored, prefs)
        XCTAssertFalse(restored.recording)
        XCTAssertEqual(restored.days, 0)
        XCTAssertEqual(restored.storageLimitMB, 2048)
        let saved = try XCTUnwrap(defaults.data(forKey: "preferences.v1"))
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("savedGlassOpacity"))
        prefs.storageLimitMB = 0
        XCTAssertEqual(prefs.storageLimitMB, 2048)
    }

    func testUpgradeKeepsTheActiveRetentionAndRemovesObsoleteFlags() throws {
        // A dormant permanent setting from the other mode must not silently
        // extend a user's active four-day privacy window.
        for (wasPro, forever, expected) in [(false, true, 4), (true, true, 0), (true, false, 91)] {
            var original = Preferences()
            original.onboarded = true
            original.paused = true
            original.autoCopy = false
            original.storageLimitMB = 4_096
            original.excluded = ["org.test.secure"]
            original.comparison.enabled = true
            original.comparison.customDays = 14
            original.hideIslandDuringCapture = true
            var data = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
            data.removeValue(forKey: "retentionDays")
            data["pro"] = wasPro
            data["freeDays"] = 4
            data["proDays"] = 91
            data["keepIndefinitely"] = forever
            defaults.set(try JSONSerialization.data(withJSONObject: data), forKey: "preferences.v1")
            let migrated = Preferences.load(defaults)
            original.setRetention(days: expected)
            XCTAssertEqual(migrated, original)
            XCTAssertEqual(Preferences.load(defaults), migrated)
            let raw = try XCTUnwrap(defaults.data(forKey: "preferences.v1"))
            let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
            for key in ["pro", "freeDays", "proDays", "keepIndefinitely"] { XCTAssertNil(saved[key]) }
            XCTAssertEqual(saved["retentionDays"] as? Int, expected)
        }
    }

    func testCapacityParsingAndSearch() {
        for invalid in ["", "  ", "0", "-5", "1.5", "1 MB", "∞", "4e2", String(Int.max)] {
            XCTAssertNil(StorageInput.parse(invalid, unit: .mb))
            XCTAssertNil(StorageInput.parse(invalid, unit: .gb))
        }
        XCTAssertEqual(StorageInput.parse(" 257 ", unit: .mb), 257)
        XCTAssertEqual(StorageInput.parse("2", unit: .gb), 2048)
        XCTAssertEqual(StorageInput.label(257), "257 MB")
        XCTAssertEqual(StorageInput.label(2048), "2 GB")
        XCTAssertTrue(SettingsSection.results(for: "液态玻璃").isEmpty)
        XCTAssertEqual(SettingsSection.results(for: "存储上限"), [.clipboard])
    }

    @MainActor func testStorageConfirmationCancelThenCommitAndReload() async throws {
        var prefs = Preferences()
        prefs.setRetention(days: 0)
        prefs.save(defaults)
        let store = HistoryStore(directory: directory, days: 0)
        let c = AppController(defaults: defaults, store: store)
        let large = String(repeating: "x", count: 720_000)
        let first = try XCTUnwrap(store.add(.text(large), source: "Fixture"))
        let second = try XCTUnwrap(store.add(.text(large + "y"), source: "Fixture"))
        var prompts = 0
        XCTAssertFalse(c.changeStorageLimit(mb: 1) { _, message in
            prompts += 1
            XCTAssertTrue(message.contains("1 条"))
            return false
        })
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(Preferences.load(defaults).storageLimitMB, 512)
        XCTAssertEqual(store.records.map(\.id), [second, first])
        XCTAssertTrue(c.changeStorageLimit(mb: 1) { _, _ in true })
        XCTAssertEqual(store.records.map(\.id), [second])
        XCTAssertEqual(Preferences.load(defaults).storageLimitMB, 1)
        let loaded = Preferences.load(defaults)
        let reopened = HistoryStore(directory: directory, days: loaded.days,
                                    byteLimit: try XCTUnwrap(HistoryStore.bytes(forMB: loaded.storageLimitMB)))
        let new = try XCTUnwrap(reopened.add(.text(large + "z"), source: "Fixture"))
        XCTAssertEqual(reopened.records.map(\.id), [new])
    }

    @MainActor func testStaleConfirmationDoesNotChangeSettingsOrApplyOldPlan() async throws {
        let store = HistoryStore(directory: directory, days: 7)
        let c = AppController(defaults: defaults, store: store)
        XCTAssertTrue(c.changeStorageLimit(mb: 4096) { _, _ in XCTFail("No deletion"); return false })
        XCTAssertNotNil(store.add(.text(String(repeating: "a", count: 1_048_577)), source: "Fixture"))
        XCTAssertFalse(c.changeStorageLimit(mb: 1) { _, _ in
            _ = store.add(.text("New copy"), source: "Fixture")
            return true
        })
        XCTAssertEqual(store.records.count, 2)
        XCTAssertEqual(c.prefs.storageLimitMB, 4096)
        XCTAssertEqual(Preferences.load(defaults).storageLimitMB, 4096)
    }
}

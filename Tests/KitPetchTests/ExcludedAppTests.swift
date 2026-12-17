import AppKit
import XCTest
@testable import KitPetch

final class ExcludedAppTests: XCTestCase {
    // Private, non-runnable fixtures. Never register, launch or inspect an installed app.
    @MainActor
    private func fixture(_ root: URL, file: String, id: String, label: String,
                         package: String = "APPL") throws -> URL {
        let url = root.appendingPathComponent(file, isDirectory: true)
        let contents = url.appendingPathComponent("Contents")
        let executable = contents.appendingPathComponent("MacOS/Fixture")
        let icon = contents.appendingPathComponent("Resources/Badge.png")
        for file in [executable, icon] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        let info = ["CFBundleIdentifier": id, "CFBundleDisplayName": label, "CFBundlePackageType": package,
                    "CFBundleExecutable": "Fixture", "CFBundleIconFile": "Badge.png"]
        try PropertyListEncoder().encode(info).write(to: contents.appendingPathComponent("Info.plist"))
        try Data([0]).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let context = try XCTUnwrap(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: icon)
        return url
    }

    @MainActor func testAddingAndRemovingExclusionsPersistsOnlyTheRule() async throws {
        let suite = "KitPetchTests.Exclusions." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        // Onboarding is incomplete. No monitoring or authorization is started.
        let controller = AppController(defaults: defaults)
        let original = controller.prefs.excluded
        let id = "test.LocalNotes"
        let location = try fixture(root, file: "Notes.app", id: id, label: "笔记")
        let key = "exclusionDisplay.v1." + id.lowercased()
        controller.addExclusions(from: [location, location])
        XCTAssertEqual(Preferences.load(defaults).excluded, original.union([id]))
        XCTAssertEqual(controller.preferredExclusionURLs[id.lowercased()], location)
        XCTAssertNil(defaults.object(forKey: key))
        let rows = ExcludedApp.list([id], preferredURLs: controller.preferredExclusionURLs,
                                    roots: [], lookup: { _ in [] })
        XCTAssertEqual(rows.map(\.name), ["笔记"])
        defaults.set(["name": "旧名称"], forKey: key)
        try FileManager.default.removeItem(at: location)
        let reopened = AppController(defaults: defaults)
        XCTAssertTrue(reopened.preferredExclusionURLs.isEmpty)
        XCTAssertTrue(reopened.prefs.excluded.contains(id))
        XCTAssertTrue(ExcludedApp.list([id], preferredURLs: controller.preferredExclusionURLs,
                                      roots: [], lookup: { _ in [] }).isEmpty)
        controller.removeExclusion(id)
        XCTAssertNil(defaults.object(forKey: key))
        XCTAssertTrue(controller.preferredExclusionURLs.isEmpty)
        XCTAssertEqual(Preferences.load(defaults).excluded, original)
        controller.removeExclusion("com.apple.Passwords")
        XCTAssertFalse(Preferences.load(defaults).excluded.contains("com.apple.Passwords"))
    }

    @MainActor func testOnlyInstalledPresetsAppearAndRemovalKeepsPrivacyRules() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let system = root.appendingPathComponent("System/Applications")
        let user = root.appendingPathComponent("Home/Applications")
        let rules = Preferences().excluded
        @MainActor func rows() -> [ExcludedApp] {
            ExcludedApp.list(rules, roots: [system, user], lookup: { _ in [] })
        }
        XCTAssertTrue(rows().isEmpty)
        let app = try fixture(system, file: "Passwords.app", id: "com.apple.Passwords", label: "密码", package: "XPC!")
        XCTAssertEqual(rows().map(\.name), ["密码"])
        let image = try XCTUnwrap(rows().first?.icon)
        XCTAssertTrue(image.isValid)
        XCTAssertEqual(image.representations.first?.pixelsWide, 16)
        _ = try fixture(user, file: "1Password.app", id: "com.1password.1password", label: "1Password")
        XCTAssertEqual(Set(rows().map(\.id)), ["com.apple.Passwords", "com.1password.1password"])
        try FileManager.default.removeItem(at: app)
        XCTAssertEqual(rows().map(\.name), ["1Password"])
        XCTAssertTrue(rules.contains("com.apple.Passwords"))
        XCTAssertTrue(rules.contains("com.agilebits.onepassword7"))
    }

    @MainActor func testPreferredURLIsCheckedAndSystemLookupSkipsStaleCopies() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = "example.CustomNotes"
        let preferred = try fixture(root, file: "Chosen.app", id: id.lowercased(), label: "工作笔记")
        let indexed = try fixture(root, file: "Indexed.app", id: id, label: "笔记")
        let wrong = try fixture(root, file: "Different.app", id: "other.bundle", label: "无关应用")
        let hints = [id.lowercased(): preferred]
        XCTAssertEqual(ExcludedApp.list([id], preferredURLs: hints).map(\.name), ["工作笔记"])
        try FileManager.default.removeItem(at: preferred)
        let rows = ExcludedApp.list([id], preferredURLs: hints, roots: [], lookup: { _ in [preferred, wrong, indexed] })
        XCTAssertEqual(rows.map(\.name), ["笔记"])
        XCTAssertEqual(rows.map(\.id), [id])
        // A replacement at the same location must not inherit the old app's identity.
        _ = try fixture(root, file: "Indexed.app", id: "other.replacement", label: "替换后的应用")
        XCTAssertTrue(ExcludedApp.list([id], preferredURLs: hints, roots: [], lookup: { _ in [indexed] }).isEmpty)
    }

    @MainActor func testTrashBrokenAppsAndMissingLegacyIDsHaveNoRows() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = "com.example.notebook"
        let trash = try fixture(root.appendingPathComponent(".Trash"), file: "Removed.app", id: id, label: "已移除")
        let link = root.appendingPathComponent("Alias.app")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: trash)
        let broken = try fixture(root, file: "Broken.app", id: id, label: "缺少程序")
        try FileManager.default.removeItem(at: broken.appendingPathComponent("Contents/MacOS/Fixture"))
        let notAnApp = try fixture(root, file: "Folder", id: id, label: "普通目录")
        let remote = try XCTUnwrap(URL(string: "https://example.invalid/NotLocal.app"))
        let ids: Set<String> = [id, "com.example.legacy-no-metadata"]
        let rows = ExcludedApp.list(ids, preferredURLs: [id: trash], roots: [],
                                    lookup: { _ in [trash, link, broken, notAnApp, remote] })
        XCTAssertTrue(rows.isEmpty)
    }
}

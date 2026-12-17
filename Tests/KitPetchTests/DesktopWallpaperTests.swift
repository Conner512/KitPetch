import SwiftUI
import XCTest
@testable import KitPetch

final class DesktopWallpaperTests: XCTestCase {
    private func sample(_ rgb: UInt32) throws -> CGImage {
        try XCTUnwrap(ShotBackground(style: .solid(rgb)).thumbnail(side: 64))
    }

    func testDefaultPosterRequiresAnUnambiguousGlobalChoice() throws {
        func known(provider: String = "default", hasFiles: Bool = false,
                   display: Bool = false, space: Bool = false, type: String = "linked") throws -> Bool {
            let choice: [String: Any] = ["Provider": provider, "Files": hasFiles ? ["other.png"] : []]
            let group: [String: Any] = ["Type": type, "Linked": ["Content": ["Choices": [choice]]]]
            let plist: [String: Any] = ["AllSpacesAndDisplays": group, "SystemDefault": group,
                                       "Spaces": space ? ["other": group] : [:],
                                       "Displays": display ? ["monitor": group] : [:]]
            let bytes = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
            return DesktopWallpaper.defaultForAllScreens(in: bytes)
        }
        XCTAssertTrue(try known())
        XCTAssertFalse(try known(display: true))
        XCTAssertFalse(try known(space: true))
        XCTAssertFalse(try known(provider: "image"))
        XCTAssertFalse(try known(type: "unknown"))
        XCTAssertFalse(try known(hasFiles: true))
        XCTAssertFalse(DesktopWallpaper.defaultForAllScreens(in: Data([1, 2, 3])))
    }

    @MainActor func testEveryCaptureUsesNewWallpaperAndAvoidsFallbackWhenLive() async throws {
        let blue = try sample(0x3366CC), red = try sample(0xCC5533)
        var rendered = blue
        func read() async -> ShotBackground? {
            await DesktopWallpaper.resolve(snapshot: { rendered }, file: {
                XCTFail("A valid frame must not access desktop files")
                return nil
            }, isDefault: { XCTFail("Do not inspect fallback settings"); return false })
        }
        let first = await read()
        rendered = red
        let second = await read()
        XCTAssertEqual(first?.style, .wallpaper)
        XCTAssertTrue(first?.imagePixels === blue)
        XCTAssertTrue(second?.imagePixels === red)
        XCTAssertTrue(first?.imagePixels === blue, "A completed capture keeps its original frame")
    }

    @MainActor func testSwitchingFilesAndRemovingCurrentFileCannotReusePreviousPicture() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a.png"), b = dir.appendingPathComponent("b.png")
        try XCTUnwrap(StillFormat.pngData(try sample(0x7777FF), dpi: nil)).write(to: a)
        try XCTUnwrap(StillFormat.pngData(try sample(0xCC7733), dpi: nil)).write(to: b)
        var file: URL? = a
        func current() async -> ShotBackground? {
            await DesktopWallpaper.resolve(snapshot: { nil }, file: { file }, isDefault: { false })
        }
        let first = await current()
        XCTAssertTrue(first?.hasImage == true)
        file = b
        let next = await current()
        XCTAssertTrue(next?.hasImage == true)
        XCTAssertFalse(next?.imagePixels === first?.imagePixels)
        try FileManager.default.removeItem(at: b)
        let unavailable = await current()
        XCTAssertNil(unavailable)
        try FileManager.default.createSymbolicLink(at: b, withDestinationURL: a)
        let linked = await current()
        XCTAssertNil(linked, "User links must remain subject to normal local import rules")
        file = URL(string: "https://example.invalid/wallpaper.jpg")
        let remote = await current()
        XCTAssertNil(remote)
        file = nil
        let unknown = await current()
        XCTAssertNil(unknown)
    }

    @MainActor func testRefreshHonorsLatestStyleAndKeepsAdjustments() async throws {
        let loader = EditorWallpaper()
        let before = try sample(0x114455), after = try sample(0x77CC11)
        var value = ShotBackground.wallpaper(before)
        value.padding = 64
        value.blur = 17
        value.shadow = 12
        value.cornerRadius = 8
        value.alignment = 3
        value.ratio = 16 / 9
        let selection = Binding(get: { value }, set: { value = $0 })
        await loader.refresh(selection) { .wallpaper(after) }.value
        XCTAssertTrue(value.imagePixels === after)
        XCTAssertEqual(value.padding, 64)
        XCTAssertEqual(value.blur, 17)
        XCTAssertEqual(value.shadow, 12)
        XCTAssertEqual(value.cornerRadius, 8)
        XCTAssertEqual(value.alignment, 3)
        XCTAssertEqual(value.ratio, 16 / 9)
        let previous = value
        await loader.refresh(selection) { nil }.value
        XCTAssertTrue(loader.unavailable)
        XCTAssertEqual(value, previous)
        await loader.refresh(selection) {
            value = ShotBackground(style: .gradient(4))
            return .wallpaper(before)
        }.value
        XCTAssertEqual(value.style, .gradient(4))
        XCTAssertFalse(loader.unavailable)
    }

    @MainActor func testDelayedFrameAfterCancellationCannotReplaceNewSelection() async throws {
        let loader = EditorWallpaper()
        let old = try sample(0x901010), new = try sample(0x102090)
        var value = ShotBackground.none
        let binding = Binding(get: { value }, set: { value = $0 })
        let first = loader.refresh(binding) {
            try? await Task.sleep(for: .milliseconds(80))
            return .wallpaper(old)
        }
        await Task.yield()
        await loader.refresh(binding) { .wallpaper(new) }.value
        await first.value
        XCTAssertTrue(value.imagePixels === new)
        XCTAssertFalse(loader.loading)
        let duplicate = try sample(0x102090)
        await loader.refresh(binding, automatic: true) { .wallpaper(duplicate) }.value
        XCTAssertTrue(value.imagePixels === new, "A repeated focus event should not dirty the document")
        await loader.refresh(binding, automatic: true) { .wallpaper(old) }.value
        XCTAssertTrue(value.imagePixels === old)
    }
}

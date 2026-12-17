import AppKit
import XCTest
@testable import KitPetch

/// Synthetic metadata and bitmaps only. No permission requests, shared
/// content enumeration, user wallpaper reads or screen capture in tests.
final class WallpaperWindowTests: XCTestCase {
    private let second = CGRect(x: -1920, y: -360, width: 1920, height: 1080)
    private let level = Int(CGWindowLevelForKey(.desktopWindow))

    private func candidate(_ id: CGWindowID, _ bundle: String = "com.apple.wallpaper.agent") -> WallpaperWindow.Candidate {
        .init(id: id, frame: second, layer: level, onScreen: true, bundleID: bundle,
              bundlePath: "/System/Library/CoreServices/WallpaperAgent.app")
    }

    func testOnlyTheRequestedDisplayAndAnUnambiguousWallpaperMatch() {
        let current = candidate(7)
        var other = candidate(8)
        other.frame = CGRect(origin: .zero, size: second.size)
        var inactive = candidate(9)
        inactive.onScreen = false
        var overlap = candidate(10)
        overlap.frame = second.offsetBy(dx: 1, dy: 0)
        XCTAssertEqual(WallpaperWindow.select([inactive, other, current, overlap], display: second), 7)
        XCTAssertEqual(WallpaperWindow.select([current, other], display: other.frame), 8)
        XCTAssertNil(WallpaperWindow.select([other, inactive, overlap, candidate(0)], display: second))
        XCTAssertNil(WallpaperWindow.select([current, candidate(11)], display: second))
        XCTAssertNil(WallpaperWindow.select([current], display: .null))
        XCTAssertNil(WallpaperWindow.select([], display: second))
    }

    func testFinderIconsNormalWindowsAndNonSystemProcessesAreNeverCaptured() {
        for name in ["com.apple.finder", "com.apple.systemuiserver", "com.apple.controlcenter",
                     "com.apple.wallpaper.agent.fake", "com.example.Wallpaper", ""] {
            XCTAssertNil(WallpaperWindow.select([candidate(1, name)], display: second))
        }
        for layer in [level - 1, Int(CGWindowLevelForKey(.desktopIconWindow)), 0, Int(CGWindowLevelForKey(.dockWindow))] {
            var item = candidate(2)
            item.layer = layer
            XCTAssertNil(WallpaperWindow.select([item], display: second))
        }
        for path in ["/Applications/Wallpaper.app", "/System/LibraryBackup/Wallpaper.app",
                     "/System/Library/../../tmp/Wallpaper.app", ""] {
            var item = candidate(3)
            item.bundlePath = path
            XCTAssertNil(WallpaperWindow.select([item], display: second))
        }
        var old = candidate(4, "com.apple.dock")
        old.bundlePath = "/System/Library/CoreServices/Dock.app"
        XCTAssertEqual(WallpaperWindow.select([old], display: second), 4)
        old.layer += 1
        XCTAssertNil(WallpaperWindow.select([old], display: second))
        var aerial = candidate(5, "com.apple.wallpaper.extension.aerials")
        aerial.bundlePath = "/System/Library/ExtensionKit/Extensions/WallpaperAerialsExtension.appex"
        XCTAssertEqual(WallpaperWindow.select([aerial], display: second), 5)
    }

    func testWallpaperSizeKeepsNativePixelsAndRejectsOversizedAllocation() {
        XCTAssertEqual(WallpaperWindow.pixels(frame: second, filter: 1, backing: 2),
                       CGSize(width: 3840, height: 2160))
        XCTAssertEqual(WallpaperWindow.pixels(frame: second, filter: 2, backing: 1),
                       CGSize(width: 3840, height: 2160))
        XCTAssertEqual(WallpaperWindow.pixels(frame: second, filter: .nan, backing: 1), second.size)
        XCTAssertNil(WallpaperWindow.pixels(frame: second, filter: 8, backing: 2))
        XCTAssertNil(WallpaperWindow.pixels(frame: .zero, filter: 1, backing: 1))
    }

    func testTransparencyOrEmptyBlackSurfaceFallsBackWhileRenderedContentSurvives() throws {
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 64, height: 36, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let area = CGRect(x: 0, y: 0, width: 64, height: 36)
        func hasContent() throws -> Bool { WallpaperWindow.hasVisibleContent(try XCTUnwrap(bitmap.makeImage())) }
        bitmap.clear(area)
        XCTAssertFalse(try hasContent())
        bitmap.setFillColor(CGColor(gray: 0, alpha: 1))
        bitmap.fill(area)
        XCTAssertFalse(try hasContent())
        bitmap.setFillColor(CGColor(srgbRed: 0.1, green: 0.4, blue: 0.95, alpha: 1))
        bitmap.fill(CGRect(x: 0, y: 0, width: 32, height: 36))
        XCTAssertTrue(try hasContent())
        bitmap.clear(CGRect(x: 4, y: 4, width: 25, height: 20))
        XCTAssertFalse(try hasContent())
        bitmap.setFillColor(CGColor(gray: 1, alpha: 1))
        bitmap.fill(area)
        XCTAssertTrue(try hasContent())
    }
}

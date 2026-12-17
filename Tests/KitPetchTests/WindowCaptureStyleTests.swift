import AppKit
import XCTest
@testable import KitPetch

final class WindowCaptureStyleTests: XCTestCase {
    func testPreviousPreferencesAndNewModesRoundTripWithoutTouchingPrivacyOptions() throws {
        var prefs = Preferences()
        prefs.history = false
        prefs.autoCopy = false
        prefs.excluded.insert("com.example.Private")
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        let previous = try encoder.encode(prefs)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: previous) as? [String: Any])
        XCTAssertNil(json["storedWindowCaptureStyle"])
        let restored = try decoder.decode(Preferences.self, from: previous)
        XCTAssertEqual(restored.windowCaptureStyle.mode, .wallpaper)
        XCTAssertEqual(restored, prefs)
        for mode in WindowCaptureStyle.Mode.allCases {
            prefs.windowCaptureStyle = WindowCaptureStyle(mode: mode, padding: 92, shadow: 0, gradient: 3,
                                                          imagePath: mode == .custom ? "/examples/backdrop.png" : nil)
            XCTAssertEqual(try decoder.decode(Preferences.self, from: encoder.encode(prefs)), prefs)
        }
        json["storedWindowCaptureStyle"] = ["mode": "futureMode", "padding": -1, "shadow": 999,
                                             "gradient": 500, "imagePath": "/examples/other.png"]
        let future = try decoder.decode(Preferences.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(future.windowCaptureStyle, .transparent)
        XCTAssertFalse(future.history)
        XCTAssertFalse(future.autoCopy)
        XCTAssertTrue(future.excluded.contains("com.example.Private"))
    }

    func testShiftOnlyBypassesCurrentWindowAndUnrelatedModesNeverReadBackgrounds() {
        var reads = 0
        func desktop() -> ShotBackground { reads += 1; return .wallpaper }
        func load(_ url: URL) -> ShotBackground? { reads += 1; return nil }
        for mode in WindowCaptureStyle.Mode.allCases {
            let style = WindowCaptureStyle(mode: mode, imagePath: "/examples/input.png")
            for capture in [CaptureMode.area, .screen, .screenText] {
                XCTAssertNil(style.background(for: capture, modifiers: [], desktop: desktop, load: load))
            }
            XCTAssertNil(style.background(for: .window, modifiers: [.shift, .option], desktop: desktop, load: load))
        }
        XCTAssertNil(WindowCaptureStyle.transparent.background(for: .window, modifiers: [], desktop: desktop))
        XCTAssertEqual(reads, 0)
        let next = WindowCaptureStyle().background(for: .window, modifiers: [.option], desktop: desktop)
        XCTAssertEqual(next?.style, .wallpaper)
        XCTAssertEqual(reads, 1)
    }

    @MainActor func testCustomImageUnavailableUsesGradientWithoutReadingWallpaper() throws {
        let style = WindowCaptureStyle(mode: .custom, padding: 48, shadow: 0, imagePath: "/examples/selected.png")
        let result = try XCTUnwrap(style.background(for: .window, modifiers: [], desktop: {
            XCTFail("Custom backgrounds must not fall back to another personal photo")
            return .wallpaper
        }, load: { url in
            XCTAssertEqual(url.path, style.imagePath)
            return nil
        }))
        XCTAssertEqual(result.style, .gradient(0))
        XCTAssertEqual(result.padding, 48)
        XCTAssertEqual(result.shadow, 0)
        XCTAssertEqual(result.cornerRadius, 0)
    }

    @MainActor func testWindowCaptureKeepsOriginalRetinaPixelsForEditorAndAddsOutputMargin() throws {
        let style = WindowCaptureStyle(mode: .gradient, padding: 13, shadow: 7, gradient: 2)
        let recipe = try XCTUnwrap(style.background(for: .window, modifiers: [], desktop: {
            XCTFail("A gradient does not need a wallpaper")
            return .wallpaper
        }))
        XCTAssertEqual(recipe.style, .gradient(2))
        XCTAssertEqual(recipe.shadow, 7)
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 105, height: 71, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 105, height: 71))
        let raw = StillFormat.image(try XCTUnwrap(ctx.makeImage()), logicalSize: CGSize(width: 52.5, height: 35.5))
        let window = WindowComposition(original: raw, background: recipe)
        let output = try XCTUnwrap(window.background.applying(to: raw))
        XCTAssertTrue(window.original === raw)
        XCTAssertEqual(StillFormat.pixels(of: window.original)?.width, 105)
        XCTAssertEqual(StillFormat.pixels(of: output)?.width, 157)
        XCTAssertEqual(StillFormat.pixels(of: output)?.height, 123)
        XCTAssertEqual(output.size, CGSize(width: 78.5, height: 61.5))
    }

    func testWindowCapturePreferencesAreSearchable() {
        for term in ["窗口截图", "窗口背景", "桌面壁纸", "透明背景", "自选图片", "渐变", "阴影", "留白"] {
            XCTAssertTrue(SettingsSection.results(for: term).contains(.screenshot), term)
        }
    }
}

import AppKit
import ScreenCaptureKit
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

    @MainActor func testSystemWindowShadowFollowsNativeCorners() async throws {
        _ = NSApplication.shared
        guard #available(macOS 14.4, *), let screen = NSScreen.main else {
            throw XCTSkip("Requires a desktop and current-process capture")
        }
        // Only this test window, with the normal macOS title bar and corners.
        let rect = CGRect(x: screen.visibleFrame.midX - 160, y: screen.visibleFrame.midY - 90,
                          width: 320, height: 180)
        let window = NSWindow(contentRect: rect, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.title = "KitPetch"
        window.backgroundColor = .white
        window.orderFrontRegardless()
        window.display()
        try await Task.sleep(for: .milliseconds(180))
        let own = try await SCShareableContent.currentProcess
        let target = try XCTUnwrap(own.windows.first { $0.windowID == window.windowNumber })
        let filter = SCContentFilter(desktopIndependentWindow: target)
        let config = SCStreamConfiguration()
        config.ignoreShadowsSingleWindow = true
        config.shouldBeOpaque = false
        config.backgroundColor = CGColor.clear
        let scale = CGFloat(filter.pointPixelScale)
        let grid = StillCaptureGrid(size: filter.contentRect.size, area: nil, scale: scale)
        grid.configure(config, wideGamut: screen.canRepresent(.p3))
        let shot = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let raw = StillFormat.image(try XCTUnwrap(grid.extract(shot)), logicalSize: filter.contentRect.size)
        var style = try XCTUnwrap(WindowCaptureStyle(mode: .gradient).background(
            for: .window, modifiers: [], desktop: { .wallpaper }))
        let input = NSBitmapImageRep(cgImage: shot)
        let shaded = try XCTUnwrap(StillFormat.pixels(of: XCTUnwrap(style.applying(to: raw))))
        let offset = (shaded.width - shot.width) / 2
        let output = NSBitmapImageRep(cgImage: shaded)
        style.shadow = 0
        let plain = NSBitmapImageRep(cgImage: try XCTUnwrap(StillFormat.pixels(of: XCTUnwrap(style.applying(to: raw)))))
        var rounded = 0
        for x in [0, shot.width - 1] {
            for y in [0, shot.height - 1] {
                guard try XCTUnwrap(input.colorAt(x: x, y: y)).alphaComponent == 0 else { continue }
                rounded += 1
                let a = try XCTUnwrap(output.colorAt(x: x + offset, y: y + offset)?.usingColorSpace(.sRGB))
                let b = try XCTUnwrap(plain.colorAt(x: x + offset, y: y + offset)?.usingColorSpace(.sRGB))
                XCTAssertLessThan(a.blueComponent, b.blueComponent - 0.005)
            }
        }
        try XCTSkipUnless(rounded > 0, "System window has no transparent corners")
        print("Native window", shot.width, shot.height, "scale", scale, "rounded corners", rounded)
        if let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] {
            let folder = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try XCTUnwrap(StillFormat.pngData(shaded, dpi: nil)).write(to: folder.appendingPathComponent("WindowShadow.png"))
        }
    }

    func testWindowCapturePreferencesAreSearchable() {
        for term in ["窗口截图", "窗口背景", "桌面壁纸", "透明背景", "自选图片", "渐变", "阴影", "留白"] {
            XCTAssertTrue(SettingsSection.results(for: term).contains(.screenshot), term)
        }
    }
}

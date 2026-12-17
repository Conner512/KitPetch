import AppKit
import ScreenCaptureKit

/// The actual rendered wallpaper follows Spaces, slideshows and time of day.
/// Always capture one positively identified system window. A display filter,
/// even with a list of excluded windows, could expose desktop icons or apps.
enum WallpaperWindow {
    struct Candidate {
        var id: CGWindowID
        var frame: CGRect
        var layer: Int
        var onScreen: Bool
        var bundleID: String
        var bundlePath: String
    }

    private static let desktop = Int(CGWindowLevelForKey(.desktopWindow))
    private static let icons = Int(CGWindowLevelForKey(.desktopIconWindow))

    static func select(_ candidates: [Candidate], display: CGRect) -> CGWindowID? {
        guard !display.isEmpty, !display.isInfinite, display.minX.isFinite, display.minY.isFinite else { return nil }
        var match: CGWindowID?
        for window in candidates {
            guard window.id != 0, window.onScreen, window.frame == display,
                  window.layer >= desktop, window.layer < icons,
                  (window.bundlePath as NSString).standardizingPath.hasPrefix("/System/Library/") else { continue }
            switch window.bundleID {
            case "com.apple.dock":
                // On older systems Dock owns the background, but never
                // accept its tracking or overlay windows on higher layers.
                guard window.layer == desktop else { continue }
            case "com.apple.wallpaper.agent", "com.apple.NeptuneOneExtension": break
            default:
                guard window.bundleID.hasPrefix("com.apple.wallpaper.extension.") else { continue }
            }
            // Two desktops can be visible during a Space transition.
            guard match == nil else { return nil }
            match = window.id
        }
        return match
    }

    static func pixels(frame: CGRect, filter: CGFloat, backing: CGFloat) -> CGSize? {
        let factor = CaptureRaster.scale(filter: filter, backing: backing)
        let width = (frame.width * factor).rounded()
        let height = (frame.height * factor).rounded()
        guard (1...32_768).contains(width), (1...32_768).contains(height),
              width * height <= 48_000_000 else { return nil }
        return CGSize(width: width, height: height)
    }

    /// A protected or unloaded surface can return a valid CGImage filled
    /// with black or transparent pixels. Only inspect a small RGBA sample.
    static func hasVisibleContent(_ image: CGImage) -> Bool {
        let side = 16
        guard let sample = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                     bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue |
                                         CGBitmapInfo.byteOrder32Big.rawValue),
              let bytes = sample.data?.assumingMemoryBound(to: UInt8.self) else { return false }
        defer { withExtendedLifetime(sample) {} }
        sample.interpolationQuality = .high
        sample.setBlendMode(.copy)
        sample.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        var visible = false
        for i in stride(from: 0, to: side * side * 4, by: 4) {
            guard bytes[i + 3] >= 250 else { return false }
            if max(bytes[i], bytes[i + 1], bytes[i + 2]) > 2 { visible = true }
        }
        return visible
    }

    @MainActor
    static func snapshot(displayID: CGDirectDisplayID, wideGamut: Bool) async -> CGImage? {
        guard displayID != kCGNullDirectDisplay, !Task.isCancelled, CGPreflightScreenCaptureAccess(),
              let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              !Task.isCancelled, let display = content.displays.first(where: { $0.displayID == displayID }) else { return nil }

        // Use SCDisplay.frame and SCWindow.frame in the same Quartz coordinate
        // system, including monitors left of or above the main screen.
        let candidates = content.windows.compactMap { window -> Candidate? in
            guard window.isOnScreen, window.frame == display.frame,
                  window.windowLayer >= desktop, window.windowLayer < icons,
                  let owner = window.owningApplication, owner.processID > 0,
                  let running = NSRunningApplication(processIdentifier: owner.processID), !running.isTerminated,
                  running.bundleIdentifier == owner.bundleIdentifier,
                  let url = running.bundleURL, url.isFileURL else { return nil }
            return Candidate(id: window.windowID, frame: window.frame, layer: window.windowLayer,
                             onScreen: window.isOnScreen, bundleID: owner.bundleIdentifier, bundlePath: url.path)
        }
        guard let id = select(candidates, display: display.frame),
              let window = content.windows.first(where: { $0.windowID == id }) else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        }
        guard let size = pixels(frame: display.frame, filter: CGFloat(filter.pointPixelScale),
                                backing: screen?.backingScaleFactor ?? 1) else { return nil }
        let config = SCStreamConfiguration()
        CaptureRaster.configure(config, pixels: size, source: nil, wideGamut: wideGamut, cursor: false)
        config.ignoreShadowsSingleWindow = true
        config.shouldBeOpaque = false
        config.backgroundColor = .clear
        config.scalesToFit = false
        if #available(macOS 14.2, *) { config.includeChildWindows = false }
        guard !Task.isCancelled,
              let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
              !Task.isCancelled, image.width == Int(size.width), image.height == Int(size.height),
              hasVisibleContent(image) else { return nil }
        return image
    }
}

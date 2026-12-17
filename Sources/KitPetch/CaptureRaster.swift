import AppKit
import ScreenCaptureKit

/// Coordinates passed to ScreenCaptureKit are in points. Output sizes and
/// crops are always in pixels, including on a display with scaled resolution.
enum CaptureRaster {
    static func scale(filter: CGFloat, backing: CGFloat) -> CGFloat {
        // A display filter may still report a nominal scale on the first
        // request. Don't lose half the backing pixels on a Retina display.
        let screen = backing.isFinite && backing >= 1 ? backing : 1
        return filter.isFinite && filter >= 1 ? max(filter, screen) : screen
    }

    static func configure(_ config: SCStreamConfiguration, pixels: CGSize,
                          source: CGRect?, wideGamut: Bool, cursor: Bool) {
        config.captureResolution = .best
        config.width = Int(pixels.width)
        config.height = Int(pixels.height)
        if let source { config.sourceRect = source }
        config.showsCursor = cursor
        config.pixelFormat = kCVPixelFormatType_32BGRA
        if #available(macOS 15, *) { config.captureDynamicRange = .SDR }
        // Convert at capture, never relabel pixels in the display's device
        // profile. Keep wide-gamut stills in a portable, named RGB space.
        config.colorSpaceName = wideGamut ? CGColorSpace.displayP3 : CGColorSpace.sRGB
    }
}

/// Capture at whole point boundaries and then cut the exact pixels, without
/// stretching the surface to a fractional source rect. On a 2× screen the
/// temporary margin is at most one pixel on each side and never gets exported.
struct StillCaptureGrid {
    let source: CGRect?
    let buffer: CGSize
    let crop: CGRect

    init(size: CGSize, area: CGRect?, scale: CGFloat) {
        source = area?.integral
        buffer = CaptureGeometry.pixels(source?.size ?? size, scale: scale)
        let x = ((area?.minX ?? 0) - (source?.minX ?? 0)) * scale
        let y = ((area?.minY ?? 0) - (source?.minY ?? 0)) * scale
        crop = CGRect(origin: CGPoint(x: x.rounded(), y: y.rounded()),
                      size: CaptureGeometry.pixels(area?.size ?? size, scale: scale))
    }

    func configure(_ config: SCStreamConfiguration, wideGamut: Bool) {
        CaptureRaster.configure(config, pixels: buffer, source: source, wideGamut: wideGamut, cursor: false)
        config.scalesToFit = false
    }

    func extract(_ image: CGImage) -> CGImage? {
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard bounds.size == buffer, bounds.contains(crop) else { return nil }
        return bounds == crop ? image : image.cropping(to: crop)
    }
}

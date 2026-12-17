import AppKit
import XCTest
@testable import KitPetch

/// One 2× proof made from the actual iconset and the two menu-bar templates.
/// Coordinates are logical points, with AppKit's origin at the bottom left.
final class BrandProofTests: XCTestCase {
    @MainActor func testRenderBrandProof() async throws {
        guard let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"], !path.isEmpty else {
            throw XCTSkip("Set KITPETCH_LAYOUT_DIR to export the icon proof.")
        }
        let output = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let iconset = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/KitPetch.iconset", isDirectory: true)
        func icon(_ name: String) throws -> NSImage {
            try XCTUnwrap(NSImage(contentsOf: iconset.appendingPathComponent(name)), name)
        }

        _ = NSApplication.shared
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 1800, pixelsHigh: 900, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let graphics = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = graphics
        let cg = graphics.cgContext
        cg.scaleBy(x: 2, y: 2)
        cg.interpolationQuality = .high

        func color(_ rgb: Int) -> NSColor {
            NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                    blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }
        let ink = color(0x182038), secondary = color(0x5C6379)
        func label(_ title: String, _ x: CGFloat, _ y: CGFloat, size: CGFloat,
                   weight: NSFont.Weight, tint: NSColor, centered: Bool = false) {
            let text = NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: tint
            ])
            let bounds = text.size()
            text.draw(at: CGPoint(x: centered ? (x - bounds.width / 2).rounded() : x,
                                  y: (y - bounds.height / 2).rounded()))
        }
        func light(_ rgb: Int, _ x: CGFloat, _ y: CGFloat, _ radius: CGFloat) throws {
            let tint = color(rgb)
            let glow = try XCTUnwrap(NSGradient(starting: tint, ending: tint.withAlphaComponent(0)))
            let center = CGPoint(x: x, y: y)
            glow.draw(fromCenter: center, radius: 0, toCenter: center, radius: radius, options: [])
        }
        cg.setFillColor(color(0xF8F9FC).cgColor)
        cg.fill(CGRect(x: 0, y: 0, width: 900, height: 450))
        try light(0xD3E7FF, 48, 420, 460)
        try light(0xE6E1FF, 286, 22, 340)
        try light(0xFFFAF5, 850, 435, 480)
        cg.setFillColor(ink.withAlphaComponent(0.12).cgColor)
        cg.fill(CGRect(x: 426, y: 50, width: 0.5, height: 350))
        cg.fill(CGRect(x: 470, y: 232, width: 382, height: 0.5))

        try icon("icon_512x512@2x.png").draw(in: CGRect(x: 48, y: 86, width: 330, height: 330))
        label("KitPetch", 213, 70, size: 30, weight: .semibold, tint: ink, centered: true)

        label("应用图标", 470, 385, size: 18, weight: .semibold, tint: ink)
        // The 64 pt slot uses the 128 px representation, as on a Retina display.
        for (x, side, asset) in [(533, 64, "icon_128x128.png"),
                                 (661, 32, "icon_32x32@2x.png"),
                                 (789, 16, "icon_16x16@2x.png")] {
            let frame = CGRect(x: x - side / 2, y: 319 - side / 2, width: side, height: side)
            try icon(asset).draw(in: frame)
            label("\(side) pt", CGFloat(x), 264, size: 13, weight: .medium, tint: secondary, centered: true)
        }

        label("菜单栏", 470, 191, size: 18, weight: .semibold, tint: ink)
        label("18 pt", 538, 191, size: 13, weight: .medium, tint: secondary)
        label("记录中", 661, 191, size: 13, weight: .medium, tint: secondary, centered: true)
        label("已暂停", 789, 191, size: 13, weight: .medium, tint: secondary, centered: true)
        let marks = [KitPetchBrand.statusIcon(paused: false), KitPetchBrand.statusIcon(paused: true)]
        for (title, midY, fill, glyph) in [("浅色", CGFloat(135), NSColor.white, color(0x16181D)),
                                          ("深色", CGFloat(74), color(0x252831), NSColor.white)] {
            let bar = NSBezierPath(roundedRect: CGRect(x: 470, y: midY - 24, width: 382, height: 48),
                                   xRadius: 13, yRadius: 13)
            fill.setFill()
            bar.fill()
            ink.withAlphaComponent(0.12).setStroke()
            bar.lineWidth = 0.5
            bar.stroke()
            label(title, 489, midY, size: 14, weight: .medium, tint: glyph.withAlphaComponent(0.8))
            for (x, mark) in zip([CGFloat(661), CGFloat(789)], marks) {
                let rect = CGRect(x: x - 9, y: midY - 9, width: 18, height: 18)
                // Composite against the template's alpha in an isolated layer.
                // Nothing modifies the NSImage or depends on the test host's appearance.
                cg.saveGState()
                cg.beginTransparencyLayer(in: rect, auxiliaryInfo: nil)
                mark.draw(in: rect)
                cg.setBlendMode(.sourceIn)
                cg.setFillColor(glyph.cgColor)
                cg.fill(rect)
                cg.endTransparencyLayer()
                cg.restoreGState()
            }
        }
        graphics.flushGraphics()
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: output.appendingPathComponent("IconProof.png"), options: .atomic)
    }
}

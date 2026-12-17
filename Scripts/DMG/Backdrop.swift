// Render only the background and arrow into the image. Finder owns both drag targets.
// The optional proof uses exactly the same dimensions and the packaged app icon.
import AppKit
import Foundation

let args = CommandLine.arguments
guard args.count == 8 || args.count == 9 else {
    fatalError("Expected staging root, width, height, left, right, y, iconSize and optional preview path")
}
let stage = URL(fileURLWithPath: args[1], isDirectory: true)
let metrics = args[2...7].map { CGFloat(Int($0)!) }
let width = metrics[0], height = metrics[1], left = metrics[2], right = metrics[3]
let centerY = height - metrics[4], iconSize = metrics[5]
// Finder anchors the art below its title bar, but WindowBounds includes that bar.
let titleHeight: CGFloat = 32
let bounds = NSRect(x: 0, y: 0, width: width, height: height)
func color(_ hex: Int) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: 1)
}

func label(_ text: String, x: CGFloat, y: CGFloat, size: CGFloat, weight: NSFont.Weight, ink: NSColor) {
    let string = NSAttributedString(string: text, attributes: [
        .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: ink
    ])
    string.draw(at: NSPoint(x: (x - string.size().width / 2).rounded(), y: (y - string.size().height / 2).rounded()))
}

func drawBackground(_ cg: CGContext) {
    color(0xF8FAFF).setFill()
    bounds.fill()
    for (x, y, radius, rgb) in [(CGFloat(0), height, CGFloat(350), 0xE0EEFA),
                                (width, CGFloat(0), CGFloat(344), 0xE4E9F8)] {
        let point = NSPoint(x: x, y: y)
        let c = color(rgb)
        NSGradient(starting: c, ending: c.withAlphaComponent(0))!.draw(
            fromCenter: point, radius: 0, toCenter: point, radius: radius, options: [])
    }
    let mid = (left + right) / 2
    cg.saveGState()
    cg.translateBy(x: mid, y: centerY)
    cg.setLineWidth(5.5)
    cg.setLineCap(.round)
    cg.setLineJoin(.round)
    cg.move(to: CGPoint(x: -45, y: 0))
    cg.addLine(to: CGPoint(x: 44, y: 0))
    cg.move(to: CGPoint(x: 22, y: 22))
    cg.addLine(to: CGPoint(x: 45, y: 0))
    cg.addLine(to: CGPoint(x: 22, y: -22))
    cg.replacePathWithStrokedPath()
    cg.clip(using: .winding)
    NSGradient(starting: color(0x8294AF), ending: color(0x506486))!.draw(
        from: .init(x: -49, y: 0), to: .init(x: 49, y: 0), options: [.drawsBeforeStartingLocation, .drawsAfterEndingLocation])
    cg.restoreGState()
}

func render(scale: Int, proof: Bool = false) -> NSBitmapImageRep {
    let h = height
    let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width) * scale,
        pixelsHigh: Int(h) * scale, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
        isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let context = NSGraphicsContext(bitmapImageRep: image)!
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = context
    let cg = context.cgContext
    cg.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
    cg.interpolationQuality = .high
    if proof {
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: width, height: h),
                     xRadius: 19, yRadius: 19).addClip()
        cg.translateBy(x: 0, y: -titleHeight)
    }
    cg.saveGState()
    cg.clip(to: bounds)
    drawBackground(cg)
    cg.restoreGState()
    if proof {
        color(0xFFFFFF).setFill()
        NSRect(x: 0, y: height, width: width, height: titleHeight).fill()
        for (n, rgb) in [0xFF5F57, 0xFFBD2E, 0x28C840].enumerated() {
            color(rgb).setFill()
            NSBezierPath(ovalIn: .init(x: 13 + CGFloat(n) * 21, y: height + 9, width: 13, height: 13)).fill()
        }
        let ink = color(0x232838)
        label(stage.lastPathComponent, x: 139, y: height + 16, size: 14, weight: .semibold, ink: ink)
        let app = NSImage(contentsOf: stage.appendingPathComponent("KitPetch.app/Contents/Resources/KitPetch.icns"))!
        let resources = "/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/"
        let folder = NSImage(contentsOfFile: resources + "ApplicationsFolderIcon.icns")
            ?? NSWorkspace.shared.icon(forFile: "/Applications")
        let badge = NSImage(contentsOfFile: resources + "AliasBadgeIcon.icns")
        for (name, x, icon) in [("KitPetch", left, app), ("Applications", right, folder)] {
            let rect = NSRect(x: x - iconSize / 2, y: centerY - iconSize / 2, width: iconSize, height: iconSize)
            icon.draw(in: rect)
            if x == right { badge?.draw(in: rect) }
            label(name, x: x, y: centerY - iconSize / 2 - 19, size: 14, weight: .medium, ink: ink)
        }
        cg.translateBy(x: 0, y: titleHeight)
        NSColor.black.withAlphaComponent(0.14).setStroke()
        NSBezierPath(roundedRect: NSRect(x: 0.5, y: 0.5, width: width - 1, height: h - 1),
                     xRadius: 18.5, yRadius: 18.5).stroke()
    }
    context.flushGraphics()
    image.size = NSSize(width: width, height: h)
    return image
}

let images = [render(scale: 1), render(scale: 2)]
let path = stage.appendingPathComponent(".background/Installer.tiff")
let tiff = NSBitmapImageRep.tiffRepresentationOfImageReps(in: images, using: .lzw, factor: 1)!
try tiff.write(to: path)
guard let decoded = NSImage(contentsOf: path), decoded.size == bounds.size,
      Set(decoded.representations.map(\.pixelsWide)) == [Int(width), 2 * Int(width)]
else { fatalError("Expected 1× and 2× representations of the Finder background") }
if args.count == 9 {
    let proof = render(scale: 2, proof: true)
    try proof.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: args[8]))
}

// Compile the capture-and-stack artwork to native icon scales.
import AppKit
import Foundation

let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
guard let logo = NSImage(contentsOfFile: "Resources/KitPetch.png") else { fatalError("Missing KitPetch artwork") }
let mark = NSRect(x: logo.size.width * 0.047, y: logo.size.height * 0.050,
                  width: logo.size.width * 0.896, height: logo.size.height * 0.888)
func render(side: Int, name: String) throws {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let context = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = context
    let cg = context.cgContext
    cg.scaleBy(x: CGFloat(side) / 1024, y: CGFloat(side) / 1024)
    cg.interpolationQuality = .high
    // Keep the original mark, with a clean, transparent macOS icon margin.
    // A vector mask at the final size keeps the edge smooth down to 16 pt.
    let tile = NSBezierPath(roundedRect: NSRect(x: 92, y: 92, width: 840, height: 840),
                            xRadius: 228, yRadius: 228)
    cg.saveGState()
    // Quartz shadow metrics use device space, independent of the CTM.
    if side >= 64 {
        let scale = CGFloat(side) / 1024
        cg.setShadow(offset: .init(width: 0, height: -10 * scale), blur: 22 * scale,
                     color: NSColor.black.withAlphaComponent(0.20).cgColor)
    }
    NSColor(srgbRed: 0.23, green: 0.25, blue: 0.78, alpha: 1).setFill()
    tile.fill()
    cg.restoreGState()
    tile.addClip()
    logo.draw(in: NSRect(x: 92, y: 92, width: 840, height: 840), from: mark,
              operation: .sourceOver, fraction: 1)
    context.flushGraphics()
    try rep.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent(name))
}
for side in [16,32,128,256,512] {
    try render(side: side, name: "icon_\(side)x\(side).png")
    try render(side: 2*side, name: "icon_\(side)x\(side)@2x.png")
}

// ICNS stores a tagged PNG per scale. Validate the result using the system reader.
func chunk(_ type: String, _ bytes: Data) -> Data {
    var length = UInt32(bytes.count + 8).bigEndian
    return Data(type.utf8) + Data(bytes: &length, count: 4) + bytes
}
let variants = [("icp4","16x16"), ("ic11","16x16@2x"), ("icp5","32x32"), ("ic12","32x32@2x"),
                ("ic07","128x128"), ("ic13","128x128@2x"), ("ic08","256x256"), ("ic14","256x256@2x"),
                ("ic09","512x512"), ("ic10","512x512@2x")]
var body = Data()
for (tag, suffix) in variants {
    let data = try Data(contentsOf: directory.appendingPathComponent("icon_\(suffix).png"))
    body.append(chunk(tag, data))
}
let icns = chunk("icns", body)
guard let image = NSImage(data: icns), image.representations.contains(where: { $0.pixelsWide == 1024 }) else {
    fatalError("Invalid ICNS")
}
try icns.write(to: URL(fileURLWithPath: CommandLine.arguments[2]), options: .atomic)

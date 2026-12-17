import AppKit

/// Synthetic, local-only samples. Both surfaces use a white page regardless
/// of the surrounding UI's appearance, as a captured image would.
@MainActor
enum DesignFixture {
    private static let ink = NSColor(srgbRed: 0.10, green: 0.11, blue: 0.13, alpha: 1)
    private static let grid = NSColor(srgbRed: 0.86, green: 0.88, blue: 0.91, alpha: 1)

    static func note() -> NSImage {
        page(width: 380, height: 200) {
            text("项目交付清单", x: 34, centerY: 164, size: 25, weight: .bold)
            for (index, item) in ["设备清单", "测试记录", "使用说明"].enumerated() {
                let y = 120 - 38 * CGFloat(index)
                text(item, x: 34, centerY: y, size: 17, weight: .medium)
                grid.setFill()
                NSRect(x: 34, y: y - 19, width: 312, height: 1).fill()
            }
        }
    }

    static func schedule(scale: Int = 2) -> NSImage {
        page(width: 324, height: 180, scale: scale) {
            text("本周安排", x: 22, centerY: 152, size: 23, weight: .bold)
            let box = NSRect(x: 16, y: 16, width: 292, height: 114)
            let frame = NSBezierPath(roundedRect: box, xRadius: 7, yRadius: 7)
            frame.addClip()
            NSColor(srgbRed: 0.965, green: 0.968, blue: 0.978, alpha: 1).setFill()
            NSRect(x: 16, y: 16, width: 89, height: 114).fill()
            grid.setFill()
            NSRect(x: 105, y: 16, width: 1, height: 114).fill()
            for (index, row) in [("周一", "准备资料"), ("周二", "联调验证"), ("周三", "整理记录")].enumerated() {
                let y = 111 - 38 * CGFloat(index)
                text(row.0, x: 29, centerY: y, size: 19, weight: .medium)
                text(row.1, x: 127, centerY: y, size: 19, weight: .regular)
                if index < 2 {
                    grid.setFill()
                    NSRect(x: 16, y: y - 19, width: 292, height: 1).fill()
                }
            }
            grid.setStroke()
            frame.lineWidth = 2
            frame.stroke()
        }
    }

    private static func text(_ value: String, x: CGFloat, centerY: CGFloat, size: CGFloat, weight: NSFont.Weight) {
        let label = NSAttributedString(string: value, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: weight),
            .foregroundColor: ink
        ])
        label.draw(at: NSPoint(x: x, y: centerY - label.size().height / 2))
    }

    private static func page(width: Int, height: Int, scale: Int = 2, draw: () -> Void) -> NSImage {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width * scale, height: height * scale,
                                     bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            preconditionFailure("Could not allocate a sample image")
        }
        let size = NSSize(width: width, height: height)
        context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        context.setFillColor(NSColor.white.cgColor)
        context.fill(NSRect(origin: .zero, size: size))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        draw()
        guard let image = context.makeImage() else { preconditionFailure("Could not render a sample image") }
        return NSImage(cgImage: image, size: size)
    }
}

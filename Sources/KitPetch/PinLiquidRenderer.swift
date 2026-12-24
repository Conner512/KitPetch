import AppKit
import QuartzCore

/// A strip's two end sections stay parallel. Use a projective transform to
/// map all four corners exactly, so adjacent strips share the same edge.
struct PinLiquidStrip {
    let origin: CGPoint
    let transform: CATransform3D

    init(lowerLeft a: CGPoint, lowerRight b: CGPoint, upperLeft c: CGPoint, upperRight d: CGPoint,
         horizontal: Bool, size: CGSize) {
        origin = a
        let kx = horizontal ? (c.y - a.y) / max(0.0001, d.y - b.y) : 1
        let ky = horizontal ? 1 : (b.x - a.x) / max(0.0001, d.x - c.x)
        var m = CATransform3DIdentity
        m.m11 = (b.x - a.x) * kx / size.width
        m.m12 = (b.y - a.y) * kx / size.width
        m.m14 = (kx - 1) / size.width
        m.m21 = (c.x - a.x) * ky / size.height
        m.m22 = (c.y - a.y) * ky / size.height
        m.m24 = (ky - 1) / size.height
        transform = m
    }
}

/// Core Animation shares one texture across the mesh. Only its vertices
/// change on display ticks, never the image or the bounds of the window.
@MainActor
final class PinLiquidRenderer {
    let layer = CALayer()
    private let horizontal: Bool
    private let origin: CGPoint
    private let strips: [CALayer]
    private var samples: [(CGPoint, CGPoint)] = []

    init(image: NSImage, frame: CGRect, viewport: CGRect, horizontal: Bool, backingScale: CGFloat) {
        self.horizontal = horizontal
        origin = viewport.origin
        let length = horizontal ? frame.width : frame.height
        let count = min(96, max(24, Int(ceil(length / 6))))
        let texture = Self.texture(image, size: frame.size, backingScale: backingScale)
        strips = (0..<count).map { index in
            let strip = CALayer()
            let step = 1 / CGFloat(count)
            let offset = CGFloat(index) * step
            let uv = horizontal ? CGRect(x: offset, y: 0, width: step, height: 1)
                                : CGRect(x: 0, y: offset, width: 1, height: step)
            strip.anchorPoint = .zero
            strip.bounds = CGRect(x: 0, y: 0, width: frame.width * uv.width, height: frame.height * uv.height)
            strip.contents = texture
            strip.contentsRect = uv
            strip.edgeAntialiasingMask = []
            strip.minificationFilter = .trilinear
            return strip
        }
        layer.frame = CGRect(origin: .zero, size: viewport.size)
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOffset = CGSize(width: 0, height: -4)
        layer.shadowRadius = 9
        strips.forEach(layer.addSublayer)
        samples.reserveCapacity(count + 1)
    }

    private static func texture(_ image: NSImage, size: CGSize, backingScale: CGFloat) -> CGImage? {
        // Flatten just the visible picture at display resolution. In particular,
        // keep the padding of very narrow or very wide pins during handoff.
        let scale = min(backingScale, 2560 / max(size.width, size.height, 1))
        let width = max(1, Int(ceil(size.width * scale)))
        let height = max(1, Int(ceil(size.height * scale)))
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap)
        else { return image.cgImage(forProposedRect: nil, context: nil, hints: nil) }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        context.cgContext.scaleBy(x: CGFloat(width) / size.width, y: CGFloat(height) / size.height)
        let bounds = CGRect(origin: .zero, size: size)
        let shape = NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10)
        shape.addClip()
        NSColor(KP.canvas).setFill()
        bounds.fill()
        let fit = min(size.width / max(image.size.width, 1), size.height / max(image.size.height, 1))
        let w = image.size.width * fit, h = image.size.height * fit
        context.imageInterpolation = .high
        image.draw(in: CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h))
        NSColor(KP.line).setStroke()
        shape.lineWidth = 2
        shape.stroke()
        return bitmap.cgImage
    }

    func display(_ sample: PinLiquidMotion.Sample) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        layer.opacity = Float(sample.opacity)
        guard sample.opacity > 0 else { return }
        func point(_ u: CGFloat, _ v: CGFloat) -> CGPoint {
            let p = sample.point(horizontal ? CGPoint(x: u, y: v) : CGPoint(x: v, y: u))
            return CGPoint(x: p.x - origin.x, y: p.y - origin.y)
        }
        samples.removeAll(keepingCapacity: true)
        for index in 0...strips.count {
            let t = CGFloat(index) / CGFloat(strips.count)
            samples.append((point(t, 0), point(t, 1)))
        }
        let outline = CGMutablePath()
        outline.move(to: samples[0].0)
        for (index, strip) in strips.enumerated() {
            let (a, b) = samples[index]
            let (c, d) = samples[index + 1]
            let mapping = PinLiquidStrip(lowerLeft: a, lowerRight: horizontal ? c : b,
                                         upperLeft: horizontal ? b : c, upperRight: d,
                                         horizontal: horizontal, size: strip.bounds.size)
            strip.position = mapping.origin
            strip.transform = mapping.transform
            outline.addLine(to: c)
        }
        for (_, point) in samples.reversed() { outline.addLine(to: point) }
        outline.closeSubpath()
        layer.shadowPath = outline
        layer.shadowOpacity = 0.21 * Float(1 - sample.progress)
    }
}

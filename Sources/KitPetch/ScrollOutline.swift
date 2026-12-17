import AppKit

/// Shared by the picker and the click-through edges for scrolling, GIF and video.
enum ScrollOutline {
    static let margin: CGFloat = 2
    static let veil = NSColor.black.withAlphaComponent(0.40)

    /// The picker must keep receiving mouse events even in the clear center.
    /// This hit surface is removed entirely before pixels are acquired.
    static func drawSelection(_ selection: CGRect?, in bounds: CGRect, dirty: CGRect, scale: CGFloat) {
        NSColor.clear.setFill()
        dirty.fill(using: .copy)
        veil.setFill()
        for strip in outside(selection ?? .null, in: bounds) { strip.fill() }
        guard let selection, !selection.isEmpty else { return }
        NSColor(white: 0.5, alpha: 0.01).setFill()
        selection.fill()
        if let context = NSGraphicsContext.current?.cgContext {
            draw(around: guide(around: selection, on: bounds), scale: scale, in: context)
        }
    }

    /// Disjoint strips keep the entire selection free of mask windows. On
    /// other displays the same selection produces one full-display strip.
    static func outside(_ selection: CGRect, in bounds: CGRect) -> [CGRect] {
        guard !bounds.isEmpty else { return [] }
        let area = bounds.intersection(selection)
        guard !area.isEmpty else { return [bounds] }
        return [
            CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: area.minY - bounds.minY),
            CGRect(x: bounds.minX, y: area.maxY, width: bounds.width, height: bounds.maxY - area.maxY),
            CGRect(x: bounds.minX, y: area.minY, width: area.minX - bounds.minX, height: area.height),
            CGRect(x: area.maxX, y: area.minY, width: bounds.maxX - area.maxX, height: area.height)
        ].filter { !$0.isEmpty }
    }

    // Keep the guide on this display, including when selecting the entire screen.
    // Only the drawing moves inward at a screen edge. Never change the capture rect.
    static func guide(around selection: CGRect, on screen: CGRect) -> CGRect {
        selection.intersection(screen.insetBy(dx: margin, dy: margin))
    }

    static func draw(around guide: CGRect, scale: CGFloat, in context: CGContext) {
        guard !guide.isEmpty else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.addRect(guide.insetBy(dx: -margin, dy: -margin))
        context.addRect(guide)
        context.clip(using: .evenOdd)

        // Adjacent light and dark hairlines stay readable on photos, text and
        // translucent sidebars without a solid band of accent color.
        let pixel = 1 / max(1, scale)
        let radius: CGFloat = 2.5
        let center = guide.insetBy(dx: -1, dy: -1)
        for (offset, gray, alpha): (CGFloat, CGFloat, CGFloat) in [(-pixel / 2, 0, 0.44), (pixel / 2, 1, 0.88)] {
            let line = CGPath(roundedRect: center.insetBy(dx: offset, dy: offset),
                              cornerWidth: radius - offset, cornerHeight: radius - offset, transform: nil)
            context.addPath(line)
            context.setStrokeColor(gray: gray, alpha: alpha)
            context.setLineWidth(pixel)
            context.strokePath()
        }

        // Short rounded brackets mark the actual corners without adding handles
        // that would suggest the selection can be resized during capture.
        let arm = min(16, min(guide.width, guide.height) / 3)
        guard arm > radius else { return }
        let corners = CGMutablePath()
        for x in [center.minX, center.maxX] {
            for y in [center.minY, center.maxY] {
                let end = CGPoint(x: x, y: y + (y == center.minY ? arm : -arm))
                corners.move(to: CGPoint(x: x + (x == center.minX ? arm : -arm), y: y))
                corners.addArc(tangent1End: CGPoint(x: x, y: y), tangent2End: end, radius: radius)
                corners.addLine(to: end)
            }
        }
        context.setLineCap(.round)
        context.addPath(corners)
        context.setStrokeColor(gray: 0, alpha: 0.72)
        context.setLineWidth(2)
        context.strokePath()
        context.addPath(corners)
        context.setStrokeColor(gray: 1, alpha: 1)
        context.setLineWidth(1)
        context.strokePath()
    }
}

final class ScrollEdgeView: NSView {
    private let guide: CGRect
    private let scale: CGFloat

    init(edge: CGRect, guide: CGRect, scale: CGFloat) {
        self.guide = guide.offsetBy(dx: -edge.minX, dy: -edge.minY)
        self.scale = scale
        super.init(frame: CGRect(origin: .zero, size: edge.size))
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: CGRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        ScrollOutline.draw(around: guide, scale: scale, in: context)
    }
}

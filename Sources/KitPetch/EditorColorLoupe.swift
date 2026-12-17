import AppKit

/// A sibling of the image surface, in page points. This keeps the magnified
/// grid constant through zooms and lets it extend into the margin of a tiny shot.
final class EditorColorLoupe: NSView {
    static let size = CGSize(width: 132, height: 158)
    private(set) var sample: EditorColorSample?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    static func position(near point: CGPoint, visible: CGRect) -> CGPoint {
        let area = visible.insetBy(dx: 6, dy: 6)
        let gap: CGFloat = 18
        let fitsRight = point.x + gap + size.width <= area.maxX
        let x = fitsRight ? point.x + gap : point.x - gap - size.width
        let y = point.y - size.height / 2
        return CGPoint(x: max(area.minX, min(x, area.maxX - size.width)).rounded(),
                       y: max(area.minY, min(y, area.maxY - size.height)).rounded())
    }

    func show(_ sample: EditorColorSample, on page: NSView, near point: CGPoint) {
        if superview !== page { page.addSubview(self) }
        frame = CGRect(origin: Self.position(near: point, visible: page.visibleRect), size: Self.size)
        self.sample = sample
        needsDisplay = true
    }

    func hide() {
        sample = nil
        removeFromSuperview()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let sample, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let body = CGPath(roundedRect: bounds.insetBy(dx: 4, dy: 4), cornerWidth: 16, cornerHeight: 16, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 4, color: NSColor.black.withAlphaComponent(0.24).cgColor)
        ctx.setFillColor(NSColor(white: 0.09, alpha: 0.96).cgColor)
        ctx.addPath(body)
        ctx.fillPath()
        ctx.restoreGState()
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.36).cgColor)
        ctx.addPath(body)
        ctx.strokePath()

        let side = EditorColorSampler.side
        let cell: CGFloat = 10
        let width = cell * CGFloat(side)
        let grid = CGRect(x: (bounds.width - width) / 2, y: bounds.maxY - width - 11, width: width, height: width)
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: grid, cornerWidth: 9, cornerHeight: 9, transform: nil))
        ctx.clip()
        // Transparent source pixels and areas beyond the screenshot have no
        // RGB to copy. Keep the checkerboard strictly behind the preview tile.
        ctx.setFillColor(CGColor(gray: 0.91, alpha: 1))
        ctx.fill(grid)
        ctx.setFillColor(CGColor(gray: 0.73, alpha: 1))
        for y in 0..<side {
            for x in 0..<side where (x + y).isMultiple(of: 2) {
                ctx.fill(CGRect(x: grid.minX + cell * CGFloat(x), y: grid.minY + cell * CGFloat(y),
                                width: cell, height: cell))
            }
        }
        ctx.interpolationQuality = .none
        ctx.draw(sample.tile, in: grid)
        ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.22))
        ctx.setLineWidth(0.7)
        for i in 1..<side {
            let offset = CGFloat(i) * cell
            ctx.move(to: CGPoint(x: grid.minX + offset, y: grid.minY))
            ctx.addLine(to: CGPoint(x: grid.minX + offset, y: grid.maxY))
            ctx.move(to: CGPoint(x: grid.minX, y: grid.minY + offset))
            ctx.addLine(to: CGPoint(x: grid.maxX, y: grid.minY + offset))
        }
        ctx.strokePath()
        let target = CGRect(x: grid.midX - cell / 2, y: grid.midY - cell / 2, width: cell, height: cell)
        ctx.setStrokeColor(NSColor.black.cgColor)
        ctx.stroke(target.insetBy(dx: -1.5, dy: -1.5), width: 4)
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.stroke(target.insetBy(dx: -1.5, dy: -1.5), width: 2)
        ctx.restoreGState()
        let text = NSAttributedString(string: sample.hex ?? "透明像素", attributes: [
            .foregroundColor: NSColor.white, .font: NSFont.monospacedSystemFont(ofSize: 13, weight: .semibold)
        ])
        text.draw(at: CGPoint(x: (bounds.midX - text.size().width / 2).rounded(),
                              y: ((grid.minY + 4 - text.size().height) / 2).rounded()))
    }
}

extension EditorSurface {
    func syncColorPicking() {
        let active = stage?.colorPicking.wrappedValue == true
        if active != (colorTracking != nil) {
            resetDrag()
            if let colorTracking { removeTrackingArea(colorTracking) }
            colorTracking = nil
            if active {
                let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved,
                                                                 .inVisibleRect, .activeInKeyWindow], owner: self, userInfo: nil)
                addTrackingArea(area)
                colorTracking = area
            } else {
                colorLoupe.hide()
                colorSampler.reset()
            }
            window?.invalidateCursorRects(for: self)
        }
        refreshColorPreview()
    }

    func refreshColorPreview() {
        guard colorTracking != nil, let window, window.isKeyWindow else { return }
        showColorPreview(at: window.mouseLocationOutsideOfEventStream)
    }

    func showColorPreview(at windowPoint: CGPoint) {
        let point = convert(windowPoint, from: nil)
        guard let stage, stage.colorPicking.wrappedValue, visibleRect.contains(point), let page = superview,
              let sample = colorSampler.sample(document: stage.document, point: point, contentFrame: contentFrame)
        else { colorLoupe.hide(); return }
        colorLoupe.show(sample, on: page, near: convert(point, to: page))
    }

    func pickColor(at windowPoint: CGPoint) {
        let point = convert(windowPoint, from: nil)
        // Always resolve the click itself. Scroll, zoom or a quick movement
        // might have happened since the last tracking-area event.
        guard let stage, stage.colorPicking.wrappedValue, visibleRect.contains(point),
              let sample = colorSampler.sample(document: stage.document, point: point, contentFrame: contentFrame)
        else { colorLoupe.hide(); return }
        if sample.hex != nil { stopColorPicking() }
        stage.didPickColor(sample.hex)
    }

    func stopColorPicking() {
        stage?.colorPicking.wrappedValue = false
        colorLoupe.hide()
        colorSampler.reset()
    }
}

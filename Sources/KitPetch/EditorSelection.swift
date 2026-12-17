import AppKit

/// The overlay and its hit targets use view points. Neither is part of the
/// document, so zooming changes the artwork but never scales the controls.
struct EditorSelection {
    let outline: CGPath?
    let handles: [CGPoint]

    init(_ mark: EditorMark, crop: CGRect, frame: CGRect, canvas: CGRect) {
        let sx = frame.width / crop.width, sy = frame.height / crop.height
        func viewPoint(_ p: CGPoint) -> CGPoint {
            CGPoint(x: frame.minX + (p.x - crop.minX) * sx, y: frame.minY + (p.y - crop.minY) * sy)
        }
        // The line itself already shows the axis joining the two handles.
        if mark.kind == .line || mark.kind == .arrow {
            outline = nil
            handles = [viewPoint(mark.a), viewPoint(mark.b)]
            return
        }

        let bounds = mark.bounds
        let stroke = mark.kind == .rect || mark.kind == .ellipse ? mark.weight / 2 : 0
        let artwork = CGRect(origin: viewPoint(bounds.origin),
                             size: CGSize(width: bounds.width * sx, height: bounds.height * sy))
        var box = artwork.insetBy(dx: -3 - stroke * sx, dy: -3 - stroke * sy)
        // Keep the handles of an edge-aligned layer reachable in the canvas.
        let safe = canvas.insetBy(dx: 4, dy: 4)
        if !safe.isEmpty, canvas.contains(artwork), !box.intersection(safe).isEmpty {
            box = box.intersection(safe)
        }
        if case .number = mark.kind {
            outline = CGPath(ellipseIn: box, transform: nil)
        } else {
            let radius = min(mark.borderStyle.map { $0.fontSize * 0.24 * sx + 3 } ?? 4, box.width / 2, box.height / 2)
            outline = CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil)
        }
        switch mark.kind {
        case .text, .number, .pen:
            handles = []
        default:
            // Preserve the start/end order even for a rectangle drawn backwards.
            let a = CGPoint(x: mark.a.x < mark.b.x ? box.minX : box.maxX,
                            y: mark.a.y < mark.b.y ? box.minY : box.maxY)
            let b = CGPoint(x: mark.a.x < mark.b.x ? box.maxX : box.minX,
                            y: mark.a.y < mark.b.y ? box.maxY : box.minY)
            handles = [a, b, CGPoint(x: a.x, y: b.y), CGPoint(x: b.x, y: a.y)]
        }
    }

    func handle(at point: CGPoint) -> Int? {
        func distance(_ i: Int) -> CGFloat { hypot(handles[i].x - point.x, handles[i].y - point.y) }
        guard let index = handles.indices.min(by: { distance($0) < distance($1) }),
              distance(index) <= 7 else { return nil }
        return index
    }

    func onOutline(_ point: CGPoint) -> Bool {
        guard let outline, outline.boundingBox.insetBy(dx: -3, dy: -3).contains(point) else { return false }
        return outline.copy(strokingWithWidth: 6, lineCap: .round, lineJoin: .round, miterLimit: 1).contains(point)
    }

    @MainActor func cursor(for index: Int) -> NSCursor {
        let p = handles[index], other = handles[index ^ 1]
        let dx = p.x - other.x, dy = p.y - other.y
        if handles.count == 2 {
            if abs(dx) < 0.25 * abs(dy) { return .resizeUpDown }
            if abs(dy) < 0.25 * abs(dx) { return .resizeLeftRight }
        }
        if #available(macOS 15.0, *) {
            return .frameResize(position: dx * dy > 0 ? .topRight : .topLeft, directions: .all)
        }
        return .crosshair
    }

    @MainActor func draw(in ctx: CGContext) {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        let accent = NSColor.controlAccentColor
        if let outline {
            ctx.addPath(outline)
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.72).cgColor)
            ctx.setLineWidth(2)
            ctx.strokePath()
            ctx.addPath(outline)
            ctx.setStrokeColor(accent.withAlphaComponent(0.88).cgColor)
            ctx.setLineWidth(1)
            ctx.strokePath()
        }
        ctx.setShadow(offset: CGSize(width: 0, height: -0.5), blur: 1.5,
                      color: NSColor.black.withAlphaComponent(0.25).cgColor)
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.setStrokeColor(accent.cgColor)
        ctx.setLineWidth(1.3)
        for p in handles {
            ctx.addEllipse(in: CGRect(origin: p, size: .zero).insetBy(dx: -3.25, dy: -3.25))
            ctx.drawPath(using: .fillStroke)
        }
    }
}

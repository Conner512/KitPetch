import AppKit

/// The overlay and its hit targets use view points. Neither is part of the
/// document, so zooming changes the artwork but never scales the controls.
struct EditorSelection {
    let outline: CGPath?
    let handles: [CGPoint]
    private var textFrame: CGRect?
    private var insetFrame: CGRect?

    // Text has a one-point temporary guide, or its already drawn permanent
    // border. The whole of each edge resizes, with dots only in the corners.
    init(textFrame: CGRect, bordered: Bool, canvas: CGRect) {
        var box = bordered ? textFrame : textFrame.insetBy(dx: -4, dy: -4)
        let safe = canvas.insetBy(dx: 3, dy: 3)
        if !safe.isEmpty, canvas.contains(textFrame), !box.intersection(safe).isEmpty {
            box = box.intersection(safe)
        }
        self.textFrame = box
        outline = bordered ? nil : CGPath(rect: box, transform: nil)
        handles = [CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX, y: box.maxY),
                   CGPoint(x: box.minX, y: box.maxY), CGPoint(x: box.maxX, y: box.minY)]
    }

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
        if case .text = mark.kind {
            self = Self(textFrame: artwork, bordered: mark.textBorder, canvas: canvas)
            return
        }
        if let inset = mark.magnifiedFrame {
            insetFrame = CGRect(origin: viewPoint(inset.origin),
                                size: CGSize(width: inset.width * sx, height: inset.height * sy))
        }
        var box = artwork.insetBy(dx: -3 - stroke * sx, dy: -3 - stroke * sy)
        // Keep the handles of an edge-aligned layer reachable in the canvas.
        let safe = canvas.insetBy(dx: 4, dy: 4)
        if !safe.isEmpty, canvas.contains(artwork), !box.intersection(safe).isEmpty {
            box = box.intersection(safe)
        }
        if case .number = mark.kind {
            outline = CGPath(ellipseIn: box, transform: nil)
        } else {
            let radius = min(4, box.width / 2, box.height / 2)
            outline = CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil)
        }
        switch mark.kind {
        case .number, .pen, .highlighter:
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
        if let index = handles.indices.min(by: { distance($0) < distance($1) }),
           distance(index) <= (textFrame == nil ? 7 : 5) { return index }
        guard let box = textFrame, box.insetBy(dx: -4, dy: -4).contains(point) else { return nil }
        let edges = [abs(point.x - box.minX), abs(point.x - box.maxX),
                     abs(point.y - box.minY), abs(point.y - box.maxY)]
        guard let edge = edges.indices.min(by: { edges[$0] < edges[$1] }),
              edges[edge] <= min(4, (edge < 2 ? box.width : box.height) * 0.25) else { return nil }
        return edge + 4
    }

    func onOutline(_ point: CGPoint) -> Bool {
        guard let outline, outline.boundingBox.insetBy(dx: -3, dy: -3).contains(point) else { return false }
        return outline.copy(strokingWithWidth: 6, lineCap: .round, lineJoin: .round, miterLimit: 1).contains(point)
    }

    @MainActor func cursor(for index: Int) -> NSCursor {
        if index == 4 || index == 5 { return .resizeLeftRight }
        if index == 6 || index == 7 { return .resizeUpDown }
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
        let accent = textFrame == nil ? NSColor.controlAccentColor : NSColor.systemBlue
        if let outline {
            if textFrame == nil {
                ctx.addPath(outline)
                ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.72).cgColor)
                ctx.setLineWidth(2)
                ctx.strokePath()
            }
            ctx.addPath(outline)
            ctx.setStrokeColor(accent.withAlphaComponent(0.88).cgColor)
            ctx.setLineWidth(1)
            ctx.strokePath()
        }
        if let insetFrame {
            ctx.saveGState()
            ctx.setLineDash(phase: 0, lengths: [4, 3])
            ctx.stroke(insetFrame.insetBy(dx: -2, dy: -2), width: 1)
            ctx.restoreGState()
        }
        if textFrame == nil {
            ctx.setShadow(offset: CGSize(width: 0, height: -0.5), blur: 1.5,
                          color: NSColor.black.withAlphaComponent(0.25).cgColor)
        }
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.setStrokeColor(accent.cgColor)
        let radius: CGFloat = textFrame == nil ? 3.25 : 2.5
        ctx.setLineWidth(textFrame == nil ? 1.3 : 1)
        for p in handles {
            ctx.addEllipse(in: CGRect(origin: p, size: .zero).insetBy(dx: -radius, dy: -radius))
            ctx.drawPath(using: .fillStroke)
        }
    }
}

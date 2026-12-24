import AppKit

extension ShotBackground.Layout {
    /// The background's extra space can hold a callout. Keep the same
    /// bottom-left origin as the original screenshot, even after a crop.
    func canvas(for crop: CGRect) -> CGRect {
        CGRect(x: crop.minX - content.minX, y: crop.minY - content.minY, width: size.width, height: size.height)
    }
}

/// The mark's a/b coordinates are the source. Only the independent callout
/// position and ratio are stored here. Undo never holds a copy of the tile.
struct EditorMagnifier: Equatable {
    static let levels: [CGFloat] = [1.25, 1.5, 2, 2.5, 3, 4, 6, 8]
    var origin: CGPoint
    private(set) var factor: CGFloat
    private var requestedFactor: CGFloat

    init(origin: CGPoint, factor: CGFloat) {
        self.origin = origin
        self.factor = factor
        requestedFactor = factor
    }

    static func limit(for source: CGRect, in canvas: CGRect) -> CGFloat {
        min(8, canvas.width / source.width, canvas.height / source.height)
    }

    func frame(for source: CGRect) -> CGRect {
        CGRect(origin: origin, size: CGSize(width: source.width * factor, height: source.height * factor))
    }

    static func confined(_ rect: CGRect, to area: CGRect) -> CGPoint {
        CGPoint(x: min(max(rect.minX.rounded(), area.minX), area.maxX - rect.width),
                y: min(max(rect.minY.rounded(), area.minY), area.maxY - rect.height))
    }

    mutating func fit(source: CGRect, in canvas: CGRect, requested: CGFloat? = nil) {
        // A temporary reduction in available space must not change the
        // user's chosen ratio when resizing back or adding a margin.
        if let requested { requestedFactor = requested }
        factor = min(max(1, requestedFactor), Self.limit(for: source, in: canvas))
        origin = Self.confined(frame(for: source), to: canvas)
    }

    /// Prefer a nearby empty spot. If space is tight, keep as much of the
    /// source visible as possible, without stretching or enlarging the page.
    static func placed(around source: CGRect, factor: CGFloat, canvas: CGRect,
                       gap: CGFloat, avoiding boxes: [CGRect]) -> Self {
        var result = Self(origin: .zero, factor: factor)
        result.fit(source: source, in: canvas)
        let size = result.frame(for: source).size
        let x = source.midX - size.width / 2, y = source.midY - size.height / 2
        let candidates = [
            CGPoint(x: source.maxX + gap, y: y), CGPoint(x: source.minX - size.width - gap, y: y),
            CGPoint(x: x, y: source.minY - size.height - gap), CGPoint(x: x, y: source.maxY + gap),
            CGPoint(x: canvas.maxX - size.width, y: canvas.maxY - size.height), canvas.origin,
            CGPoint(x: canvas.minX, y: canvas.maxY - size.height), CGPoint(x: canvas.maxX - size.width, y: canvas.minY)
        ]
        var best = CGFloat.infinity
        for candidate in candidates {
            let origin = confined(CGRect(origin: candidate, size: size), to: canvas)
            let frame = CGRect(origin: origin, size: size)
            func overlap(_ rect: CGRect) -> CGFloat {
                let covered = frame.intersection(rect)
                return covered.width * covered.height
            }
            let score = 4 * overlap(source.insetBy(dx: -gap / 2, dy: -gap / 2))
                + boxes.reduce(CGFloat.zero) { $0 + overlap($1) }
            if score < best { result.origin = origin; best = score }
            if score == 0 { break }
        }
        return result
    }

    func draw(source: CGRect, ink: EditorInk, weight: CGFloat, in ctx: CGContext, tile: () -> CGImage?) {
        let box = frame(for: source)
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.setStrokeColor(ink.color.cgColor)
        ctx.setLineWidth(weight)
        ctx.setLineJoin(.round)
        if !source.intersects(box) {
            // Intersect the centre line with both edges; never draw over text.
            func edge(of a: CGRect, toward b: CGRect) -> CGPoint {
                let dx = b.midX - a.midX, dy = b.midY - a.midY
                let t = 0.5 / max(abs(dx) / a.width, abs(dy) / a.height)
                return CGPoint(x: a.midX + dx * t, y: a.midY + dy * t)
            }
            ctx.move(to: edge(of: source, toward: box))
            ctx.addLine(to: edge(of: box, toward: source))
            ctx.strokePath()
        }
        ctx.stroke(source)
        guard box.intersects(ctx.boundingBoxOfClipPath) else { return }
        if let pixels = tile() {
            // Each source pixel occupies exactly factor × factor output
            // pixels at integral zoom. No interpolation across redactions.
            ctx.interpolationQuality = .none
            ctx.draw(pixels, in: box)
        } else {
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.fill(box)
        }
        let line = min(weight, box.width / 2, box.height / 2)
        ctx.stroke(box.insetBy(dx: line / 2, dy: line / 2), width: line)
    }
}

extension EditorMark {
    var magnifier: EditorMagnifier? {
        if case .magnifier(let lens) = kind { return lens }
        return nil
    }

    var magnifiedFrame: CGRect? { magnifier?.frame(for: bounds) }

    var isMask: Bool { kind == .solid || kind == .mosaic || kind == .blur }

    /// A crop can discard some or all of the source. Never resample a
    /// discarded part, even if a later background or photo expands the page.
    func fittedMagnifier(crop: CGRect, canvas: CGRect) -> EditorMark? {
        guard var lens = magnifier else { return self }
        let source = bounds.intersection(crop)
        guard !source.isEmpty else { return nil }
        var mark = self
        mark.setFrame(source)
        lens.fit(source: source, in: canvas)
        mark.kind = .magnifier(lens)
        return mark
    }
}

extension EditorDocument {
    mutating func setMagnification(_ factor: CGFloat, for id: UUID) {
        guard var mark = state.marks.first(where: { $0.id == id }), var lens = mark.magnifier else { return }
        lens.fit(source: mark.bounds, in: canvas, requested: factor)
        mark.kind = .magnifier(lens)
        put(mark)
    }
}

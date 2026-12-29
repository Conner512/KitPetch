import Combine
import SwiftUI
import AppKit

/// Coordinates use original pixels and a top-left origin. The same scalar
/// maps both axes. Clamp the mask to pixels available from both originals.
struct ComparisonRegion {
    let current: CGRect
    let old: CGRect
    let overlap: CGRect

    init?(current: CGSize, old: CGSize, alignment: ComparisonAlignment) {
        let s = alignment.scale, offset = alignment.offset
        guard s.isFinite, s > 0, offset.x.isFinite, offset.y.isFinite else { return nil }
        self.current = CGRect(origin: .zero, size: current)
        self.old = CGRect(x: -offset.x / s, y: -offset.y / s, width: old.width / s, height: old.height / s)
        overlap = self.current.intersection(self.old).intersection(alignment.overlap)
        guard !overlap.isEmpty, !overlap.isInfinite else { return nil }
    }

    // Include a little neutral context without shrinking a small crop to
    // the size of its parent page. Both full images remain available side by side.
    var focus: CGRect {
        current.union(old).intersection(overlap.insetBy(dx: -overlap.width * 0.10, dy: -overlap.height * 0.10))
    }
}

struct ComparisonProjection {
    let frame: CGRect
    let scale: CGFloat
    let pan: CGPoint
    let document: CGRect

    // Side-by-side surfaces use AppKit's upward Y axis. The registration
    // maps top-left pixel coordinates, so flip Y exactly once at projection.
    init(document: CGRect, size: CGSize, scale: CGFloat, center: CGPoint) {
        self.document = document
        self.scale = scale
        pan = CGPoint(x: (document.midX - center.x) * scale,
                      y: (center.y - document.midY) * scale)
        frame = CGRect(x: size.width / 2 + (document.minX - center.x) * scale,
                       y: size.height / 2 + (center.y - document.maxY) * scale,
                       width: document.width * scale, height: document.height * scale)
    }

    init(document: CGRect, size: CGSize, density: CGFloat, level: CGFloat?, pan: CGPoint) {
        self.document = document
        let fitted = Self.fit(document.size, size, density)
        let zoom = level ?? fitted
        let factor = zoom / max(1, density)
        scale = factor
        let width = document.width * factor, height = document.height * factor
        func limit(_ amount: CGFloat, _ extra: CGFloat) -> CGFloat {
            let range = max(0, extra / 2)
            return min(range, max(-range, amount))
        }
        self.pan = CGPoint(x: limit(pan.x, width - size.width), y: limit(pan.y, height - size.height))
        let step = max(1, density)
        frame = CGRect(x: (((size.width - width) / 2 + self.pan.x) * step).rounded() / step,
                       y: (((size.height - height) / 2 + self.pan.y) * step).rounded() / step,
                       width: width, height: height)
    }

    static func fit(_ document: CGSize, _ viewport: CGSize, _ density: CGFloat) -> CGFloat {
        let factor = min(max(1, viewport.width - 28) / max(1, document.width),
                         max(1, viewport.height - 28) / max(1, document.height))
        return min(2, factor * max(1, density))
    }

    func project(_ rect: CGRect) -> CGRect {
        CGRect(x: frame.minX + (rect.minX - document.minX) * scale,
               y: frame.minY + (rect.minY - document.minY) * scale,
               width: rect.width * scale, height: rect.height * scale)
    }
}

struct ComparisonCanvas: NSViewRepresentable {
    let image: CGImage
    var previous: CGImage?
    var region: ComparisonRegion?
    let density: CGFloat
    @Binding var zoom: CGFloat?
    var pair: ComparisonWorkspace?

    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) { view.update(self) }

    /// Draw directly into the viewport. Zooming a long screenshot must never
    /// allocate a backing surface for the whole magnified document.
    final class Surface: NSView {
        private var stage: ComparisonCanvas?
        private var differenceObserver: AnyCancellable?
        private var level: CGFloat?
        private var pan = CGPoint.zero
        private var fraction: CGFloat = 0.5
        private var drag: (point: CGPoint, pan: CGPoint, split: Bool)?
        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { true }

        private var document: CGRect {
            guard let stage else { return .zero }
            if let region = stage.region { return level == nil ? region.focus : region.overlap }
            return CGRect(x: 0, y: 0, width: stage.image.width, height: stage.image.height)
        }

        private var projection: ComparisonProjection {
            ComparisonProjection(document: document, size: bounds.size, density: stage?.density ?? 1,
                                 level: level, pan: pan)
        }

        private var visibleMask: CGRect {
            guard let overlap = stage?.region?.overlap else { return .zero }
            return projection.project(overlap).intersection(bounds)
        }

        func update(_ next: ComparisonCanvas) {
            if stage?.image !== next.image || stage?.previous !== next.previous || stage?.region?.overlap != next.region?.overlap {
                fraction = 0.5
                pan = .zero
                drag = nil
            }
            if stage?.pair !== next.pair {
                differenceObserver = next.pair?.$difference.sink { [weak self] _ in self?.needsDisplay = true }
            }
            stage = next
            level = next.zoom
            if level == nil { pan = .zero }
            setAccessibilityElement(true)
            setAccessibilityRole(next.region == nil ? .image : .slider)
            setAccessibilityLabel(next.region == nil ? "截图" : "左右拖动分隔线对照截图")
            refresh()
        }

        private func refresh() {
            pan = projection.pan
            if stage?.region != nil { setAccessibilityValue("\(Int((fraction * 100).rounded()))%") }
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            if stage != nil { refresh() }
        }

        override func draw(_ dirtyRect: NSRect) {
            guard let stage, let cg = NSGraphicsContext.current?.cgContext, !bounds.isEmpty else { return }
            let map = projection
            let visible = map.frame.intersection(bounds)
            guard !visible.isEmpty else { return }
            NSColor.windowBackgroundColor.setFill()
            visible.fill()
            if let old = stage.previous, let region = stage.region {
                let mask = map.project(region.overlap).intersection(bounds)
                if region.focus != region.overlap { drawUnavailable(in: visible, excluding: mask, cg: cg) }
                guard !mask.isEmpty else { return }
                let x = mask.minX + fraction * mask.width
                let left = stage.pair?.order.left ?? .history
                for side in [left, left.other] {
                    let frame = map.project(side == .history ? region.old : region.current)
                    let clip = side == left
                        ? CGRect(x: mask.minX, y: mask.minY, width: x - mask.minX, height: mask.height)
                        : CGRect(x: x, y: mask.minY, width: mask.maxX - x, height: mask.height)
                    draw(side == .history ? old : stage.image, side: side, in: frame, clip: clip, cg: cg)
                }
                drawDivider(x: x, mask: mask, cg: cg)
            } else {
                draw(stage.image, in: map.frame, clip: visible, cg: cg)
            }
        }

        private func draw(_ image: CGImage, side: ComparisonWorkspace.Side = .current, in rect: CGRect, clip: CGRect, cg: CGContext) {
            guard !clip.isEmpty else { return }
            cg.saveGState()
            defer { cg.restoreGState() }
            cg.clip(to: clip)
            cg.interpolationQuality = rect.width * (stage?.density ?? 1) >= CGFloat(image.width) ? .none : .high
            cg.translateBy(x: rect.minX, y: rect.maxY)
            cg.scaleBy(x: 1, y: -1)
            let preview = stage?.pair?.preview(side)
            if let doc = stage?.pair?.document(side), preview != nil || !doc.state.marks.isEmpty {
                cg.scaleBy(x: rect.width / doc.state.crop.width, y: rect.height / doc.state.crop.height)
                doc.draw(in: cg, state: doc.state, preview: preview)
            } else {
                cg.draw(image, in: CGRect(origin: .zero, size: rect.size))
            }
        }

        private func drawUnavailable(in area: CGRect, excluding mask: CGRect, cg: CGContext) {
            cg.saveGState()
            defer { cg.restoreGState() }
            cg.addRect(area)
            if !mask.isEmpty { cg.addRect(mask) }
            cg.clip(using: .evenOdd)
            NSColor.secondaryLabelColor.withAlphaComponent(0.06).setFill()
            area.fill()
            NSColor.secondaryLabelColor.withAlphaComponent(0.14).setStroke()
            for x in stride(from: area.minX - area.height, through: area.maxX, by: 9) {
                cg.move(to: CGPoint(x: x, y: area.maxY))
                cg.addLine(to: CGPoint(x: x + area.height, y: area.minY))
            }
            cg.strokePath()
            let label = NSAttributedString(string: "无对应区域", attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.secondaryLabelColor
            ])
            let size = label.size()
            let y = mask.isEmpty || mask.minY - area.minY >= size.height + 6 ? area.minY :
                area.maxY - size.height - 6
            let box = CGRect(x: area.midX - size.width / 2 - 5, y: y, width: size.width + 10, height: size.height + 6)
            if area.contains(box), !box.intersects(mask) {
                NSColor.windowBackgroundColor.setFill()
                box.fill()
                label.draw(at: CGPoint(x: box.minX + 5, y: box.minY + 3))
            }
        }

        private func drawDivider(x: CGFloat, mask: CGRect, cg: CGContext) {
            cg.saveGState()
            defer { cg.restoreGState() }
            cg.setShadow(offset: .zero, blur: 3, color: NSColor.black.withAlphaComponent(0.55).cgColor)
            cg.setFillColor(NSColor.white.cgColor)
            cg.fill(CGRect(x: x - 1, y: mask.minY, width: 2, height: mask.height))
            let cx = min(max(x, bounds.minX + 15), bounds.maxX - 15)
            let y = mask.midY
            cg.fillEllipse(in: CGRect(x: cx - 14, y: y - 14, width: 28, height: 28))
            cg.setShadow(offset: .zero, blur: 0)
            cg.setStrokeColor(NSColor(white: 0.17, alpha: 1).cgColor)
            cg.setLineWidth(1.65)
            cg.setLineCap(.round)
            cg.setLineJoin(.round)
            for dir: CGFloat in [-1, 1] {
                cg.move(to: CGPoint(x: cx + dir * 3, y: y - 3.5))
                cg.addLine(to: CGPoint(x: cx + dir * 6.5, y: y))
                cg.addLine(to: CGPoint(x: cx + dir * 3, y: y + 3.5))
            }
            cg.strokePath()
        }

        private var canMove: Bool { projection.frame.width > bounds.width || projection.frame.height > bounds.height }
        private var dividerHit: CGRect {
            let mask = visibleMask
            guard !mask.isEmpty else { return .zero }
            let x = min(max(mask.minX + fraction * mask.width, bounds.minX + 15), bounds.maxX - 15)
            return CGRect(x: x - 18, y: mask.minY, width: 36, height: mask.height).intersection(bounds)
        }

        override func resetCursorRects() {
            if canMove { addCursorRect(bounds, cursor: .openHand) }
            if !visibleMask.isEmpty { addCursorRect(canMove ? dividerHit : visibleMask, cursor: .resizeLeftRight) }
        }

        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            let point = convert(event.locationInWindow, from: nil)
            if event.clickCount == 2 {
                if dividerHit.contains(point) { changeSplit(0.5) }
                else { stage?.zoom = level == nil ? 1 : nil }
                return
            }
            let split = dividerHit.contains(point) || (!canMove && visibleMask.contains(point))
            drag = (point, pan, split)
            if split { moveDivider(to: point.x) }
        }

        override func mouseDragged(with event: NSEvent) {
            guard let drag else { return }
            let point = convert(event.locationInWindow, from: nil)
            if drag.split { moveDivider(to: point.x); return }
            pan = CGPoint(x: drag.pan.x + point.x - drag.point.x, y: drag.pan.y + point.y - drag.point.y)
            refresh()
        }

        override func mouseUp(with event: NSEvent) { drag = nil }

        override func scrollWheel(with event: NSEvent) {
            let factor: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 16
            pan.x += event.scrollingDeltaX * factor
            pan.y += event.scrollingDeltaY * factor
            refresh()
        }

        override func magnify(with event: NSEvent) {
            guard let stage else { return }
            let fit = ComparisonProjection.fit(stage.region?.focus.size ?? document.size, bounds.size, stage.density)
            let from = level ?? fit
            let next = min(8, max(min(fit, 0.1), from * (1 + event.magnification)))
            let point = convert(event.locationInWindow, from: nil)
            let ratio = next / from
            pan.x = pan.x * ratio + (point.x - bounds.midX) * (1 - ratio)
            pan.y = pan.y * ratio + (point.y - bounds.midY) * (1 - ratio)
            level = next
            stage.zoom = next
            refresh()
        }

        private func moveDivider(to x: CGFloat) {
            let mask = visibleMask
            guard mask.width > 0 else { return }
            changeSplit((x - mask.minX) / mask.width)
        }

        private func changeSplit(_ value: CGFloat) {
            fraction = min(1, max(0, value))
            refresh()
        }

        override func keyDown(with event: NSEvent) {
            if stage?.region != nil, event.keyCode == 123 || event.keyCode == 124 {
                changeSplit(fraction + (event.keyCode == 123 ? -0.05 : 0.05))
            } else { super.keyDown(with: event) }
        }
        override func accessibilityPerformIncrement() -> Bool { changeSplit(fraction + 0.05); return true }
        override func accessibilityPerformDecrement() -> Bool { changeSplit(fraction - 0.05); return true }
    }
}

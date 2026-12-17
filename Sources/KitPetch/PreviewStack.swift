import Foundation

/// Positions are ordered newest first in AppKit screen coordinates.
/// Only the highest slot can be a stack. It has one interactive face.
enum CapturePreviewLayout {
    static let size = CGSize(width: 210, height: 150)
    static let spacing: CGFloat = 10

    struct Placement: Equatable {
        let frame: CGRect
        let stackCount: Int
        let depth: Int
        /// A covered slot draws a neutral sheet, never a strip of the older capture.
        let sheetInset: CGFloat?
    }

    static func placements(count: Int, in visible: CGRect, onLeft: Bool) -> [Placement] {
        guard count > 0, visible.width > 0, visible.height > 0 else { return [] }
        let margin = min(18, visible.width / 12, visible.height / 12)
        let area = visible.insetBy(dx: margin, dy: margin)
        let width = min(size.width, area.width), height = min(size.height, area.height)
        let slots = max(1, Int((area.height + spacing) / (height + spacing)))
        let front = min(count, slots) - 1
        let layers = min(3, count - front - 1)
        let spare = max(0, area.height - CGFloat(front) * (height + spacing) - height)
        let rise = layers == 0 ? 0 : min(9, floor(spare / CGFloat(layers)))
        // Even an exact-height column has room to fan inward, not off screen.
        let inset = rise < 4 ? min(max(0, area.width - width) / 3, 8) : 0
        let x = onLeft ? area.minX : area.maxX - width
        return (0...(front + layers)).map { index in
            let depth = max(0, index - front)
            let originX = x + CGFloat(depth) * (onLeft ? inset : -inset)
            let originY = area.minY + CGFloat(min(index, front)) * (height + spacing) + CGFloat(depth) * rise
            let sheetInset = rise < 4 ? 0 : min(width / 12, 8) * CGFloat(depth)
            return Placement(frame: .init(x: originX, y: originY, width: width, height: height),
                             stackCount: index == front && layers > 0 ? count - front : 0, depth: depth,
                             sheetInset: depth == 0 ? nil : sheetInset)
        }
    }

    static func frame(in visible: CGRect, onLeft: Bool) -> CGRect {
        placements(count: 1, in: visible, onLeft: onLeft).first?.frame ?? .zero
    }
}

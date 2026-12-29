import CoreGraphics

/// Use the same coordinates for the picker and its live controls. The picker
/// passes display-local points, while the HUD passes global AppKit points.
enum CaptureBarPlacement {
    static func frame(size: CGSize, around selection: CGRect?, visible: CGRect, gap: CGFloat) -> CGRect {
        let safe = visible.insetBy(dx: 8, dy: 8)
        let width = size.width, height = size.height
        let x = min(safe.maxX - width, max(safe.minX, ((selection ?? visible).midX - width / 2).rounded()))
        guard let selection else {
            return CGRect(x: x, y: min(safe.maxY - height, visible.minY + 24), width: width, height: height)
        }
        let y = min(safe.maxY - height, max(safe.minY, (selection.midY - height / 2).rounded()))
        let candidates = [
            CGPoint(x: x, y: floor(selection.minY - height - gap)),
            CGPoint(x: x, y: ceil(selection.maxY + gap)),
            CGPoint(x: ceil(selection.maxX + gap), y: y),
            CGPoint(x: floor(selection.minX - width - gap), y: y)
        ]
        for origin in candidates {
            let frame = CGRect(origin: origin, size: size)
            if safe.contains(frame) { return frame }
        }

        // Full display: there are no exterior pixels. Stay on the far edge,
        // away from the wheel target. Never change the requested capture rect.
        let farY = selection.midY >= safe.midY ? safe.minY : safe.maxY - height
        return CGRect(x: x, y: farY, width: width, height: height)
    }
}

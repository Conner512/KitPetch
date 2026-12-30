import CoreGraphics

/// Compare immutable originals in their common top-left coordinate system.
/// Keep just one small, transparent grid per pair, independent of zoom and ink.
struct ComparisonDifference: Sendable {
    struct Region: Sendable {
        let current: CGRect
        let history: CGRect

        init?(current: CGSize, history: CGSize, alignment: ComparisonAlignment?) {
            if let alignment {
                guard let shared = ComparisonRegion(current: current, old: history, alignment: alignment) else { return nil }
                self.current = shared.overlap
                let s = alignment.scale, offset = alignment.offset
                self.history = CGRect(x: shared.overlap.minX * s + offset.x,
                                      y: shared.overlap.minY * s + offset.y,
                                      width: shared.overlap.width * s, height: shared.overlap.height * s)
            } else {
                guard current == history else { return nil }
                self.current = CGRect(origin: .zero, size: current)
                self.history = self.current
            }
            guard self.current.width >= 1, self.current.height >= 1,
                  self.history.width >= 1, self.history.height >= 1 else { return nil }
        }

        // Two temporary RGBA buffers of at most 4 MiB each. Sample at the
        // smaller source resolution and bound very tall scroll captures too.
        var sampleSize: CGSize {
            let width = min(current.width, history.width), height = min(current.height, history.height)
            let factor = min(1, 4096 / max(width, height), sqrt(1_048_576 / (width * height)))
            return CGSize(width: max(1, floor(width * factor)), height: max(1, floor(height * factor)))
        }
    }

    let region: Region
    let mask: CGImage?

    init?(current: CGImage, history: CGImage, region: Region) {
        self.region = region
        let size = region.sampleSize
        guard !Task.isCancelled, let a = Self.sample(current, region.current, size),
              !Task.isCancelled, let b = Self.sample(history, region.history, size),
              let left = a.data, let right = b.data else { return nil }
        let columns = (a.width + 5) / 6, rows = (a.height + 5) / 6
        guard let grid = ShotBackground.bitmap(CGSize(width: columns, height: rows), space: nil),
              let pixels = grid.data else { return nil }
        grid.clear(CGRect(x: 0, y: 0, width: columns, height: rows))
        var changed = false
        for y in 0..<a.height {
            guard !Task.isCancelled else { return nil }
            let first = left.advanced(by: y * a.bytesPerRow).assumingMemoryBound(to: UInt8.self)
            let second = right.advanced(by: y * b.bytesPerRow).assumingMemoryBound(to: UInt8.self)
            let row = pixels.advanced(by: y * rows / a.height * grid.bytesPerRow).assumingMemoryBound(to: UInt8.self)
            for x in 0..<a.width {
                let index = (x * columns / a.width) * 4
                if row[index + 3] != 0 { continue }
                // Suppress small resampling and color conversion differences.
                // Include alpha to catch transparent regions changing opacity.
                for channel in (4 * x)..<(4 * x + 4) where abs(Int(first[channel]) - Int(second[channel])) > 28 {
                    row[index] = 100
                    row[index + 1] = 45
                    row[index + 2] = 5
                    row[index + 3] = 100
                    changed = true
                    break
                }
            }
        }
        mask = changed ? grid.makeImage() : nil
        if changed && mask == nil { return nil }
    }

    private static func sample(_ image: CGImage, _ rect: CGRect, _ size: CGSize) -> CGContext? {
        guard let ctx = ShotBackground.bitmap(size, space: nil) else { return nil }
        let sx = size.width / rect.width, sy = size.height / rect.height
        ctx.interpolationQuality = .high
        ctx.setBlendMode(.copy)
        ctx.draw(image, in: CGRect(x: -rect.minX * sx, y: (rect.maxY - CGFloat(image.height)) * sy,
                                   width: CGFloat(image.width) * sx, height: CGFloat(image.height) * sy))
        return ctx
    }
}

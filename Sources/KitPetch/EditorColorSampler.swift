import AppKit

struct EditorColorSample {
    /// Original document pixel, using the editor's bottom-left origin.
    let pixel: CGPoint
    /// Top-to-bottom, straight-alpha sRGB. The centre supplies the HEX value.
    let tile: CGImage
    let hex: String?
}

/// Maps a cursor in EditorSurface coordinates to the actual foreground raster.
/// Neither zoom nor backing scale requires a second correction after conversion
/// to the local content frame. Nothing here reads pixels from a screen.
@MainActor
final class EditorColorSampler {
    static let side = 11
    private static let patchSide = 192
    private static let space = CGColorSpace(name: CGColorSpace.sRGB)!

    private struct Patch {
        let original: CGImage
        let state: EditorDocument.State
        let scale: CGFloat
        let frame: CGRect
        let bitmap: CGContext
    }

    private var patch: Patch?

    func reset() { patch = nil }

    func sample(document: EditorDocument, point: CGPoint, contentFrame: CGRect) -> EditorColorSample? {
        let crop = document.state.crop
        guard let image = document.original, !crop.isEmpty, !crop.isInfinite,
              point.x.isFinite, point.y.isFinite, !contentFrame.isEmpty, !contentFrame.isInfinite,
              contentFrame.width.isFinite, contentFrame.height.isFinite,
              contentFrame.width > 0, contentFrame.height > 0, contentFrame.contains(point) else { return nil }

        // A point just inside the upper/right edge can round to the pixel
        // count in floating-point arithmetic. Never clamp an outside click.
        let x = floor((point.x - contentFrame.minX) * crop.width / contentFrame.width)
        let y = floor((point.y - contentFrame.minY) * crop.height / contentFrame.height)
        let pixel = CGPoint(x: crop.minX + min(crop.width - 1, x), y: crop.minY + min(crop.height - 1, y))
        let radius = CGFloat(Self.side / 2)
        let box = CGRect(x: pixel.x - radius, y: pixel.y - radius, width: CGFloat(Self.side), height: CGFloat(Self.side))
        if let patch, patch.original === image, patch.scale == document.scale,
           patch.frame.contains(box), patch.state == document.state {
            return read(patch, box: box, pixel: pixel)
        }
        patch = render(document, image: image, pixel: pixel)
        guard let patch else { return nil }
        return read(patch, box: box, pixel: pixel)
    }

    private func render(_ document: EditorDocument, image: CGImage, pixel: CGPoint) -> Patch? {
        // Use 16-bit premultiplied channels until the final unpremultiply.
        // Quantizing to eight bits earlier loses hues at low opacity.
        let side = Self.patchSide
        let info = CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 16, bytesPerRow: 0,
                                  space: Self.space, bitmapInfo: info) else { return nil }
        let half = CGFloat(side / 2)
        let frame = CGRect(x: pixel.x - half, y: pixel.y - half, width: CGFloat(side), height: CGFloat(side))
        var foreground = document.state
        let radius = foreground.background.cornerRadius
        if foreground.background.style != .none, document.layout.isValid, radius > 0 {
            // Keep the visible corner clip but never take colour from the
            // decorative wallpaper, outer shadow or editor page.
            foreground.background = ShotBackground(style: .transparent, padding: 0, cornerRadius: radius, shadow: 0)
        } else {
            foreground.background = .none
        }
        ctx.clear(CGRect(x: 0, y: 0, width: side, height: side))
        ctx.interpolationQuality = .none
        ctx.translateBy(x: foreground.crop.minX - frame.minX, y: foreground.crop.minY - frame.minY)
        document.draw(in: ctx, state: foreground)
        return Patch(original: image, state: document.state, scale: document.scale, frame: frame, bitmap: ctx)
    }

    private func read(_ patch: Patch, box: CGRect, pixel: CGPoint) -> EditorColorSample? {
        let ctx = patch.bitmap
        guard let address = ctx.data else { return nil }
        defer { withExtendedLifetime(ctx) {} }
        let side = Self.side
        // AppKit counts upwards. Bitmap rows and CGImage count downwards.
        let firstRow = Int(patch.frame.maxY - box.maxY)
        let left = Int(box.minX - patch.frame.minX)
        guard firstRow >= 0, left >= 0, firstRow + side <= ctx.height, left + side <= ctx.width else { return nil }
        var rgba = [UInt8](repeating: 0, count: side * side * 4)
        for y in 0..<side {
            let row = address.advanced(by: (firstRow + y) * ctx.bytesPerRow).assumingMemoryBound(to: UInt16.self)
            for x in 0..<side {
                let origin = (left + x) * 4
                let alpha = Int(row[origin + 3])
                guard alpha > 0 else { continue }
                let offset = (y * side + x) * 4
                for component in 0..<3 {
                    let straight = (Int(row[origin + component]) * 255 + alpha / 2) / alpha
                    rgba[offset + component] = UInt8(clamping: straight)
                }
                rgba[offset + 3] = UInt8(max(1, (alpha + 128) / 257))
            }
        }
        let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.last.rawValue)
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let tile = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32,
                                 bytesPerRow: side * 4, space: Self.space, bitmapInfo: info,
                                 provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return nil }
        let centre = (side * side / 2) * 4
        let hex = rgba[centre + 3] == 0 ? nil :
            String(format: "#%02X%02X%02X", Int(rgba[centre]), Int(rgba[centre + 1]), Int(rgba[centre + 2]))
        return EditorColorSample(pixel: pixel, tile: tile, hex: hex)
    }
}

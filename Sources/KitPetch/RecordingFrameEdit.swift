import CoreGraphics
import Foundation

/// All coordinates are in oriented source pixels, with the top left at (0, 0).
/// A draft always describes a transform from the original, never a previous export.
struct RecordingFrameEdit: Equatable, Sendable {
    let sourceSize: CGSize
    let crop: CGRect
    let outputSize: CGSize

    init(sourceSize: CGSize, crop: CGRect? = nil, outputSize: CGSize? = nil) {
        self.sourceSize = sourceSize
        self.crop = crop ?? CGRect(origin: .zero, size: sourceSize)
        self.outputSize = outputSize ?? self.crop.size
    }

    var isIdentity: Bool {
        crop == CGRect(origin: .zero, size: sourceSize) && outputSize == sourceSize
    }

    func validate(for source: CGSize, format: RecordingFormat) throws {
        let values = [source.width, source.height, crop.origin.x, crop.origin.y,
                      crop.size.width, crop.size.height, outputSize.width, outputSize.height]
        guard sourceSize == source, values.allSatisfy({ $0.isFinite && $0 == $0.rounded() }),
              crop.size.width > 0, crop.size.height > 0, CGRect(origin: .zero, size: source).contains(crop) else {
            throw RecordingError("裁剪范围超出了原始画面。")
        }
        guard !isIdentity else { return }
        let short = min(outputSize.width, outputSize.height), long = max(outputSize.width, outputSize.height)
        if format == .gif {
            guard short >= 1, long <= CGFloat(RecordingSize.gifLongEdge) else { throw RecordingError("GIF 的长边不能超过 \(RecordingSize.gifLongEdge) 像素。") }
        } else {
            guard short >= 2, short <= 2304, long <= 4096,
                  short.truncatingRemainder(dividingBy: 2) == 0, long.truncatingRemainder(dividingBy: 2) == 0 else {
                throw RecordingError("视频宽高须为偶数，长边最多 4096 像素，短边最多 2304 像素。")
            }
        }
    }

    /// Decoders may supply a smaller poster. Never apply a full-resolution
    /// rectangle directly to that proxy or reveal the uncropped original.
    func croppedPreview(_ image: CGImage) -> CGImage? {
        let size = CGSize(width: image.width, height: image.height)
        guard sourceSize.width > 0, sourceSize.height > 0 else { return nil }
        if crop == CGRect(origin: .zero, size: sourceSize) { return image }
        let pixels = crop.applying(CGAffineTransform(scaleX: size.width / sourceSize.width,
                                                     y: size.height / sourceSize.height)).integral
        return image.cropping(to: pixels)
    }

    // AVPlayerLayer sits in a non-flipped AppKit layer. The bottom crop
    // margin belongs below the player's visible viewport.
    func movieLayerFrame(in viewport: CGSize) -> CGRect {
        let sx = viewport.width / crop.width, sy = viewport.height / crop.height
        return CGRect(x: -crop.minX * sx, y: -(sourceSize.height - crop.maxY) * sy,
                      width: sourceSize.width * sx, height: sourceSize.height * sy)
    }

    func render(_ image: CGImage) throws -> CGImage {
        guard sourceSize == CGSize(width: image.width, height: image.height),
              CGRect(origin: .zero, size: sourceSize).contains(crop), !crop.isEmpty,
              outputSize.width >= 1, outputSize.height >= 1,
              outputSize.width <= 4096, outputSize.height <= 4096,
              let region = croppedPreview(image) else { throw RecordingError("无法读取所选的画面范围。") }
        if crop.size == outputSize { return region }
        guard let context = CGContext(data: nil, width: Int(outputSize.width), height: Int(outputSize.height),
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw RecordingError("无法创建指定尺寸的画面。")
        }
        context.interpolationQuality = .high
        context.draw(region, in: CGRect(origin: .zero, size: outputSize))
        guard let result = context.makeImage() else { throw RecordingError("画面缩放失败。") }
        return result
    }
}

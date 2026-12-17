import CoreGraphics
import Foundation

/// Only a byte-exact match of both final capture rasters can clear an exclusion.
/// No conversion, thumbnail, or per-channel tolerance is appropriate here.
enum CapturePixelProof {
    static func identical(_ lhs: CGImage, _ rhs: CGImage) -> Bool {
        guard lhs.width == rhs.width, lhs.height == rhs.height,
              lhs.bitmapInfo == rhs.bitmapInfo, lhs.renderingIntent == rhs.renderingIntent,
              let leftSpace = lhs.colorSpace, let rightSpace = rhs.colorSpace,
              leftSpace.model == .rgb, CFEqual(leftSpace, rightSpace),
              let a = pixels(lhs), let b = pixels(rhs),
              let left = CFDataGetBytePtr(a), let right = CFDataGetBytePtr(b) else { return false }

        return withExtendedLifetime((a, b)) {
            let count = lhs.width * 4
            for row in 0..<lhs.height {
                guard memcmp(left + row * lhs.bytesPerRow, right + row * rhs.bytesPerRow, count) == 0
                else { return false }
            }
            return true
        }
    }

    private static func pixels(_ image: CGImage) -> CFData? {
        // Bound each provider before requesting its bytes. A full 8K BGRA
        // display fits in 128 MiB. Reject unusual formats and unknown layouts.
        let limit = 128 * 1_024 * 1_024
        let stride = image.bytesPerRow, height = image.height
        guard image.width > 0, image.width <= limit / 4, height > 0,
              stride >= image.width * 4, stride <= limit / height,
              image.bitsPerComponent == 8, image.bitsPerPixel == 32,
              !image.isMask, image.decode == nil, image.pixelFormatInfo == .packed,
              !image.bitmapInfo.contains(.floatComponents),
              [.orderDefault, .order32Little, .order32Big].contains(image.byteOrderInfo),
              [.first, .last, .premultipliedFirst, .premultipliedLast,
               .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo),
              let data = image.dataProvider?.data else { return nil }

        // A CGImage crop starts at its own first pixel but can keep the parent
        // stride. The provider may end immediately after the last visible pixel.
        let length = CFDataGetLength(data)
        guard length == stride * height || length == stride * (height - 1) + image.width * 4 else { return nil }
        return data
    }
}

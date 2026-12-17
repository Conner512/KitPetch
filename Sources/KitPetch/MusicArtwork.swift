import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Only the first embedded image on the playing track is used. The original
/// bytes and all metadata stay outside the model and out of persistent storage.
enum MusicArtwork {
    static let inputLimit = 16 * 1024 * 1024
    static let maxEdge = 192

    /// A visual comparison for recent covers, never a track identifier.
    /// The two artwork descriptors may encode the same picture differently.
    struct Fingerprint: Sendable {
        private let aspect: Double
        private let samples: Data

        init?(_ thumbnail: Data) {
            guard !Task.isCancelled, (1...(512 * 1024)).contains(thumbnail.count),
                  let source = CGImageSourceCreateWithData(thumbnail as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  (1...MusicArtwork.maxEdge).contains(image.width), (1...MusicArtwork.maxEdge).contains(image.height),
                  let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }

            // Compare local colour in a common space. Keep the original
            // aspect separately since drawing into a square loses it.
            let side = 12
            guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                          bytesPerRow: side * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let bytes = context.data else { return nil }
            context.setBlendMode(.copy)
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            aspect = Double(image.width) / Double(image.height)
            samples = Data(bytes: bytes, count: context.bytesPerRow * side)
        }

        func resembles(_ other: Self) -> Bool {
            guard abs(aspect - other.aspect) <= max(aspect, other.aspect) * 0.025 else { return false }
            // Allow mild compression noise, but reject both a broad tint
            // change and large differences confined to part of the cover.
            var absolute = 0, squared = 0
            for (lhs, rhs) in zip(samples, other.samples) {
                let delta = Int(lhs) - Int(rhs)
                absolute += abs(delta)
                squared += delta * delta
            }
            return absolute <= samples.count * 8 && squared <= samples.count * 14 * 14
        }
    }

    static func thumbnail(_ data: Data) -> Data? {
        guard !Task.isCancelled, (1...inputLimit).contains(data.count),
              let source = CGImageSourceCreateWithData(data as CFData,
                  [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int, (1...8192).contains(width),
              let height = props[kCGImagePropertyPixelHeight] as? Int, (1...8192).contains(height)
        else { return nil }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard !Task.isCancelled, let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              image.width <= maxEdge, image.height <= maxEdge else { return nil }
        let result = NSMutableData()
        guard !Task.isCancelled,
              let destination = CGImageDestinationCreateWithData(result, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination), result.length <= 512 * 1024 else { return nil }
        return result as Data
    }
}

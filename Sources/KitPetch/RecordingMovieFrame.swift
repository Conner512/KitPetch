import AVFoundation
import ImageIO

/// The editor uses top-left display pixels after the movie's preferred
/// transform. Keep the display geometry identical in the JPEG fallback,
/// AVFoundation composition and the preview, including portrait tracks.
struct RecordingMovieFrame: Sendable {
    let size: CGSize
    private let transform: CGAffineTransform

    init(naturalSize: CGSize, preferredTransform: CGAffineTransform) throws {
        let display = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        guard !display.isEmpty, display.width.isFinite, display.height.isFinite,
              display.width.rounded() >= 1, display.height.rounded() >= 1,
              display.width <= 4096, display.height <= 4096 else {
            throw RecordingError("无法读取原始视频尺寸。")
        }
        size = CGSize(width: display.width.rounded(), height: display.height.rounded())
        transform = preferredTransform.concatenating(CGAffineTransform(translationX: -display.minX, y: -display.minY))
    }

    func composition(for track: AVAssetTrack, duration: CMTime, edit: RecordingFrameEdit,
                     source: CMFormatDescription? = nil) -> AVVideoComposition {
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        let fit = transform
            .concatenating(CGAffineTransform(translationX: -edit.crop.minX, y: -edit.crop.minY))
            .concatenating(CGAffineTransform(scaleX: edit.outputSize.width / edit.crop.width,
                                             y: edit.outputSize.height / edit.crop.height))
        // AVFoundation's crop is in the input buffer before its transform.
        layer.setCropRectangle(edit.crop.applying(transform.inverted()), at: .zero)
        layer.setTransform(fit, at: .zero)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        instruction.layerInstructions = [layer]
        let composition = AVMutableVideoComposition()
        composition.instructions = [instruction]
        composition.renderSize = edit.outputSize
        composition.frameDuration = CMTime(value: 1, timescale: 30)
        composition.sourceTrackIDForFrameTiming = track.trackID
        // Preserve the source triple across a crop, resize or non-keyframe
        // cut. Older untagged recordings use the recorder's SDR settings.
        func tag(_ key: CFString) -> String? {
            source.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: key) as? String }
        }
        let color = RecordingVideoColor.h264
        composition.colorPrimaries = tag(kCMFormatDescriptionExtension_ColorPrimaries)
            ?? color[AVVideoColorPrimariesKey]
        composition.colorTransferFunction = tag(kCMFormatDescriptionExtension_TransferFunction)
            ?? color[AVVideoTransferFunctionKey]
        composition.colorYCbCrMatrix = tag(kCMFormatDescriptionExtension_YCbCrMatrix)
            ?? color[AVVideoYCbCrMatrixKey]
        return composition
    }

    func jpegFrame(_ sample: CMSampleBuffer) throws -> CGImage {
        let error = RecordingError("无法读取 MOV 画面。")
        guard let block = sample.dataBuffer, block.dataLength > 0 else { throw error }
        let count = block.dataLength
        var data = Data(count: count)
        let copied = data.withUnsafeMutableBytes { buffer in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count, destination: buffer.baseAddress!)
        }
        guard copied == noErr, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw error }
        if transform.isIdentity { return image }
        guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw error }
        // Flip the coordinate system on both sides of the display transform.
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        context.concatenate(transform)
        context.translateBy(x: 0, y: CGFloat(image.height))
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let upright = context.makeImage() else { throw error }
        return upright
    }
}

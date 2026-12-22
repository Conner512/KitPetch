import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

/// SCStream supplies full-range 8-bit sRGB BGRA. Keep the RGB values untouched
/// and let the encoder perform its one RGB-to-video conversion.
enum RecordingVideoColor {
    static let h264: [String: String] = {
        // macOS 14's AVAssetWriter supports Rec.709 output. The tagged sRGB
        // input lets AVFoundation color-match instead of guessing a transfer.
        let transfer: String
        if #available(macOS 15.0, *) { transfer = AVVideoTransferFunction_IEC_sRGB }
        else { transfer = AVVideoTransferFunction_ITU_R_709_2 }
        return [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: transfer,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
    }()

    private static let source: CFDictionary = [
        kCVImageBufferColorPrimariesKey: kCVImageBufferColorPrimaries_ITU_R_709_2,
        kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_sRGB,
        kCVImageBufferYCbCrMatrixKey: kCVImageBufferYCbCrMatrix_ITU_R_709_2
    ] as CFDictionary

    static func sample(_ pixels: CVPixelBuffer, timing: CMSampleTimingInfo) throws -> CMSampleBuffer {
        // The original sample description predates the attachments. Rebuild
        // the wrapper so the writer sees the same tags on both, without
        // copying or redrawing the ScreenCaptureKit surface.
        CVBufferSetAttachments(pixels, source, .shouldPropagate)
        var format: CMVideoFormatDescription?
        var timing = timing
        var sample: CMSampleBuffer?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixels,
                    formatDescriptionOut: &format) == noErr, let format,
              CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixels,
                    formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
              let sample else { throw RecordingError("无法准备视频画面。") }
        return sample
    }
}

/// Prefer H.264 in both containers. A MOV can also carry independent JPEG
/// frames, so the selected region can still be recorded without VideoToolbox.
final class RecordingVideo {
    private let size: RecordingSize
    private let format: RecordingFormat
    private(set) var url: URL
    private var movie: RecordingMovie?
    private var jpeg: MotionJPEG?
    private var firstFrame: CMSampleBuffer?
    private var submitted = 0

    init(url: URL, size: RecordingSize, format: RecordingFormat) throws {
        self.url = url
        self.size = size
        self.format = format
        do {
            movie = try RecordingMovie(url: url, fileType: format == .mov ? .mov : .mp4,
                                       input: RecordingMovie.h264(width: size.width, height: size.height))
        } catch {
            try switchEncoder(after: error)
        }
    }

    private func switchEncoder(after error: Error) throws {
        guard Self.encoderUnavailable(error) else { throw error }
        guard format == .mov else {
            throw NSError(domain: AVFoundationErrorDomain, code: AVError.Code.encoderNotFound.rawValue,
                          userInfo: [NSLocalizedDescriptionKey: "H.264 编码器不可用，请选择 MOV 格式重新录制。",
                                     NSUnderlyingErrorKey: error])
        }
        // Switching after recording has progressed would lose earlier frames.
        guard submitted <= 1, jpeg == nil else { throw error }
        movie?.cancel()
        movie = nil
        url = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".mov")
        let fallback = try MotionJPEG(url: url, size: size)
        jpeg = fallback
        if let firstFrame { try fallback.append(firstFrame, at: .zero) }
        firstFrame = nil
    }

    static func encoderUnavailable(_ error: Error) -> Bool {
        var cause: NSError? = error as NSError
        while let current = cause {
            if current.domain == NSOSStatusErrorDomain,
               [kVTInvalidSessionErr, kVTCouldNotCreateInstanceErr, kVTCouldNotFindVideoEncoderErr,
                kVTVideoEncoderMalfunctionErr, kVTVideoEncoderNotAvailableNowErr].contains(where: { Int($0) == current.code }) { return true }
            if current.domain == AVFoundationErrorDomain,
               [AVError.Code.encoderNotFound, .encoderTemporarilyUnavailable].contains(where: { $0.rawValue == current.code }) {
                return true
            }
            cause = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    @discardableResult
    func append(_ sample: CMSampleBuffer, at time: CMTime, resumed: Bool = false) throws -> Bool {
        if let movie {
            do {
                guard try movie.append(sample, at: time) else { return false }
                submitted += 1
                firstFrame = submitted == 1 ? sample : nil
                return true
            } catch { try switchEncoder(after: error) }
        }
        return try jpeg?.append(sample, at: time, resumed: resumed) ?? false
    }

    func finish(at time: CMTime, completion: @escaping (Result<Void, Error>) -> Void) throws {
        if let movie {
            do {
                try movie.finish(at: time, completion: completion)
                return
            } catch { try switchEncoder(after: error) }
        }
        guard let jpeg else { throw RecordingError("未收到可保存的画面。") }
        try jpeg.movie.finish(at: time, completion: completion)
    }

    func cancel() {
        firstFrame = nil
        movie?.cancel()
        jpeg?.movie.cancel()
    }
}

final class MotionJPEG {
    let movie: RecordingMovie
    private let format: CMVideoFormatDescription
    private let width: Int
    private let height: Int
    private var lastTime: CMTime?
    private static let interval = CMTime(value: 1, timescale: 10)

    init(url: URL, size: RecordingSize) throws {
        // RecordingSize already limits the capture. Keep every source pixel
        // and bound software JPEG encoding with the 10 fps interval above.
        width = size.width
        height = size.height
        format = try Self.description(width: width, height: height)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        movie = try RecordingMovie(url: url, fileType: .mov, input: input)
    }

    static func description(width: Int, height: Int) throws -> CMVideoFormatDescription {
        // ImageIO's JPEG uses full-range YCbCr with the JPEG/601 matrix,
        // even for high-resolution images. The RGB profile is still sRGB.
        let color: [CFString: Any] = [
            kCMFormatDescriptionExtension_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_709_2,
            kCMFormatDescriptionExtension_TransferFunction: kCMFormatDescriptionTransferFunction_sRGB,
            kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_601_4,
            kCMFormatDescriptionExtension_FullRangeVideo: true
        ]
        var description: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, codecType: kCMVideoCodecType_JPEG,
            width: Int32(width), height: Int32(height), extensions: color as CFDictionary, formatDescriptionOut: &description)
        guard status == noErr, let description else { throw RecordingError("无法创建 MOV 格式。") }
        return description
    }

    @discardableResult
    func append(_ sample: CMSampleBuffer, at time: CMTime, resumed: Bool = false) throws -> Bool {
        if !resumed, let lastTime, time - lastTime < Self.interval { return false }
        guard let pixels = sample.imageBuffer else { throw RecordingError("未收到 MOV 画面。") }
        let timing = CMSampleTimingInfo(duration: Self.interval, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        let compressed = try Self.sample(data: encode(pixels), format: format, timing: timing)
        guard try movie.append(compressed, at: time) else { return false }
        lastTime = time
        return true
    }

    static func sample(data: NSData, format: CMVideoFormatDescription, timing: CMSampleTimingInfo) throws -> CMSampleBuffer {
        var count = data.length
        var buffer: CMBlockBuffer?
        let status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: count, flags: 0, blockBufferOut: &buffer)
        guard status == noErr, let buffer,
              CMBlockBufferReplaceDataBytes(with: data.bytes, blockBuffer: buffer,
                                            offsetIntoDestination: 0, dataLength: count) == noErr else {
            throw RecordingError("无法创建 MOV 帧缓冲区。")
        }
        var timing = timing
        var compressed: CMSampleBuffer?
        let result = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: buffer, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
            sampleSizeArray: &count, sampleBufferOut: &compressed)
        guard result == noErr, let compressed else { throw RecordingError("无法封装 MOV 画面。") }
        return compressed
    }

    private func encode(_ pixels: CVPixelBuffer) throws -> NSData {
        let w = CVPixelBufferGetWidth(pixels), h = CVPixelBufferGetHeight(pixels)
        let error = RecordingError("无法编码 MOV 画面。")
        guard CVPixelBufferGetPixelFormatType(pixels) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess else { throw error }
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        let bitmap = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        guard let base = CVPixelBufferGetBaseAddress(pixels), let space = CGColorSpace(name: CGColorSpace.sRGB),
              let source = CGContext(data: base, width: w, height: h, bitsPerComponent: 8,
                                     bytesPerRow: CVPixelBufferGetBytesPerRow(pixels), space: space, bitmapInfo: bitmap),
              var image = source.makeImage() else { throw error }
        if w != width || h != height {
            guard let scaled = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                         bytesPerRow: 0, space: space, bitmapInfo: bitmap) else { throw error }
            scaled.interpolationQuality = .high
            scaled.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let resized = scaled.makeImage() else { throw error }
            image = resized
        }
        return try Self.encode(image)
    }

    static func encode(_ image: CGImage) throws -> NSData {
        let data = NSMutableData()
        let error = RecordingError("无法编码 MOV 画面。")
        guard let encoder = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw error }
        CGImageDestinationAddImage(encoder, image, [kCGImageDestinationLossyCompressionQuality: 0.97] as CFDictionary)
        guard CGImageDestinationFinalize(encoder) else { throw error }
        return data
    }
}

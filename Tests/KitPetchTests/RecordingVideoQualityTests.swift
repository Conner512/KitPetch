import AVFoundation
import XCTest
@testable import KitPetch

final class RecordingVideoQualityTests: XCTestCase {
    func testScreenEncoderColorAndBitrateAtCommonSizes() throws {
        let url = temporaryMovie()
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        for (width, height, rate) in [(640, 360, 4_000_000), (1920, 1080, 20_736_000),
                                     (2160, 3840, 82_944_000), (4096, 2304, 85_000_000)] {
            let input = RecordingMovie.h264(width: width, height: height)
            let settings = try XCTUnwrap(input.outputSettings)
            XCTAssertTrue(writer.canApply(outputSettings: settings, forMediaType: .video))
            XCTAssertEqual(settings[AVVideoWidthKey] as? Int, width)
            XCTAssertEqual(settings[AVVideoHeightKey] as? Int, height)
            let color = try XCTUnwrap(settings[AVVideoColorPropertiesKey] as? [String: String])
            XCTAssertEqual(color[AVVideoColorPrimariesKey], AVVideoColorPrimaries_ITU_R_709_2)
            XCTAssertEqual(color[AVVideoYCbCrMatrixKey], AVVideoYCbCrMatrix_ITU_R_709_2)
            if #available(macOS 15.0, *) {
                XCTAssertEqual(color[AVVideoTransferFunctionKey], AVVideoTransferFunction_IEC_sRGB)
            } else {
                XCTAssertEqual(color[AVVideoTransferFunctionKey], AVVideoTransferFunction_ITU_R_709_2)
            }
            let compression = try XCTUnwrap(settings[AVVideoCompressionPropertiesKey] as? [String: Any])
            XCTAssertEqual(compression[AVVideoAverageBitRateKey] as? Int, rate)
            XCTAssertEqual(compression[AVVideoExpectedSourceFrameRateKey] as? Int, 30)
            XCTAssertEqual(compression[AVVideoAllowFrameReorderingKey] as? Bool, false)
            XCTAssertEqual(compression[AVVideoProfileLevelKey] as? String, AVVideoProfileLevelH264HighAutoLevel)
        }
    }

    private func temporaryMovie() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    // Include video-range endpoints alongside true black and white. A second
    // range conversion or a wrong transfer function will shift these values.
    private let swatches: [UInt32] = [0xff000000, 0xff101010, 0xff303030, 0xff808080,
        0xffc0c0c0, 0xffebebeb, 0xffffffff, 0xff184bc8, 0xffb63c29, 0xff39c042]

    private func chart(_ size: RecordingSize) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, size.width, size.height, kCVPixelFormatType_32BGRA,
                                           nil, &buffer), noErr)
        let pixels = try XCTUnwrap(buffer)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(pixels, []), noErr)
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels))
        let stride = CVPixelBufferGetBytesPerRow(pixels)
        let row = base.assumingMemoryBound(to: UInt32.self)
        for x in 0..<size.width {
            // Single-pixel black and white strokes after the color patches.
            row[x] = x / 32 < swatches.count ? swatches[x / 32] : (x % 2 == 0 ? 0xff000000 : 0xffffffff)
        }
        for y in 1..<size.height { memcpy(base.advanced(by: stride * y), base, size.width * 4) }
        return pixels
    }

    private func check(_ image: CGImage, swatchWidth: Int) throws {
        guard image.width >= swatches.count * swatchWidth, swatchWidth != 32 || image.width >= 528
        else { return XCTFail("Movie poster is unexpectedly small") }
        XCTAssertEqual(image.bitsPerComponent, 8)
        let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: 0, space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let data = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        for (index, rgb) in swatches.enumerated() {
            let x = index * swatchWidth + swatchWidth / 2
            for channel in 0..<3 {
                let expected = Int((rgb >> (8 * (2 - channel))) & 0xff)
                XCTAssertEqual(Int(data[x * 4 + channel]), expected, accuracy: 4)
            }
        }
        if swatchWidth == 32 {
            for x in 512..<528 {
                XCTAssertEqual(Int(data[x * 4]), x % 2 == 0 ? 0 : 255, accuracy: 4)
            }
        }
    }

    func testTaggedSourcePreservesPixelsAndJPEGExportKeepsLevelsAndFineStrokes() async throws {
        let size = try RecordingSize(points: CGSize(width: 3840, height: 64), scale: 1, format: .mov)
        let pixels = try chart(size)
        let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
                                         presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        let sample = try RecordingVideoColor.sample(pixels, timing: timing)
        XCTAssertTrue(sample.imageBuffer === pixels)
        let rgb = try XCTUnwrap(sample.formatDescription)
        XCTAssertEqual(CMFormatDescriptionGetExtension(rgb, extensionKey: kCMFormatDescriptionExtension_TransferFunction)
                       as? String, kCVImageBufferTransferFunction_sRGB as String)
        let url = temporaryMovie()
        let jpeg = try MotionJPEG(url: url, size: size)
        try jpeg.append(sample, at: .zero)
        try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
            do {
                try jpeg.movie.finish(at: CMTime(value: 1, timescale: 1)) { completion.resume(with: $0) }
            } catch { completion.resume(throwing: error) }
        }
        let clip = try await RecordingClip.load(url: url, format: .mov)
        XCTAssertEqual(clip.poster.width, 3840)
        try check(clip.poster, swatchWidth: 32)
        let edit = RecordingFrameEdit(sourceSize: clip.size, crop: CGRect(x: 0, y: 0, width: 512, height: 64),
                                      outputSize: CGSize(width: 256, height: 32))
        let output = temporaryMovie()
        try await clip.export(range: 0.1...0.8, frameEdit: edit, to: output)
        let saved = try await RecordingClip.load(url: output, format: .mov)
        XCTAssertEqual(saved.size, edit.outputSize)
        try check(saved.poster, swatchWidth: 16)
        for movie in [url, output] {
            let tracks = try await AVURLAsset(url: movie).loadTracks(withMediaType: .video)
            let formats = try await XCTUnwrap(tracks.first).load(.formatDescriptions)
            let jpeg = try XCTUnwrap(formats.first)
            XCTAssertEqual(jpeg.mediaSubType.rawValue, kCMVideoCodecType_JPEG)
            XCTAssertEqual(CMFormatDescriptionGetExtension(jpeg, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries)
                           as? String, AVVideoColorPrimaries_ITU_R_709_2)
            XCTAssertEqual(CMFormatDescriptionGetExtension(jpeg, extensionKey: kCMFormatDescriptionExtension_TransferFunction)
                           as? String, kCVImageBufferTransferFunction_sRGB as String)
            XCTAssertEqual(CMFormatDescriptionGetExtension(jpeg, extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix)
                           as? String, AVVideoYCbCrMatrix_ITU_R_601_4)
        }
    }
}

import AVFoundation
import ScreenCaptureKit
import XCTest
@testable import KitPetch

final class MotionJPEGTests: XCTestCase {
    private func frame(_ color: UInt32, at time: Int64, size: RecordingSize) throws -> CMSampleBuffer {
        var pixels: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, size.width, size.height,
                                           kCVPixelFormatType_32BGRA, nil, &pixels), noErr)
        let buffer = try XCTUnwrap(pixels)
        CVPixelBufferLockBaseAddress(buffer, [])
        let address = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt32.self)
        address.initialize(repeating: color, count: CVPixelBufferGetDataSize(buffer) / 4)
        CVPixelBufferUnlockBaseAddress(buffer, [])
        var format: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescriptionOut: &format), noErr)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: time, timescale: 10),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescription: try XCTUnwrap(format),
            sampleTiming: &timing, sampleBufferOut: &sample), noErr)
        let result = try XCTUnwrap(sample)
        let attachments = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(result, createIfNecessary: true))
        let dict = try XCTUnwrap((attachments as NSArray).firstObject as? NSMutableDictionary)
        dict[SCStreamFrameInfo.status] = SCFrameStatus.complete.rawValue
        return result
    }

    private func destination() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testMOVUsesAvailableEncoderForRawFrames() async throws {
        let url = try destination()
        let size = try RecordingSize(points: CGSize(width: 640, height: 480), scale: 1, format: .mov)
        let red = try frame(0xffff0000, at: 1, size: size)
        let blue = try frame(0xff0000ff, at: 6, size: size)
        let output = try RecordingOutput(size: size, format: .mov, destination: url) { event in
            XCTFail("Unexpected failure \(event)")
        }
        let start = output.queue.sync {
            let time = ProcessInfo.processInfo.systemUptime
            output.consume(red)
            output.consume(blue)
            return time
        }
        try await output.finish(end: start + 2)
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let duration = try await asset.load(.duration)
        let actual = try await XCTUnwrap(tracks.first).load(.naturalSize)
        XCTAssertEqual(duration.seconds, 2, accuracy: 0.08)
        XCTAssertEqual(actual, CGSize(width: 640, height: 480))
    }

    func testJPEGFallbackPreservesFullRegionAndLimitsFrameRate() async throws {
        let url = try destination()
        let size = try RecordingSize(points: CGSize(width: 2560, height: 1440), scale: 1, format: .mov)
        let jpeg = try MotionJPEG(url: url, size: size)
        let red = try frame(0xffff0000, at: 0, size: size)
        let blue = try frame(0xff0000ff, at: 5, size: size)
        try jpeg.append(red, at: .zero)
        try jpeg.append(blue, at: CMTime(value: 1, timescale: 30))
        try jpeg.append(blue, at: CMTime(value: 1, timescale: 2))
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            do {
                try jpeg.movie.finish(at: CMTime(value: 2, timescale: 1)) { continuation.resume(with: $0) }
            } catch { continuation.resume(throwing: error) }
        }
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let sizeRead = try await track.load(.naturalSize)
        let descriptions = try await track.load(.formatDescriptions)
        XCTAssertEqual(sizeRead, CGSize(width: 2560, height: 1440))
        XCTAssertEqual(try XCTUnwrap(descriptions.first).mediaSubType.rawValue, kCMVideoCodecType_JPEG)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var times: [Double] = []
        while let sample = output.copyNextSampleBuffer() {
            if sample.totalSampleSize > 0 { times.append(sample.presentationTimeStamp.seconds) }
        }
        XCTAssertEqual(times.count, 3)
        XCTAssertEqual(times.prefix(2), [0, 0.5])
    }
}

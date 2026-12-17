import AVFoundation
import ImageIO
import ScreenCaptureKit
import XCTest
@testable import KitPetch

final class RecordingPauseTests: XCTestCase {
    private func stamp(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 600)
    }

    func testPausesAreIdempotentAndDoNotStartTheClockBeforeTheFirstFrame() throws {
        var clock = RecordingTimeline()
        clock.setPaused(true, at: 20)
        XCTAssertNil(clock.accept(stamp(1), displayedAt: 25))
        clock.setPaused(false, at: 35)
        XCTAssertNil(clock.accept(stamp(4), displayedAt: 34.9)) // late from the paused stream
        XCTAssertEqual(clock.accept(stamp(5), displayedAt: 36)?.time, .zero)
        clock.setPaused(true, at: 36.75)
        clock.setPaused(true, at: 37)
        XCTAssertNil(clock.accept(stamp(7), displayedAt: 38))
        XCTAssertEqual(clock.duration(endingAt: 40), stamp(0.75))
        clock.setPaused(false, at: 40.75)
        clock.setPaused(false, at: 41)
        XCTAssertNil(clock.accept(stamp(9.5), displayedAt: nil)) // fallback PTS falls inside pause
        let first = try XCTUnwrap(clock.accept(stamp(10), displayedAt: 41))
        XCTAssertTrue(first.resumed)
        XCTAssertEqual(first.time, stamp(1))
        XCTAssertNil(clock.accept(stamp(10), displayedAt: 41))
        XCTAssertNil(clock.accept(stamp(9.9), displayedAt: 41.01))
        XCTAssertFalse(try XCTUnwrap(clock.accept(stamp(10.2), displayedAt: 41.2)).resumed)
        clock.setPaused(true, at: 41.5)
        clock.setPaused(false, at: 42.5)
        clock.setPaused(true, at: 43.5)
        XCTAssertEqual(clock.duration(endingAt: 110), stamp(2.5))
    }

    private func sample(color: UInt32, seconds: Double) throws -> CMSampleBuffer {
        var surface: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 320, 180, kCVPixelFormatType_32BGRA, nil, &surface), noErr)
        let buffer = try XCTUnwrap(surface)
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt32.self)
        base.initialize(repeating: color, count: CVPixelBufferGetDataSize(buffer) / 4)
        CVPixelBufferUnlockBaseAddress(buffer, [])
        var format: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescriptionOut: &format), noErr)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: stamp(seconds), decodeTimeStamp: .invalid)
        var frame: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescription: try XCTUnwrap(format),
            sampleTiming: &timing, sampleBufferOut: &frame), noErr)
        let result = try XCTUnwrap(frame)
        let attachments = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(result, createIfNecessary: true))
        let dict = try XCTUnwrap((attachments as NSArray).firstObject as? NSMutableDictionary)
        dict[SCStreamFrameInfo.status] = SCFrameStatus.complete.rawValue
        dict[SCStreamFrameInfo.displayTime] = NSNumber(value: CMClockConvertHostTimeToSystemUnits(stamp(seconds)))
        return result
    }

    private func pausedRecording(_ format: RecordingFormat, shortFirstFrame: Bool = false) async throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(format.rawValue)
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        let size = try RecordingSize(points: CGSize(width: 320, height: 180), scale: 1, format: format)
        let output = try RecordingOutput(size: size, format: format, destination: file) { event in
            XCTFail("Unexpected stream event \(event)")
        }
        func emit(_ color: UInt32, at seconds: Double) throws {
            let frame = try sample(color: color, seconds: seconds)
            output.queue.sync { output.consume(frame) }
        }

        // Red and blue are live. Green is visible only during pauses or
        // after Stop, including a delayed callback arriving after Resume.
        let startOfPause = shortFirstFrame ? 10.03 : 10.5
        try emit(0xffff0000, at: 10)
        output.setPaused(true, at: startOfPause)
        try emit(0xff00ff00, at: 11)
        output.setPaused(false, at: startOfPause + 4)
        try emit(0xff00ff00, at: startOfPause + 3.98)
        try emit(0xff0000ff, at: shortFirstFrame ? 14.05 : 15)
        output.setPaused(true, at: 16)
        try emit(0xff00ff00, at: 17)
        output.stopAcceptingFrames()
        output.setPaused(false, at: 18)
        try emit(0xff00ff00, at: 19)
        try await output.finish(end: 25)
        return file
    }

    func testPausedGIFContainsOnlyLiveColorsAndLiveTime() async throws {
        for short in [false, true] {
            let url = try await pausedRecording(.gif, shortFirstFrame: short)
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            XCTAssertEqual(CGImageSourceGetCount(source), 2)
            for i in 0...1 {
                let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, i, nil))
                let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                let rgb = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
                XCTAssertGreaterThan(rgb[i == 0 ? 0 : 2], 200)
                XCTAssertLessThan(rgb[1], 50)
                let meta = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any]
                let gif = meta?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
                let delay = try XCTUnwrap(gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
                let first = short ? 0.05 : 1
                XCTAssertEqual(delay, i == 0 ? first : 2 - first, accuracy: 0.011)
            }
        }
    }

    func testPausedMovieKeepsLastVisibleFrameAndTrimsThePausedTail() async throws {
        let url = try await pausedRecording(.mov)
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        XCTAssertEqual(duration.seconds, 2, accuracy: 0.04)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let reader = try AVAssetReader(asset: asset)
        let input = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first), outputSettings: nil)
        reader.add(input)
        XCTAssertTrue(reader.startReading())
        var frames: [Double] = []
        while let sample = input.copyNextSampleBuffer() {
            if sample.totalSampleSize > 0 { frames.append(sample.presentationTimeStamp.seconds) }
        }
        // One extra frame extends the static blue tail, also on MJPEG fallback.
        XCTAssertEqual(frames.count, 3)
        XCTAssertEqual(frames.prefix(2), [0, 1])
        XCTAssertEqual(try XCTUnwrap(frames.last), 2 - 1.0 / 30, accuracy: 0.005)
    }
}

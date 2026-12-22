import AVFoundation
import ImageIO
import ScreenCaptureKit
import VideoToolbox
import XCTest
@testable import KitPetch

final class RecordingInkOutputTests: XCTestCase {
    private let points = CGSize(width: 160, height: 90)

    private func output(_ format: RecordingFormat, ink: RecordingInkOutput) throws -> (RecordingOutput, URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(format.rawValue)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let size = try RecordingSize(points: points, scale: 2, format: format)
        return (try RecordingOutput(size: size, format: format, destination: url, ink: ink) {
            if case .failed(let error) = $0 { XCTFail(error) }
        }, url)
    }

    private func frame(_ color: UInt32, at seconds: Double) throws -> CMSampleBuffer {
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_32BGRA, nil, &buffer), noErr)
        let pixels = try XCTUnwrap(buffer)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(pixels, []), noErr)
        let address = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)).assumingMemoryBound(to: UInt32.self)
        address.initialize(repeating: color, count: CVPixelBufferGetDataSize(pixels) / 4)
        CVPixelBufferUnlockBaseAddress(pixels, [])
        let stamp = CMTime(seconds: seconds, preferredTimescale: 600)
        let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: stamp, decodeTimeStamp: .invalid)
        let sample = try RecordingVideoColor.sample(pixels, timing: timing)
        let entries = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true))
        let first = try XCTUnwrap((entries as NSArray).firstObject as? NSMutableDictionary)
        first[SCStreamFrameInfo.status] = SCFrameStatus.complete.rawValue
        first[SCStreamFrameInfo.displayTime] = NSNumber(value: CMClockConvertHostTimeToSystemUnits(stamp))
        return sample
    }

    // The drawing uses points, AppKit origin. The raw sample is double size,
    // top-left origin. Clearing must restore the pristine source, not a copy
    // of a previously composited frame.
    private func redMark(_ ink: RecordingInkOutput) {
        ink.publish(size: points, needsSource: true) { context, clean in
            XCTAssertEqual(clean?.width, 320)
            context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 80, height: 45))
        }
    }

    private func redChannel(_ image: CGImage, x: Int, y: Int) throws -> UInt8 {
        let pixel = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
            bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return try XCTUnwrap(context.data).load(as: UInt8.self)
    }

    func testGIFStaticDesktopPaintEraseAndPause() async throws {
        let ink = RecordingInkOutput()
        let (writer, file) = try output(.gif, ink: ink)
        let blue = try frame(0xff0000ff, at: 10)
        let paused = try frame(0xffffffff, at: 11.5)
        XCTAssertNil(ink.sourceImage())
        writer.queue.sync {
            writer.consume(blue)
            redMark(ink)
            writer.refreshInk(at: 10.5)
        }
        let clean = try XCTUnwrap(ink.sourceImage())
        XCTAssertLessThan(try redChannel(clean, x: 112, y: 110), 10)
        writer.setPaused(true, at: 11)
        writer.queue.sync {
            writer.consume(paused)
            ink.publish(size: points, needsSource: false, draw: nil)
            writer.refreshInk(at: 11.5)
        }
        writer.setPaused(false, at: 12)
        writer.queue.sync { writer.refreshInk(at: 12.5) }
        writer.stopAcceptingFrames(end: 13)
        try await writer.finish(end: 13)
        XCTAssertNil(ink.sourceImage())
        let gif = try XCTUnwrap(CGImageSourceCreateWithURL(file as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(gif), 3)
        for i in 0...2 {
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(gif, i, nil))
            XCTAssertEqual(try redChannel(image, x: 112, y: 110), i == 1 ? 255 : 0)
            XCTAssertEqual(try redChannel(image, x: 112, y: 30), 0)
            XCTAssertEqual(try redChannel(image, x: 220, y: 110), 0)
            let attrs = CGImageSourceCopyPropertiesAtIndex(gif, i, nil) as? [CFString: Any]
            let meta = attrs?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let delay = try XCTUnwrap(meta?[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
            XCTAssertEqual(delay, i == 1 ? 1 : 0.5, accuracy: 0.02)
        }
    }

    func testIdleScreenRepaintsWithoutANewScreenSample() async throws {
        let ink = RecordingInkOutput()
        let (writer, _) = try output(.gif, ink: ink)
        let blue = try frame(0xff0000ff, at: ProcessInfo.processInfo.systemUptime - 1)
        writer.queue.sync { writer.consume(blue) }
        let draw = expectation(description: "Annotation scheduled a frame on the output queue")
        ink.publish(size: points, needsSource: false) { _, source in
            XCTAssertNil(source)
            draw.fulfill()
        }
        await fulfillment(of: [draw], timeout: 3)
        await writer.cancel()
        XCTAssertNil(ink.sourceImage())
    }

    func testStopCapturesLastMarkBeforeOverlayDisappears() async throws {
        let ink = RecordingInkOutput()
        let (writer, file) = try output(.gif, ink: ink)
        let blue = try frame(0xff0000ff, at: 10)
        writer.queue.sync {
            writer.consume(blue)
            redMark(ink)
            writer.stopAcceptingFrames(end: 11)
            ink.publish(size: points, needsSource: false, draw: nil)
        }
        try await writer.finish(end: 11)
        let clip = try await RecordingClip.load(url: file, format: .gif)
        let last = try await clip.frame(at: 0.99)
        XCTAssertGreaterThan(try redChannel(last, x: 112, y: 110), 220)
    }

    private func verifyMovie(_ format: RecordingFormat) async throws {
        let ink = RecordingInkOutput()
        let (writer, file) = try output(format, ink: ink)
        let blue = try frame(0xff0000ff, at: 10)
        writer.queue.sync {
            writer.consume(blue)
            redMark(ink)
            writer.refreshInk(at: 10.5)
            ink.publish(size: points, needsSource: false, draw: nil)
            writer.refreshInk(at: 11)
        }
        try await writer.finish(end: 11.5)
        let clip = try await RecordingClip.load(url: file, format: format)
        let annotated = try await clip.frame(at: 0.5)
        let clean = try await clip.frame(at: 1)
        XCTAssertGreaterThan(try redChannel(annotated, x: 112, y: 110), 220)
        XCTAssertLessThan(try redChannel(annotated, x: 220, y: 110), 35)
        XCTAssertLessThan(try redChannel(clean, x: 112, y: 110), 35)
    }

    func testMOVEncodesAndRemovesOverlayOnStillScreen() async throws {
        try await verifyMovie(.mov)
    }

    func testMP4EncodesAndRemovesOverlayOnStillScreen() async throws {
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: 320, height: 180,
            codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        if let session { VTCompressionSessionInvalidate(session) }
        if status == kVTCouldNotFindVideoEncoderErr || status == kVTInvalidSessionErr {
            throw XCTSkip("H.264 unavailable (VideoToolbox \(status))")
        }
        try await verifyMovie(.mp4)
    }
}

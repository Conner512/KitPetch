import AVFoundation
import ImageIO
import ScreenCaptureKit
import VideoToolbox
import XCTest
@testable import KitPetch

final class ScreenRecorderTests: XCTestCase {
    func testRecordingResolutionBounds() throws {
        let native = try RecordingSize(points: CGSize(width: 800, height: 450), scale: 2, format: .mp4)
        XCTAssertEqual(native.width, 1600)
        XCTAssertEqual(native.height, 900)
        let tall = try RecordingSize(points: CGSize(width: 1440, height: 2560), scale: 2, format: .mov)
        XCTAssertEqual(tall.width, 2304)
        XCTAssertEqual(tall.height, 4096)
        let gif = try RecordingSize(points: CGSize(width: 1920, height: 1080), scale: 2, format: .gif)
        XCTAssertEqual(gif.width, 1920)
        XCTAssertEqual(gif.height, 1080)
        XCTAssertThrowsError(try RecordingSize(points: CGSize(width: 320, height: 4), scale: 1, format: .mov))
    }

    func testSystemStopPreservesContentsOnlyForExpectedStreamErrors() {
        let stopped = SCStreamError.Code.userStopped.rawValue
        XCTAssertTrue(RecordingOutput.isSystemStop(NSError(domain: SCStreamErrorDomain, code: stopped)))
        XCTAssertFalse(RecordingOutput.isSystemStop(NSError(domain: NSCocoaErrorDomain, code: stopped)))
        XCTAssertFalse(RecordingOutput.isSystemStop(NSError(domain: SCStreamErrorDomain, code: -1)))
    }

    private func destination(_ name: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder.appendingPathComponent(name)
    }

    private func sample(_ color: UInt32, time: Int64, status: SCFrameStatus = .complete,
                        width: Int = 160, height: Int = 96) throws -> CMSampleBuffer {
        var pixels: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &pixels), 0)
        let buffer = try XCTUnwrap(pixels)
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt32.self)
        for index in 0 ..< CVPixelBufferGetDataSize(buffer) / 4 { base[index] = color }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        var format: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescriptionOut: &format), noErr)
        var frame: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: time, timescale: 10),
                                        decodeTimeStamp: .invalid)
        XCTAssertEqual(CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescription: try XCTUnwrap(format),
            sampleTiming: &timing, sampleBufferOut: &frame), noErr)
        let result = try XCTUnwrap(frame)
        let attachments = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(result, createIfNecessary: true))
        let dict = try XCTUnwrap((attachments as NSArray).firstObject as? NSMutableDictionary)
        dict[SCStreamFrameInfo.status] = status.rawValue
        return result
    }

    private func output(to file: URL) throws -> RecordingOutput {
        let size = try RecordingSize(points: CGSize(width: 160, height: 96), scale: 1, format: .gif)
        return try RecordingOutput(size: size, format: .gif, destination: file) { event in
            XCTFail("Unexpected stream error \(event)")
        }
    }

    func testStreamingGIFReadsBackColorsDimensionsAndRealTiming() async throws {
        let url = try destination("recording.gif")
        let output = try output(to: url)
        let idle = try sample(0xff000000, time: 12, status: .idle)
        let red = try sample(0xffff0000, time: 20)
        let blue = try sample(0xff0000ff, time: 25)
        let start = output.queue.sync {
            output.consume(idle)
            let time = ProcessInfo.processInfo.systemUptime
            output.consume(red)
            output.consume(blue)
            return time
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try await output.finish(end: start + 2)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(source), 2)
        for index in 0 ... 1 {
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, index, nil))
            XCTAssertEqual(image.width, 160)
            XCTAssertEqual(image.height, 96)
            let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                                  space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            let pixel = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            XCTAssertGreaterThan(pixel[index == 0 ? 0 : 2], 200)
            XCTAssertLessThan(pixel[index == 0 ? 2 : 0], 50)
            let attrs = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            let gif = attrs?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let duration = try XCTUnwrap(gif?[kCGImagePropertyGIFDelayTime] as? Double)
            XCTAssertEqual(duration, index == 0 ? 0.5 : 1.5, accuracy: 0.1)
        }
    }

    func testCancelEmptyAndExistingDestinationNeverPublishOrOverwrite() async throws {
        let url = try destination("recording.gif")
        let folder = url.deletingLastPathComponent()
        let aborted = try output(to: url)
        try aborted.queue.sync { aborted.consume(try sample(0xffee0000, time: 0)) }
        await aborted.cancel()
        let empty = try output(to: url)
        do {
            try await empty.finish(end: ProcessInfo.processInfo.systemUptime)
            XCTFail("An empty file must not be published")
        } catch {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        let race = try output(to: url)
        try race.queue.sync { race.consume(try sample(0xffee0000, time: 0)) }
        let existing = Data("existing".utf8)
        try existing.write(to: url)
        do {
            try await race.finish(end: ProcessInfo.processInfo.systemUptime)
            XCTFail("An existing file must never be overwritten")
        } catch {}
        XCTAssertThrowsError(try output(to: url))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [url.lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: url), existing)
    }

    // Exercise the production BGRA → H.264 path on a host with VideoToolbox.
    // Keep the independent muxer test below even on a host without that service.
    func testRawH264WhenSystemEncoderAvailable() async throws {
        for format in [RecordingFormat.mp4, .mov] {
            let url = try destination("test." + format.rawValue)
            let size = try RecordingSize(points: CGSize(width: 640, height: 480), scale: 1, format: format)
            let red = try sample(0xffff0000, time: 1, width: 640, height: 480)
            let blue = try sample(0xff0000ff, time: 6, width: 640, height: 480)
            do {
                let output = try RecordingOutput(size: size, format: format, destination: url) { _ in }
                let start = ProcessInfo.processInfo.systemUptime
                output.queue.sync { output.consume(red); output.consume(blue) }
                try await output.finish(end: start + 2)
            } catch {
                // AVFoundation can wrap a failed VideoToolbox session in
                // encoderNotFound. Inspect the whole chain before checking
                // the same codec at default settings, with no app options.
                var e: NSError? = error as NSError
                var missing = false, invalidSession = false
                while let cause = e {
                    if cause.domain == NSOSStatusErrorDomain, cause.code == Int(kVTInvalidSessionErr) {
                        invalidSession = true
                    }
                    if cause.domain == AVFoundationErrorDomain, cause.code == AVError.Code.encoderNotFound.rawValue {
                        missing = true
                    }
                    e = cause.userInfo[NSUnderlyingErrorKey] as? NSError
                }
                guard missing || invalidSession else { throw error }
                var session: VTCompressionSession?
                let status = VTCompressionSessionCreate(allocator: nil, width: 640, height: 480,
                    codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                    imageBufferAttributes: nil, compressedDataAllocator: nil,
                    outputCallback: nil, refcon: nil, compressionSessionOut: &session)
                if let session { VTCompressionSessionInvalidate(session) }
                if (missing && status == kVTCouldNotFindVideoEncoderErr) ||
                   (invalidSession && status == kVTInvalidSessionErr) {
                    throw XCTSkip("System H.264 encoder unavailable (VideoToolbox \(status))")
                }
                throw error
            }
            let asset = AVURLAsset(url: url)
            let duration = try await asset.load(.duration)
            XCTAssertEqual(duration.seconds, 2, accuracy: 0.12)
            let videos = try await asset.loadTracks(withMediaType: .video)
            let actual = try await XCTUnwrap(videos.first).load(.naturalSize)
            XCTAssertEqual(actual, CGSize(width: 640, height: 480))
        }
    }

    func testH264ContainersKeepStaticTailAndNoAudio() async throws {
        let source = try ColorFrames()
        for format in [AVFileType.mp4, AVFileType.mov] {
            let url = try destination(format == .mp4 ? "video.mp4" : "video.mov")
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: source.format)
            let writer = try RecordingMovie(url: url, fileType: format, input: input)
            try writer.append(source.frame(blue: true), at: .zero)
            try writer.append(source.frame(blue: false), at: CMTime(value: 1, timescale: 2))
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                do {
                    try writer.finish(at: CMTime(value: 2, timescale: 1)) { continuation.resume(with: $0) }
                } catch { continuation.resume(throwing: error) }
            }
            let asset = AVURLAsset(url: url)
            let video = try await asset.loadTracks(withMediaType: .video)
            let audio = try await asset.loadTracks(withMediaType: .audio)
            let duration = try await asset.load(.duration)
            let size = try await XCTUnwrap(video.first).load(.naturalSize)
            XCTAssertEqual(video.count, 1)
            XCTAssertTrue(audio.isEmpty)
            XCTAssertEqual(duration.seconds, 2, accuracy: 0.05)
            XCTAssertEqual(size, CGSize(width: 160, height: 96))
        }
    }
}

// Two synthetic solid colors, 160 x 96. Each frame is a self-contained H.264 IDR.
// Pre-encoded frames exercise the real muxer even when no hardware encoder is available.
private struct ColorFrames {
    let format: CMVideoFormatDescription
    init() throws {
        let sps = Data(base64Encoded: "Z2QQCqy4UbYCIAAAAwAgAAADAoCA")!
        let pps = Data(base64Encoded: "aO4PLIs=")!
        var description: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { a in
            pps.withUnsafeBytes { b in
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: 2,
                    parameterSetPointers: [a.bindMemory(to: UInt8.self).baseAddress!, b.bindMemory(to: UInt8.self).baseAddress!],
                    parameterSetSizes: [sps.count, pps.count], nalUnitHeaderLength: 4, formatDescriptionOut: &description)
            }
        }
        guard status == 0, let description else { throw RecordingError("Invalid synthetic H.264 format") }
        format = description
    }

    func frame(blue: Bool) throws -> CMSampleBuffer {
        let first = "ZYiEBL/+6Mn8yyq5BdQzKWWtGlpxzCPR0w6vUco+Q2riUyd9khRleSt1VbJAZcABgwWpXQ=="
        let second = "ZYiEBL/+6Mn8yyjgF1DezRgWhBpxzCPR0w6vUco+Q2riUyd9khRleSt1VbJAZcABgwWpXQ=="
        let idr = Data(base64Encoded: blue ? first : second)!
        let bytes = Data([0, 0, 0, UInt8(idr.count)]) + idr
        var size = bytes.count
        var buffer: CMBlockBuffer?
        let status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: size,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: size, flags: 0, blockBufferOut: &buffer)
        guard status == 0, let buffer else { throw RecordingError("Invalid block buffer") }
        let copied = bytes.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: buffer,
                                          offsetIntoDestination: 0, dataLength: size)
        }
        guard copied == 0 else { throw RecordingError("Cannot fill block buffer") }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 10),
                                       presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        let created = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: buffer, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
            sampleSizeArray: &size, sampleBufferOut: &sample)
        guard created == 0, let sample else { throw RecordingError("Invalid sample buffer") }
        return sample
    }
}

import AVFoundation
import ScreenCaptureKit
import XCTest
@testable import KitPetch

/// Drive the real output queue with synthetic SC attachments. No desktop,
/// microphones or permissions needed. KITPETCH_LOAD=1 exercises ten minutes
/// of timestamps at the recording resolution chosen for a Retina 5K screen.
final class RecordingLoadTests: XCTestCase {
    private func surface(_ size: RecordingSize, _ color: UInt32) throws -> CVPixelBuffer {
        var raw: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, size.width, size.height, kCVPixelFormatType_32BGRA, nil, &raw), 0)
        let buffer = try XCTUnwrap(raw)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), 0)
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt32.self)
        base.initialize(repeating: color, count: CVPixelBufferGetDataSize(buffer) / 4)
        return buffer
    }

    func testMovieQueueDurationAndMonotonicReadback() async throws {
        let extended = ProcessInfo.processInfo.environment["KITPETCH_LOAD"] == "1"
        let duration = extended ? 600 : 2
        let size = try RecordingSize(points: extended ? CGSize(width: 2560, height: 1440) : CGSize(width: 160, height: 90),
                                     scale: 2, format: .mov)
        if extended { XCTAssertEqual(size.pixels, CGSize(width: 4096, height: 2304)) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: file) }
        let output = try RecordingOutput(size: size, format: .mov, destination: file) { XCTFail("Unexpected \($0)") }
        let samples = try [surface(size, 0xff337788), surface(size, 0xffaa5522)]
        let started = ProcessInfo.processInfo.systemUptime
        for i in 0..<(30 * duration) {
            try autoreleasepool {
                let pts = CMTime(value: Int64(i + 300), timescale: 30)
                let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
                                                presentationTimeStamp: pts, decodeTimeStamp: .invalid)
                let frame = try RecordingVideoColor.sample(samples[(i / 15) % 2], timing: timing)
                let entries = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(frame, createIfNecessary: true))
                let info = try XCTUnwrap((entries as NSArray).firstObject as? NSMutableDictionary)
                info[SCStreamFrameInfo.status] = SCFrameStatus.complete.rawValue
                info[SCStreamFrameInfo.displayTime] = NSNumber(value: CMClockConvertHostTimeToSystemUnits(pts))
                output.queue.sync { output.consume(frame) }
            }
        }
        output.stopAcceptingFrames(end: Double(duration + 10))
        try await output.finish(end: Double(duration + 10))
        let asset = AVURLAsset(url: file)
        let seconds = try await asset.load(.duration).seconds
        XCTAssertEqual(seconds, Double(duration), accuracy: 0.04)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let pixels = try await track.load(.naturalSize)
        XCTAssertEqual(pixels, size.pixels)
        let reader = try AVAssetReader(asset: asset)
        let input = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(input)
        XCTAssertTrue(reader.startReading())
        var last = -1.0, frames = 0
        while let frame = input.copyNextSampleBuffer() {
            if frame.totalSampleSize == 0 { continue }
            let time = frame.presentationTimeStamp.seconds
            XCTAssertGreaterThan(time, last)
            if frames == 0 { XCTAssertEqual(time, 0, accuracy: 0.001) }
            last = time
            frames += 1
        }
        XCTAssertEqual(reader.status, .completed)
        XCTAssertGreaterThan(last, seconds - 0.11)
        XCTAssertGreaterThan(frames, duration * 5)
        print("MOV load \(size.width)x\(size.height) input=\(duration * 30) read=\(frames) duration=\(seconds) elapsed=\(ProcessInfo.processInfo.systemUptime - started)")
    }
}

import AppKit
import AVFoundation
import XCTest
@testable import KitPetch

// Repeat on the two source packages with the same sRGB, opaque input raster.
// Values refer to synthetic pixels, not to an arbitrary real display.
final class QualityProbeTests: XCTestCase {
    private func buffer(width: Int, height: Int, pattern: (Int, Int) -> UInt32) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pb), noErr)
        let p = try XCTUnwrap(pb)
        CVPixelBufferLockBaseAddress(p, [])
        defer { CVPixelBufferUnlockBaseAddress(p, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(p))
        for y in 0..<height {
            let row = base.advanced(by: CVPixelBufferGetBytesPerRow(p) * y).assumingMemoryBound(to: UInt32.self)
            for x in 0..<width { row[x] = pattern(x,y) }
        }
        return p
    }

    private func pixels(_ img: CGImage) throws -> [UInt8] {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: img.width, height: img.height, bitsPerComponent: 8,
            bytesPerRow: img.width * 4, space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.interpolationQuality = .none
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
        return Array(UnsafeBufferPointer(start: try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self),
                                         count: img.width * img.height * 4))
    }

    func testMediaRaster() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let native = try RecordingSize(points: CGSize(width: 1280, height: 720), scale: 2, format: .mov)
        let movie = folder.appendingPathComponent("test.mov")
        let source = try buffer(width: native.width, height: native.height) { x,y in
            x % 2 == 0 ? 0xff000000 : 0xffffffff
        }
        var format: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: source,
                                                                    formatDescriptionOut: &format), noErr)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: source,
            formatDescription: try XCTUnwrap(format), sampleTiming: &timing, sampleBufferOut: &sample), noErr)
        let mjpeg = try MotionJPEG(url: movie, size: native)
        try mjpeg.append(XCTUnwrap(sample), at: .zero)
        let end = CMTime(value: 1, timescale: 1)
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            do { try mjpeg.movie.finish(at: end) { c.resume(with: $0) } }
            catch { c.resume(throwing: error) }
        }
        let clip = try await RecordingClip.load(url: movie, format: .mov)
        let data = try pixels(clip.poster)
        let row = (0..<clip.poster.width).map { Int(data[4 * $0]) }
        print("QA motionJPEG 2560x1440: \(clip.size) min=\(row.min()!) max=\(row.max()!)")
        XCTAssertEqual(clip.size, CGSize(width: 2560, height: 1440))
        XCTAssertEqual(clip.poster.width, 2560)
        // Sample every column, not just the darkest and brightest values.
        XCTAssertTrue(row.enumerated().allSatisfy { $0.offset.isMultiple(of: 2) ? $0.element <= 4 : $0.element >= 251 })
        let size = try RecordingSize(points: CGSize(width: 960, height: 540), scale: 2, format: .gif)
        let gifURL = folder.appendingPathComponent("ramp.gif")
        let encoder = try RecordingGIF(url: gifURL, width: size.width, height: size.height)
        let rgb = try buffer(width: size.width, height: size.height) { x,y in
            0xff000000 | (UInt32(x * 256 / size.width) * 0x10101)
        }
        try encoder.append(rgb, at: .zero)
        try encoder.finish(at: end)
        let gif = try await RecordingClip.load(url: gifURL, format: .gif)
        let rgba = try pixels(gif.poster)
        var distinct = Set<Int>(), worst = 0
        for x in 0..<size.width {
            let n = Int(rgba[4*x])
            distinct.insert(n)
            worst = max(worst, abs(n - x * 256 / size.width))
        }
        XCTAssertEqual(gif.size, CGSize(width: 1920, height: 1080))
        XCTAssertEqual(distinct.count, 256)
        XCTAssertEqual(worst, 0)
        print("QA GIF 1920x1080: \(gif.size) distinctGrey=\(distinct.count) maxError=\(worst)")
    }
}

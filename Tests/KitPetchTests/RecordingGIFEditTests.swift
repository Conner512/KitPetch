import AVFoundation
import XCTest
@testable import KitPetch

final class RecordingGIFEditTests: XCTestCase {
    /// Left half is dark, top-right changes red → green → blue, bottom-right
    /// stays yellow. This exposes flipped crops and sampling the wrong frame.
    private func fixture() async throws -> RecordingClip {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("original.gif")
        let writer = try RecordingGIF(url: url, width: 96, height: 64)
        let colors: [UInt32] = [0xffff0000, 0xff00ff00, 0xff0000ff]
        for (tick, color) in zip([0, 23, 70], colors) {
            var buffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, 96, 64, kCVPixelFormatType_32BGRA, nil, &buffer), noErr)
            let pixels = try XCTUnwrap(buffer)
            XCTAssertEqual(CVPixelBufferLockBaseAddress(pixels, []), kCVReturnSuccess)
            let address = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels))
            for y in 0..<64 {
                let row = address.advanced(by: y * CVPixelBufferGetBytesPerRow(pixels))
                    .assumingMemoryBound(to: UInt32.self)
                row.initialize(repeating: 0xff000000, count: 48)
                row.advanced(by: 48).initialize(repeating: y < 32 ? color : 0xffffff00, count: 48)
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            try writer.append(pixels, at: CMTime(value: Int64(tick), timescale: 100))
        }
        try writer.finish(at: CMTime(value: 120, timescale: 100))
        return try await RecordingClip.load(url: url, format: .gif)
    }

    private func assertColor(_ image: CGImage, x: Int, y: Int, rgb: [Int]) throws {
        let sample = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
            bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let pixel = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
        for i in 0..<3 { XCTAssertEqual(Int(pixel[i]), rgb[i], accuracy: 12) }
    }

    func testCropScaleAndTrimPreserveShortEdgesAndLoop() async throws {
        let source = try await fixture()
        let original = try Data(contentsOf: source.url)
        let output = source.url.deletingLastPathComponent().appendingPathComponent("edited.gif")
        let edit = RecordingFrameEdit(sourceSize: source.size, crop: CGRect(x: 48, y: 0, width: 48, height: 32),
                                      outputSize: CGSize(width: 24, height: 16))
        try await source.export(range: 0.22...0.71, frameEdit: edit, to: output)
        let clip = try await RecordingClip.load(url: output, format: .gif)
        XCTAssertEqual(clip.size, edit.outputSize)
        XCTAssertEqual(clip.duration, 0.49, accuracy: 0.0001)
        try assertColor(clip.poster, x: 12, y: 8, rgb: [255, 0, 0])
        for time in [0.01, 0.47] {
            try assertColor(try await clip.frame(at: time), x: 12, y: 8, rgb: [0, 255, 0])
        }
        try assertColor(try await clip.frame(at: 0.48), x: 12, y: 8, rgb: [0, 0, 255])
        XCTAssertNotNil(try Data(contentsOf: output).range(of: Data("NETSCAPE2.0".utf8)))
        XCTAssertEqual(try Data(contentsOf: source.url), original)
    }

    func testFullDurationResizeAndOddPixelCrop() async throws {
        let source = try await fixture()
        let dir = source.url.deletingLastPathComponent()
        let resized = dir.appendingPathComponent("smaller.gif")
        let scale = RecordingFrameEdit(sourceSize: source.size, outputSize: CGSize(width: 48, height: 32))
        try await source.export(range: source.fullRange, frameEdit: scale, to: resized)
        let small = try await RecordingClip.load(url: resized, format: .gif)
        XCTAssertEqual(small.size, scale.outputSize)
        XCTAssertEqual(small.duration, source.duration)
        try assertColor(small.poster, x: 8, y: 7, rgb: [0, 0, 0])
        try assertColor(small.poster, x: 36, y: 7, rgb: [255, 0, 0])
        try assertColor(small.poster, x: 36, y: 24, rgb: [255, 255, 0])

        let cropped = dir.appendingPathComponent("bottom.gif")
        let crop = RecordingFrameEdit(sourceSize: source.size, crop: CGRect(x: 49, y: 33, width: 47, height: 31))
        try await source.export(range: 0.76...0.99, frameEdit: crop, to: cropped)
        let bottom = try await RecordingClip.load(url: cropped, format: .gif)
        XCTAssertEqual(bottom.size, crop.crop.size)
        XCTAssertEqual(bottom.duration, 0.23, accuracy: 0.0001)
        try assertColor(bottom.poster, x: 23, y: 15, rgb: [255, 255, 0])
    }

    func testResetCopiesOriginalAndInvalidEditCannotReplaceIt() async throws {
        let source = try await fixture()
        let output = source.url.deletingLastPathComponent().appendingPathComponent("copy.gif")
        let original = try Data(contentsOf: source.url)
        try await source.export(range: source.fullRange, frameEdit: RecordingFrameEdit(sourceSize: source.size),
                                to: output)
        XCTAssertEqual(try Data(contentsOf: output), original)
        let outside = RecordingFrameEdit(sourceSize: source.size, crop: CGRect(x: 60, y: 0, width: 48, height: 32))
        do {
            try await source.export(range: source.fullRange, frameEdit: outside, to: output, replacingExisting: true)
            XCTFail("An out-of-bounds crop must not replace an existing file")
        } catch is RecordingError {}
        XCTAssertEqual(try Data(contentsOf: output), original)
        XCTAssertEqual(try Data(contentsOf: source.url), original)
    }
}

import AVFoundation
import ImageIO
import XCTest
@testable import KitPetch

final class RecordingGIFQualityTests: XCTestCase {
    /// Use ImageIO as a separate decoder. Return packed RGB pixels in row order.
    private func roundTrip(width: Int, height: Int, rgb: [UInt32]) throws -> [UInt32] {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("frame.gif")
        let gif = try RecordingGIF(url: file, width: width, height: height)
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer), noErr)
        let frame = try XCTUnwrap(buffer)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(frame, []), kCVReturnSuccess)
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(frame))
        for y in 0..<height {
            let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(frame)).assumingMemoryBound(to: UInt32.self)
            for x in 0..<width { row[x] = rgb[y * width + x] | 0xff00_0000 }
        }
        CVPixelBufferUnlockBaseAddress(frame, [])
        try gif.append(frame, at: .zero)
        try gif.finish(at: CMTime(value: 1, timescale: 1))
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(file as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, width)
        XCTAssertEqual(image.height, height)
        let bitmap = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        let sRGB = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: sRGB, bitmapInfo: bitmap))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt32.self)
        return withExtendedLifetime(ctx) { (0..<(width * height)).map { pixels[$0] & 0x00ff_ffff } }
    }

    func testFullGrayscaleStaircaseAndOnePixelStrokesRemainExact() throws {
        let gray = (0..<256).map { UInt32($0) * 0x010101 }
        let lines = (0..<256).map { $0.isMultiple(of: 2) ? UInt32(0xfafafa) : UInt32(0xffffff) }
        let input = gray + lines + gray.reversed()
        XCTAssertEqual(try roundTrip(width: 256, height: 3, rgb: input), input)
    }

    func testPaletteBoundariesAndDictionaryResets() throws {
        XCTAssertEqual(try roundTrip(width: 1, height: 1, rgb: [0x12ab9f]), [0x12ab9f])
        var seed: UInt64 = 16
        for colors in [2, 3, 4, 5, 8, 9, 16, 17, 32, 33, 64, 65, 128, 129, 255, 256] {
            let input = (0..<(173 * 127)).map { _ -> UInt32 in
                seed = seed &* 6_364_136_223_846_793_005 &+ 1
                let index = UInt32(seed >> 32) % UInt32(colors)
                return index << 16 | (255 - index) << 8 | (index * 13 & 255)
            }
            let output = try roundTrip(width: 173, height: 127, rgb: input)
            XCTAssertTrue(output == input, "Color count \(colors)")
        }
    }

    func testComplexGradientPreservesLightAndDarkUIAndAvoidsBrightnessBias() throws {
        var input = [UInt32]()
        for y in 0..<128 {
            for x in 0..<256 {
                if x < 24 { input.append(x.isMultiple(of: 2) ? 0xfcfcfc : 0x101010) }
                else { input.append(UInt32(x << 16 | y << 9 | (x / 2 + y))) }
            }
        }
        let output = try roundTrip(width: 256, height: 128, rgb: input)
        var signed = 0, absolute = 0
        for i in input.indices {
            for shift in [16, 8, 0] {
                let error = Int(output[i] >> shift & 255) - Int(input[i] >> shift & 255)
                if i % 256 < 24 { XCTAssertLessThanOrEqual(abs(error), 1) }
                signed += error
                absolute += abs(error)
            }
        }
        XCTAssertLessThan(abs(Double(signed)) / Double(input.count * 3), 0.3)
        XCTAssertLessThan(Double(absolute) / Double(input.count * 3), 5)
    }
}

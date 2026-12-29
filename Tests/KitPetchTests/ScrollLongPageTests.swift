import CoreGraphics
import Foundation
import ImageIO
import XCTest
import UniformTypeIdentifiers
@testable import KitPetch

final class ScrollLongPageTests: XCTestCase {
    // Unique horizontal bands make a missing line detectable even near the
    // 30,000 px limit. Generate each viewport independently, never a second
    // full-size document. The two halves have different colors and widths.
    private func fill(_ start: UnsafeMutableRawPointer, width: Int, row: Int) {
        var color = UInt32(row) &* 0x93e7ad | 0xff000000
        let seam = width / 3
        memset_pattern4(start, &color, seam * 4)
        color ^= 0x007fb339
        memset_pattern4(start.advanced(by: seam * 4), &color, (width - seam) * 4)
    }

    private func frame(top: Int, width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.displayP3)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let pixels = try XCTUnwrap(context.data)
        for i in 0..<height {
            fill(pixels.advanced(by: i * width * 4), width: width, row: top + i)
        }
        return try XCTUnwrap(context.makeImage())
    }

    private func verify(_ image: CGImage, width: Int, height: Int) throws {
        XCTAssertEqual(image.colorSpace?.name, CGColorSpace.displayP3)
        guard image.width == width, image.height == height, image.bytesPerRow == width * 4 else {
            return XCTFail("Unexpected output dimensions or stride")
        }
        let data = try XCTUnwrap(image.dataProvider?.data)
        let expected = UnsafeMutableRawPointer.allocate(byteCount: width * 4, alignment: 16)
        defer { expected.deallocate() }
        try withExtendedLifetime(data) {
            let actual = try XCTUnwrap(CFDataGetBytePtr(data))
            for y in 0..<height {
                fill(expected, width: width, row: y)
                if memcmp(expected, actual.advanced(by: y * width * 4), width * 4) != 0 {
                    return XCTFail("Pixel mismatch at row \(y)")
                }
            }
        }
    }

    func testWorkerKeepsClipboardPNGIndependentOfSelectedFileFormat() async throws {
        let worker = ScrollAssembler()
        let image = try frame(top: 0, width: 640, height: 480)
        for format in StillFormat.allCases {
            let prepared = await worker.encode(image, scale: 2, format: format)
            XCTAssertEqual(prepared.format, format)
            let png = try XCTUnwrap(prepared.png)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
            XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.png.identifier)
            if format == .heic && prepared.file == nil {
                // A missing HEIC encoder falls back to this PNG. Don't
                // waive an error if the host can encode the same image.
                XCTAssertNil(format.encoded(fromPNG: png))
                continue
            }
            let bytes = try XCTUnwrap(prepared.file)
            if format == .png { XCTAssertEqual(bytes, png) }
            let saved = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
            XCTAssertEqual(CGImageSourceGetType(saved) as String?, format.contentType.identifier)
            let result = try XCTUnwrap(CGImageSourceCreateImageAtIndex(saved, 0, nil))
            XCTAssertEqual(result.width, image.width)
            XCTAssertEqual(result.height, image.height)
            if format != .heic {
                let tags = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(saved, 0, nil) as? [CFString: Any])
                XCTAssertEqual(try XCTUnwrap(tags[kCGImagePropertyDPIWidth] as? Double), 144, accuracy: 0.1)
            }
        }
    }

    func testCancelledWorkerDoesNotEncodeClipboardOrFile() async throws {
        let worker = ScrollAssembler()
        let image = try frame(top: 0, width: 320, height: 240)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await worker.encode(image, scale: 2, format: .jpeg)
        }
        let prepared = await task.value
        XCTAssertNil(prepared.png)
        XCTAssertNil(prepared.file)
    }

    func testLongPageStitchesEveryPixelAndRetainsLastFrameAtLimit() async throws {
        // Run at full width with KITPETCH_SCROLL_STRESS=1. Keep regular CI
        // small enough to run alongside the rest of the capture tests.
        let large = ProcessInfo.processInfo.environment["KITPETCH_SCROLL_STRESS"] == "1"
        let (width, height, step, pages) = large ? (1532, 1200, 240, 121) : (324, 240, 48, 21)
        let length = height + step * (pages - 1)
        let worker = ScrollAssembler()
        let start = ProcessInfo.processInfo.systemUptime
        for i in 0..<pages {
            let next = try frame(top: step * i, width: width, height: height)
            let result = await worker.append(next, waitForStill: false, now: Double(i))
            guard result.0 == .appended, result.1 == height + step * i, result.2 == i + 1 else {
                return XCTFail("Join failed at step \(i): \(String(describing: result.0))")
            }
            XCTAssertNotNil(result.3)
        }
        if large {
            let overflow = try frame(top: step * pages, width: width, height: height)
            let rejected = await worker.append(overflow, waitForStill: false, now: Double(pages))
            XCTAssertEqual(rejected.0, .limit)
            XCTAssertEqual(rejected.1, ScrollStitcher.maxSide)
            XCTAssertEqual(rejected.2, pages)
        }
        let output = await worker.takeOutput()
        let image = try XCTUnwrap(output)
        let consumed = await worker.output()
        XCTAssertNil(consumed)
        let joined = ProcessInfo.processInfo.systemUptime
        try verify(image, width: width, height: length)
        let beforeEncoding = ProcessInfo.processInfo.systemUptime
        let data = await worker.encode(image, scale: 2, format: .png).png
        let encoded = ProcessInfo.processInfo.systemUptime
        let png = try XCTUnwrap(data)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        let info = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(info[kCGImagePropertyPixelWidth] as? Int, width)
        XCTAssertEqual(info[kCGImagePropertyPixelHeight] as? Int, length)
        XCTAssertEqual(try XCTUnwrap(info[kCGImagePropertyDPIHeight] as? Double), 144, accuracy: 0.1)
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(decoded.colorSpace?.name, CGColorSpace.displayP3)
        if large {
            print("Background PNG: \(png.count) bytes in \(encoded - beforeEncoding)s.")
            print("Scroll stress: \(pages) frames, \(width)×\(length), joined in \(joined - start)s.")
        }
    }
}

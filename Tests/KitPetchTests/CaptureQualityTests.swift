import AppKit
import ImageIO
import ScreenCaptureKit
import XCTest
@testable import KitPetch

final class CaptureQualityTests: XCTestCase {
    func testRetinaAndWindowConfiguration() {
        XCTAssertEqual(CaptureRaster.scale(filter: 1, backing: 2), 2)
        XCTAssertEqual(CaptureRaster.scale(filter: 2, backing: 1), 2)
        XCTAssertEqual(CaptureRaster.scale(filter: .nan, backing: 1), 1)
        XCTAssertEqual(CaptureRaster.scale(filter: 0, backing: .nan), 1)
        for wide in [false, true] {
            let grid = StillCaptureGrid(size: CGSize(width: 1512, height: 982), area: nil, scale: 2)
            let config = SCStreamConfiguration()
            grid.configure(config, wideGamut: wide)
            XCTAssertEqual(config.width, 3024)
            XCTAssertEqual(config.height, 1964)
            XCTAssertFalse(config.showsCursor)
            XCTAssertFalse(config.scalesToFit)
            XCTAssertEqual(config.captureResolution, .best)
            XCTAssertEqual(config.pixelFormat, kCVPixelFormatType_32BGRA)
            XCTAssertEqual(config.colorSpaceName as String, (wide ? CGColorSpace.displayP3 : CGColorSpace.sRGB) as String)
            if #available(macOS 15, *) { XCTAssertEqual(config.captureDynamicRange, .SDR) }
        }
    }

    func testNativeVideoDoesNotStretchOddSizedTextAndLargeGIFUsesOneScale() throws {
        let source = CGRect(x: 14.5, y: 27.5, width: 602.5, height: 412.5)
        for format in [RecordingFormat.mov, .mp4, .gif] {
            let size = try RecordingSize(points: source.size, scale: 2, format: format)
            let config = size.configuration(source: source, scale: 2, format: format)
            XCTAssertEqual(config.sourceRect.origin, source.origin)
            XCTAssertEqual(config.width, format == .gif ? 1205 : 1204)
            XCTAssertEqual(config.height, format == .gif ? 825 : 824)
            XCTAssertEqual(config.sourceRect.width * 2, CGFloat(config.width))
            XCTAssertEqual(config.sourceRect.height * 2, CGFloat(config.height))
            XCTAssertEqual(config.colorSpaceName as String, CGColorSpace.sRGB as String)
            XCTAssertTrue(config.showsCursor)
            XCTAssertFalse(config.capturesAudio)
            XCTAssertTrue(source.contains(config.sourceRect))
        }
        let wide = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let gif = try RecordingSize(points: wide.size, scale: 2, format: .gif)
        let config = gif.configuration(source: wide, scale: 2, format: .gif)
        XCTAssertEqual(config.sourceRect, wide)
        XCTAssertEqual(config.width, 1920)
        XCTAssertEqual(config.height, 1080)
        let native = try RecordingSize(points: CGSize(width: 900, height: 500), scale: 2, format: .gif)
        XCTAssertEqual(native.pixels, CGSize(width: 1800, height: 1000))
    }

    // High-contrast alternating 1 px strokes, neutral steps, and saturated
    // colours make resampling, lifted blacks and a lost RGB profile measurable.
    private func chart(space: CGColorSpace, width: Int, height: Int) throws -> CGImage {
        var pixels = [SIMD4<UInt8>]()
        pixels.reserveCapacity(width * height)
        for y in 0..<height {
            for x in 0..<width {
                if x < 32 || (48..<72).contains(x) {
                    let grey = x < 32 ? UInt8(x.isMultiple(of: 2) ? 0 : 255) : UInt8(truncatingIfNeeded: y)
                    pixels.append(.init(grey, grey, grey, 255))
                } else {
                    pixels.append(.init(UInt8(truncatingIfNeeded: y * 43 + x), UInt8(truncatingIfNeeded: y * y + x * 5),
                                        UInt8(truncatingIfNeeded: y / 5 + x * 19), 255))
                }
            }
        }
        let data = pixels.withUnsafeBytes { Data($0) }
        let provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
        return try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    private func rgba(_ image: CGImage, in space: CGColorSpace) throws -> Data {
        let stride = 4 * image.width
        let ctx = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                         bytesPerRow: stride, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.interpolationQuality = .none
        ctx.setBlendMode(.copy)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Data(bytes: try XCTUnwrap(ctx.data), count: stride * image.height)
    }

    @MainActor func testRetinaHalfPointCropAndStitchedPNGKeepAllRGBSteps() throws {
        let area = CGRect(x: 17.5, y: 26.5, width: 163.5, height: 121.5)
        let grid = StillCaptureGrid(size: area.size, area: area, scale: 2)
        XCTAssertEqual(grid.source, CGRect(x: 17, y: 26, width: 164, height: 122))
        XCTAssertEqual(grid.buffer, CGSize(width: 328, height: 244))
        XCTAssertEqual(grid.crop, CGRect(x: 1, y: 1, width: 327, height: 243))
        for name in [CGColorSpace.sRGB, CGColorSpace.displayP3] {
            let space = try XCTUnwrap(CGColorSpace(name: name))
            let original = try chart(space: space, width: 328, height: 456)
            XCTAssertNil(grid.extract(original))
            let stitcher = ScrollStitcher()
            for top in [0, 75, 122, 212] {
                let tile = try XCTUnwrap(original.cropping(to: CGRect(x: 0, y: top, width: 328, height: 244)))
                let cropped = try XCTUnwrap(grid.extract(tile))
                XCTAssertEqual(stitcher.append(cropped), .appended)
                let result = try XCTUnwrap(stitcher.output())
                let expected = try XCTUnwrap(original.cropping(to: CGRect(x: 1, y: 1, width: 327, height: 243 + top)))
                XCTAssertEqual(result.width, expected.width)
                XCTAssertEqual(result.height, expected.height)
                let image = StillFormat.image(result, logicalSize: CGSize(width: 163.5, height: CGFloat(result.height) / 2))
                let png = try XCTUnwrap(image.outputPNG())
                let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
                let saved = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
                XCTAssertEqual(saved.width, expected.width)
                XCTAssertEqual(saved.height, expected.height)
                XCTAssertEqual(try rgba(saved, in: space), try rgba(expected, in: space), "\(name) at \(top)")
            }
        }
    }

    func testEditorCentersOddSizedScreenshotsOnWholeDevicePixels() {
        for scale: CGFloat in [1, 2] {
            let layout = EditorZoomLayout(pixels: CGSize(width: 405, height: 303),
                                          viewport: CGSize(width: 880, height: 650), density: scale, level: 1)
            XCTAssertEqual(layout.image.minX * scale, (layout.image.minX * scale).rounded())
            XCTAssertEqual(layout.image.minY * scale, (layout.image.minY * scale).rounded())
            XCTAssertEqual(layout.image.width * scale, 405)
            XCTAssertEqual(layout.image.height * scale, 303)
        }
    }
}

import AppKit
import XCTest
@testable import KitPetch

final class EditorColorSamplerTests: XCTestCase {
    private func source(_ rgba: [UInt8], width: Int, profile: CFString = CGColorSpace.sRGB) throws -> CGImage {
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        let provider = try XCTUnwrap(CGDataProvider(data: Data(rgba) as CFData))
        return try XCTUnwrap(CGImage(width: width, height: rgba.count / (width * 4), bitsPerComponent: 8,
                                    bitsPerPixel: 32, bytesPerRow: width * 4, space: XCTUnwrap(CGColorSpace(name: profile)),
                                    bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: false,
                                    intent: .defaultIntent))
    }

    /// Bytes follow CGImage row order (top down), not document coordinates.
    private func fixture(scale: CGFloat = 2) throws -> EditorDocument {
        let bytes: [UInt8] = [
            242, 241, 238, 255,    5, 15, 1, 255,    255, 255, 255, 255,    0, 0, 0, 255,
            120, 86, 52, 128,    120, 86, 52, 8,    120, 86, 52, 1,    120, 86, 52, 0,
            255, 0, 0, 255,    0, 255, 0, 255,    0, 0, 255, 255,    1, 2, 3, 255
        ]
        let size = CGSize(width: 4 / scale, height: 3 / scale)
        return EditorDocument(image: StillFormat.image(try source(bytes, width: 4), logicalSize: size))
    }

    private func tilePixel(_ sample: EditorColorSample, dx: Int = 0, dy: Int = 0) throws -> [UInt8] {
        let tile = sample.tile
        XCTAssertFalse(tile.shouldInterpolate)
        XCTAssertEqual(tile.width, 11)
        XCTAssertEqual(tile.height, 11)
        let bytes = try XCTUnwrap(tile.dataProvider?.data) as Data
        let offset = (tile.height / 2 - dy) * tile.bytesPerRow + (tile.width / 2 + dx) * 4
        return Array(bytes[offset..<(offset + 4)])
    }

    @MainActor func testSamePixelAcrossRetinaZoomPanAndEdges() throws {
        let sampler = EditorColorSampler()
        for density: CGFloat in [1, 2] {
            let doc = try fixture(scale: density)
            let initial = doc.state
            for zoom: CGFloat in [0.05, 0.25, 0.83, 1, 2, 8] {
                let frame = CGRect(x: -13.5, y: 27.25, width: 4 * zoom / density, height: 3 * zoom / density)
                func at(_ x: CGFloat, _ y: CGFloat) -> EditorColorSample? {
                    sampler.sample(document: doc, point: CGPoint(x: frame.minX + frame.width * x,
                                                                  y: frame.minY + frame.height * y), contentFrame: frame)
                }
                let picked = try XCTUnwrap(at(0.01, 0.999))
                XCTAssertEqual(picked.pixel, CGPoint(x: 0, y: 2))
                XCTAssertEqual(picked.hex, "#F2F1EE")
                XCTAssertEqual(try tilePixel(picked), [242, 241, 238, 255])
                XCTAssertEqual(try tilePixel(picked, dx: 1), [5, 15, 1, 255])
                XCTAssertEqual(try tilePixel(picked, dy: -2), [255, 0, 0, 255])
                XCTAssertEqual(try tilePixel(picked, dx: -1), [0, 0, 0, 0])
                XCTAssertEqual(try tilePixel(picked, dy: 1), [0, 0, 0, 0])
                XCTAssertEqual(at(0, 0)?.hex, "#FF0000")
                XCTAssertEqual(at(0.999, 0.999)?.hex, "#000000")
                XCTAssertEqual(at(0.999, 0)?.hex, "#010203")
                XCTAssertEqual(at(0.26, 0.85)?.hex, "#050F01")
                XCTAssertNil(at(-0.01, 0.1))
                XCTAssertNil(at(0.5, -0.01))
                XCTAssertNil(at(1, 0.6))
                XCTAssertNil(at(0.1, 1))
            }
            XCTAssertEqual(doc.state, initial)
            XCTAssertFalse(doc.canUndo)
            XCTAssertFalse(doc.canRedo)
        }
    }

    @MainActor func testAlphaIsUnpremultipliedAndWallpaperNeverSuppliesTheColour() throws {
        var doc = try fixture()
        doc.setBackground(ShotBackground(style: .solid(0xFFEEDD), padding: 10, cornerRadius: 0, shadow: 3))
        let frame = doc.layout.content
        let sampler = EditorColorSampler()
        let initial = doc.state
        for (x, alpha) in [UInt8(128), 8, 1, 0].enumerated() {
            let point = CGPoint(x: frame.minX + CGFloat(x) + 0.5, y: frame.midY)
            let picked = try XCTUnwrap(sampler.sample(document: doc, point: point, contentFrame: frame))
            XCTAssertEqual(picked.hex, alpha > 0 ? "#785634" : nil)
            XCTAssertEqual(try tilePixel(picked), alpha > 0 ? [120, 86, 52, alpha] : [0, 0, 0, 0])
        }
        XCTAssertNil(sampler.sample(document: doc, point: .zero, contentFrame: frame))
        XCTAssertNil(sampler.sample(document: doc, point: .zero, contentFrame: .zero))
        XCTAssertNil(sampler.sample(document: doc, point: CGPoint(x: CGFloat.nan, y: 0), contentFrame: frame))
        XCTAssertEqual(doc.state, initial)
        doc.undo()
        XCTAssertFalse(doc.canUndo)
        XCTAssertTrue(doc.canRedo)
    }

    @MainActor func testWideGamutIsConvertedThroughSRGBAndClipped() throws {
        let raster = try source([120, 86, 52, 255, 255, 0, 0, 255], width: 2, profile: CGColorSpace.displayP3)
        let doc = EditorDocument(image: StillFormat.image(raster, logicalSize: CGSize(width: 2, height: 1)))
        let sampler = EditorColorSampler()
        let result = try XCTUnwrap(sampler.sample(document: doc, point: .zero, contentFrame: doc.state.crop))
        let rgb = try tilePixel(result)
        XCTAssertEqual(result.tile.colorSpace?.name, CGColorSpace.sRGB)
        XCTAssertNotEqual(result.hex, "#785634")
        XCTAssertEqual(result.hex, String(format: "#%02X%02X%02X", Int(rgb[0]), Int(rgb[1]), Int(rgb[2])))
        let p3 = try XCTUnwrap(CGColor(colorSpace: XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3)),
                                        components: [120/255, 86/255, 52/255, 1]))
        let srgb = try XCTUnwrap(p3.converted(to: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
                                             intent: .defaultIntent, options: nil)?.components)
        // ColorSync's raster and single-colour conversions can differ by one code value.
        for i in 0..<3 { XCTAssertEqual(CGFloat(rgb[i]), (srgb[i] * 255).rounded(), accuracy: 1) }
        XCTAssertEqual(sampler.sample(document: doc, point: CGPoint(x: 1, y: 0), contentFrame: doc.state.crop)?.hex,
                       "#FF0000")
    }

    @MainActor func testCropAndDownwardJoinKeepTheCentreAndHideDiscardedPixels() throws {
        var doc = try fixture()
        doc.crop(to: CGRect(x: 1, y: 0, width: 2, height: 3))
        let sampler = EditorColorSampler()
        let frame = CGRect(x: 10, y: 20, width: 20, height: 30)
        let upperLeft = try XCTUnwrap(sampler.sample(document: doc, point: CGPoint(x: 11, y: 49), contentFrame: frame))
        XCTAssertEqual(upperLeft.hex, "#050F01")
        XCTAssertEqual(upperLeft.pixel, CGPoint(x: 1, y: 2))
        XCTAssertEqual(try tilePixel(upperLeft, dx: -1), [0, 0, 0, 0])
        let added = try source([171, 205, 239, 255], width: 1)
        try doc.insert([EditorPhoto(pixels: added)], placement: .below)
        let lower = try XCTUnwrap(sampler.sample(document: doc, point: frame.origin, contentFrame: frame))
        XCTAssertEqual(lower.pixel, CGPoint(x: 1, y: -1))
        XCTAssertEqual(lower.hex, "#ABCDEF")
        XCTAssertEqual(try tilePixel(lower, dy: 1), [0, 255, 0, 255])
        XCTAssertEqual(try tilePixel(lower, dx: 1), [0, 0, 0, 0])
    }

    @MainActor func testCachedSamplesFollowMasksEditsUndoAndDocumentReplacement() throws {
        var doc = try fixture()
        let sampler = EditorColorSampler()
        func colour() -> String? {
            sampler.sample(document: doc, point: .zero, contentFrame: doc.state.crop)?.hex
        }
        XCTAssertEqual(colour(), "#FF0000")
        doc.put(.init(kind: .solid, a: .zero, b: CGPoint(x: 2, y: 2), ink: .blue, weight: 1))
        doc.put(.init(kind: .filledRect, a: .zero, b: CGPoint(x: 4, y: 3), ink: .red, weight: 1))
        doc.put(.init(kind: .blur, a: .zero, b: CGPoint(x: 4, y: 3), ink: .black, weight: 2))
        let initial = doc.state
        XCTAssertEqual(colour(), "#1978EC")
        let result = try XCTUnwrap(sampler.sample(document: doc, point: .zero, contentFrame: doc.state.crop))
        XCTAssertEqual(try tilePixel(result, dx: 1, dy: 1), [25, 120, 236, 255])
        XCTAssertEqual(doc.state, initial)
        doc.undo()
        doc.undo()
        doc.undo()
        XCTAssertEqual(colour(), "#FF0000")
        XCTAssertFalse(doc.canUndo)
        XCTAssertTrue(doc.canRedo)
        let replacement = try source(Array(repeating: [UInt8(44), 120, 198, 255], count: 12).flatMap { $0 }, width: 4)
        doc = EditorDocument(image: StillFormat.image(replacement, logicalSize: CGSize(width: 2, height: 1.5)))
        XCTAssertEqual(colour(), "#2C78C6")
        sampler.reset()
        XCTAssertEqual(colour(), "#2C78C6")
    }
}

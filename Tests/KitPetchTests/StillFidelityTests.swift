import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import KitPetch

final class StillFidelityTests: XCTestCase {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    // Odd dimensions expose rounding at 2×. The two single-pixel strokes
    // expose chroma subsampling as well as any downscaling or interpolation.
    private func fixture(_ name: CFString, width: Int = 3841, height: Int = 721) throws -> CGImage {
        let space = try XCTUnwrap(CGColorSpace(name: name))
        let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: space, bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue |
                CGImageAlphaInfo.premultipliedFirst.rawValue))
        ctx.setBlendMode(.copy)
        func paint(_ x: Int, _ w: Int, _ components: [CGFloat]) throws {
            ctx.setFillColor(try XCTUnwrap(CGColor(colorSpace: space, components: components)))
            ctx.fill(CGRect(x: x, y: 0, width: w, height: height))
        }
        try paint(0, width, [0.25, 0.4, 0.58, 1])
        try paint(1, 1, [1, 0.08, 0.2, 1])
        try paint(width / 2, 1, [0, 0, 0, 1])
        try paint(width - 4, 3, [0.8, 0.1, 0.7, 0.5])
        try paint(width - 1, 1, [0, 0, 0, 0])
        return try XCTUnwrap(ctx.makeImage())
    }

    private func rgba(_ image: CGImage, space: CGColorSpace) throws -> Data {
        let row = image.width * 4
        let ctx = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: row, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Data(bytes: try XCTUnwrap(ctx.data), count: row * image.height)
    }

    private func check(_ source: CGImageSource, matches image: CGImage) throws {
        let result = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(result.width, image.width)
        XCTAssertEqual(result.height, image.height)
        XCTAssertEqual(properties[kCGImagePropertyDPIWidth] as? Int, 144)
        XCTAssertEqual(properties[kCGImagePropertyDPIHeight] as? Int, 144)
        let space = try XCTUnwrap(image.colorSpace)
        XCTAssertEqual(result.colorSpace?.name, space.name)
        XCTAssertEqual(try rgba(result, space: space), try rgba(image, space: space))
    }

    func testWideGamutAndSRGBSurviveRealFilesAndCropAtNativeResolution() throws {
        let directory = try folder()
        for name in [CGColorSpace.displayP3, CGColorSpace.sRGB] {
            let pixels = try fixture(name)
            let image = StillFormat.image(pixels, logicalSize: CGSize(width: 1920.5, height: 360.5))
            let png = try XCTUnwrap(image.outputPNG())
            for format in [StillFormat.png, .tiff] {
                let url = directory.appendingPathComponent(format.filename("shot"))
                try XCTUnwrap(format.encoded(fromPNG: png)).write(to: url)
                try check(XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil)), matches: pixels)
            }
            var document = EditorDocument(image: try XCTUnwrap(NSImage(data: png)))
            let crop = CGRect(x: 1, y: 5, width: 3839, height: 711)
            document.crop(to: crop)
            let edited = try XCTUnwrap(document.flattened())
            XCTAssertEqual(edited.size, CGSize(width: 1919.5, height: 355.5))
            let data = try XCTUnwrap(edited.outputPNG())
            try check(XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil)),
                      matches: XCTUnwrap(pixels.cropping(to: crop)))
        }
    }

    func testJPEGPreservesOnePixelColourDetailWithoutBleedingIntoNeighbours() throws {
        let pixels = try fixture(CGColorSpace.displayP3, width: 403, height: 201)
        let image = StillFormat.image(pixels, logicalSize: CGSize(width: 201.5, height: 100.5))
        let data = try XCTUnwrap(StillFormat.jpeg.encoded(fromPNG: XCTUnwrap(image.outputPNG())))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let result = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let space = try XCTUnwrap(pixels.colorSpace)
        let input = try rgba(pixels, space: space), output = try rgba(result, space: space)
        XCTAssertEqual(result.colorSpace?.name, space.name)
        for i in 0..<12 {
            XCTAssertLessThanOrEqual(abs(Int(input[i]) - Int(output[i])), 6)
        }
    }

    func testEditorKeepsIndependentHorizontalAndVerticalDensity() throws {
        let pixels = try fixture(CGColorSpace.sRGB, width: 403, height: 201)
        let image = StillFormat.image(pixels, logicalSize: CGSize(width: 201.5, height: 201))
        var document = EditorDocument(image: image)
        document.crop(to: CGRect(x: 1, y: 1, width: 401, height: 199))
        let cropped = try XCTUnwrap(document.flattened())
        XCTAssertEqual(cropped.size, CGSize(width: 200.5, height: 199))
        let png = try XCTUnwrap(cropped.outputPNG())
        let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(properties[kCGImagePropertyDPIWidth] as? Int, 144)
        XCTAssertEqual(properties[kCGImagePropertyDPIHeight] as? Int, 72)
    }

    @MainActor func testP3CopyHistoryAndIncomingTIFFKeepRetinaDensityAndAlpha() async throws {
        let pixels = try fixture(CGColorSpace.displayP3)
        let image = StillFormat.image(pixels, logicalSize: CGSize(width: 1920.5, height: 360.5))
        let png = try XCTUnwrap(image.outputPNG())
        let store = HistoryStore(directory: try folder(), days: 30)
        var prefs = Preferences()
        prefs.completeOnboarding(history: true)
        var shot = ShotReference(id: nil)
        let board = WorkflowBoard()
        let service = ClipboardService(board: board, foreground: { nil }, destination: { nil })
        XCTAssertEqual(ShotHistory(store: store).copy(png: png, reference: &shot, to: service,
                                                      preferences: prefs), .recorded)
        XCTAssertEqual(board.pasteboardItems?.first?.data(forType: .png), png)
        XCTAssertEqual(store.content(try XCTUnwrap(shot.recordID)), .image(png))

        let ready = expectation(description: "incoming TIFF")
        var received: Data?
        service.onNew = { content, _ in
            if case .image(let data) = content { received = data }
            ready.fulfill()
        }
        service.monitor(enabled: true, excluding: [])
        defer { service.stop() }
        let item = NSPasteboardItem()
        XCTAssertTrue(item.setData(try XCTUnwrap(StillFormat.tiff.encoded(fromPNG: png)), forType: .tiff))
        XCTAssertTrue(board.writeObjects([item]))
        service.poll()
        await fulfillment(of: [ready], timeout: 5)
        let imported = try XCTUnwrap(received)
        try check(XCTUnwrap(CGImageSourceCreateWithData(imported as CFData, nil)), matches: pixels)
    }
}

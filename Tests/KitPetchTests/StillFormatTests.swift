import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import KitPetch

final class StillFormatTests: XCTestCase {
    private func fixture(width: Int = 403, height: Int = 201) throws -> NSImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0, green: 0.7, blue: 1, alpha: 1)
        context.fill(CGRect(x: 10, y: 10, width: width - 20, height: height - 20))
        // A single pixel of contrasting detail to detect accidental resampling.
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: width / 2, y: 10, width: 1, height: height - 20))
        let source = try XCTUnwrap(context.makeImage())
        return StillFormat.image(source, logicalSize: CGSize(width: CGFloat(width) / 2, height: CGFloat(height) / 2))
    }

    func testRetinaHalfPointsRoundTripThroughClipboardAndEditor() throws {
        let input = try fixture()
        let data = try XCTUnwrap(input.outputPNG())
        let reloaded = try XCTUnwrap(NSImage(data: data))
        XCTAssertEqual(reloaded.size, input.size)
        var document = EditorDocument(image: reloaded)
        XCTAssertEqual(document.scale, 2, accuracy: 0.001)
        XCTAssertEqual(document.state.crop.size, CGSize(width: 403, height: 201))
        document.crop(to: CGRect(x: 1, y: 1, width: 401, height: 199))
        let cropped = try XCTUnwrap(document.flattened())
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(cropped.outputPNG())))
        XCTAssertEqual(bitmap.pixelsWide, 401)
        XCTAssertEqual(bitmap.pixelsHigh, 199)
        XCTAssertEqual(bitmap.size, CGSize(width: 200.5, height: 99.5))
        XCTAssertLessThan(try XCTUnwrap(bitmap.colorAt(x: 200, y: 99)).blueComponent, 0.01)
        XCTAssertGreaterThan(try XCTUnwrap(bitmap.colorAt(x: 201, y: 99)).blueComponent, 0.95)
    }

    @MainActor func testCardMatchesScreenDensityWithoutChangingOriginal() throws {
        let input = try fixture(width: 1680, height: 840)
        for scale: CGFloat in [1, 2] {
            let thumbnail = ImagePanels.thumbnail(input, backingScale: scale)
            let pixels = try XCTUnwrap(StillFormat.pixels(of: thumbnail))
            XCTAssertEqual(pixels.width, 210 * Int(scale))
            XCTAssertEqual(pixels.height, 105 * Int(scale))
            XCTAssertEqual(thumbnail.size, CGSize(width: 210, height: 105))
        }
        XCTAssertEqual(StillFormat.pixels(of: input)?.width, 1680)
        let portrait = try fixture(width: 250, height: 2500)
        let card = ImagePanels.thumbnail(portrait, backingScale: 2)
        XCTAssertEqual(card.size, CGSize(width: 15, height: 150))
    }

    func testExportsPreserveDimensionsAndUseExpectedCodec() throws {
        let png = try XCTUnwrap(fixture().outputPNG())
        XCTAssertEqual(StillFormat.png.encoded(fromPNG: png), png)
        for format in [StillFormat.png, .jpeg, .tiff] {
            let encoded = try XCTUnwrap(format.encoded(fromPNG: png))
            let source = try XCTUnwrap(CGImageSourceCreateWithData(encoded as CFData, nil))
            XCTAssertEqual(CGImageSourceGetType(source) as String?, format.contentType.identifier)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: encoded))
            XCTAssertEqual(bitmap.pixelsWide, 403)
            XCTAssertEqual(bitmap.pixelsHigh, 201)
            XCTAssertEqual(bitmap.size, CGSize(width: 201.5, height: 100.5))
            let corner = try XCTUnwrap(bitmap.colorAt(x: 0, y: 0))
            if format == .jpeg {
                XCTAssertGreaterThan(corner.redComponent, 0.9)
                XCTAssertEqual(corner.alphaComponent, 1)
            } else {
                XCTAssertEqual(corner.alphaComponent, 0)
            }
        }
    }

    func testHEICRoundTripWhenSystemEncoderAvailable() throws {
        let input = try fixture(width: 640, height: 480)
        let data = NSMutableData()
        let test = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.heic.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(test, try XCTUnwrap(StillFormat.pixels(of: input)), nil)
        try XCTSkipUnless(CGImageDestinationFinalize(test), "System HEIC encoder unavailable")
        let encoded = try XCTUnwrap(StillFormat.heic.encoded(fromPNG: XCTUnwrap(input.outputPNG())))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(encoded as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.heic.identifier)
        let result = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(result.width, 640)
        XCTAssertEqual(result.height, 480)
    }

    @MainActor func testFormatChangesUpdateTheVisibleFilenameBeforeConfirmation() throws {
        final class Panel: StillSavePanel {
            var accessoryView: NSView?
            var allowedContentTypes: [UTType] = []
            var nameFieldStringValue = "选区 10.12.45.123.png"
        }
        let panel = Panel()
        let picker = StillFormatPicker(panel: panel, format: .png)
        let stack = try XCTUnwrap(panel.accessoryView as? NSStackView)
        XCTAssertGreaterThan(stack.frame.height, 0)
        let popup = try XCTUnwrap(stack.arrangedSubviews.last as? NSPopUpButton)
        for format in [StillFormat.jpeg, .tiff, .heic, .png] {
            popup.selectItem(withTitle: format.title)
            let action = try XCTUnwrap(popup.action)
            _ = picker.perform(action, with: popup)
            XCTAssertEqual(panel.allowedContentTypes, [format.contentType])
            XCTAssertEqual(panel.nameFieldStringValue, "选区 10.12.45.123." + format.fileExtension)
            XCTAssertEqual(picker.format, format)
        }
    }

    func testFormatNamesAndPreferences() throws {
        var prefs = Preferences()
        XCTAssertEqual(prefs.stillFormat, .png)
        for format in StillFormat.allCases {
            XCTAssertNil(format.encoded(fromPNG: Data()))
            let name = format.filename("KitPetch 12.08.33.456.JPEG")
            XCTAssertEqual(name, "KitPetch 12.08.33.456." + format.fileExtension)
            XCTAssertTrue(format.matches((name as NSString).pathExtension))
            prefs.stillFormat = format
            let decoded = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(prefs))
            XCTAssertEqual(decoded.stillFormat, format)
        }
        XCTAssertEqual(StillFormat.jpeg.filename("report.v2"), "report.v2.jpg")
        XCTAssertFalse(StillFormat.png.matches("jpg"))
        XCTAssertTrue(StillFormat.tiff.matches("TIF"))
    }
}

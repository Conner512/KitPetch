import AppKit
import XCTest
@testable import KitPetch

final class ShotBackgroundTests: XCTestCase {
    private func bitmap(_ width: Int, _ height: Int, space: CGColorSpace? = nil) throws -> CGContext {
        try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: space ?? CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    }

    private func pixels(_ image: CGImage) throws -> Data {
        let ctx = try bitmap(image.width, image.height, space: image.colorSpace)
        ctx.setBlendMode(.copy)
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Data(bytes: try XCTUnwrap(ctx.data), count: ctx.bytesPerRow * ctx.height)
    }

    private func fixture() throws -> NSImage {
        let ctx = try bitmap(121, 61, space: CGColorSpace(name: CGColorSpace.displayP3))
        ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.27, blue: 0.68, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 121, height: 61))
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 3, y: 27, width: 1, height: 34))
        ctx.fill(CGRect(x: 60, y: 0, width: 61, height: 21))
        return StillFormat.image(try XCTUnwrap(ctx.makeImage()), logicalSize: CGSize(width: 60.5, height: 30.5))
    }

    func testDisabledStyleAndTransparentPaddingPreserveNativePixels() throws {
        let image = try fixture()
        var background = ShotBackground.none
        background.ratio = 1
        XCTAssertTrue(background.applying(to: image) === image)
        XCTAssertEqual(background.layout(content: CGSize(width: 121, height: 61), scale: 2).size,
                       CGSize(width: 121, height: 61))
        background = ShotBackground(style: .transparent, padding: 9, cornerRadius: 0, shadow: 0)
        let result = try XCTUnwrap(background.applying(to: image))
        XCTAssertEqual(result.size, CGSize(width: 78.5, height: 48.5))
        let output = try XCTUnwrap(StillFormat.pixels(of: result))
        XCTAssertEqual(output.width, 157)
        XCTAssertEqual(output.height, 97)
        XCTAssertEqual(output.colorSpace?.name, CGColorSpace.displayP3)
        XCTAssertEqual(try pixels(output)[3], 0)
        let interior = try XCTUnwrap(output.cropping(to: CGRect(x: 18, y: 18, width: 121, height: 61)))
        XCTAssertEqual(try pixels(interior), try pixels(XCTUnwrap(StillFormat.pixels(of: image))))
    }

    func testAlignmentExpandsOnlyTheNecessaryAxisAndKeepsIntegerOrigins() {
        for alignment in 0...8 {
            let background = ShotBackground(style: .solid(0xCCDDEE), padding: 5, ratio: 1, alignment: alignment)
            let wide = background.layout(content: CGSize(width: 121, height: 61), scale: 2)
            let tall = background.layout(content: CGSize(width: 61, height: 121), scale: 2)
            XCTAssertTrue(wide.isValid && tall.isValid)
            XCTAssertEqual(wide.size, CGSize(width: 141, height: 141))
            XCTAssertEqual(wide.size, tall.size)
            XCTAssertEqual(wide.content, CGRect(x: 10, y: 70 - alignment / 3 * 30, width: 121, height: 61))
            XCTAssertEqual(tall.content, CGRect(x: 10 + alignment % 3 * 30, y: 10, width: 61, height: 121))
        }
    }

    func testOversizedRatioAndNonfiniteSizesNeverAllocateOrTruncate() throws {
        let image = try fixture()
        var background = ShotBackground(style: .gradient(0))
        for ratio in [CGFloat.zero, -1, .nan, .infinity, .leastNonzeroMagnitude, .greatestFiniteMagnitude] {
            background.ratio = ratio
            let preview = background.layout(content: CGSize(width: 121, height: 61), scale: 2)
            XCTAssertFalse(preview.isValid)
            XCTAssertEqual(preview.size, CGSize(width: 121, height: 61))
            XCTAssertNil(background.applying(to: image))
        }
        background.ratio = 1
        XCTAssertFalse(background.layout(content: CGSize(width: 200, height: 30_000), scale: 1).isValid)
        XCTAssertFalse(background.layout(content: CGSize(width: CGFloat.infinity, height: 100), scale: 1).isValid)
        XCTAssertFalse(background.layout(content: .zero, scale: 1).isValid)
        XCTAssertFalse(background.layout(content: CGSize(width: 42, height: 100), scale: .nan).isValid)
    }

    func testTransparentCornersAndShadowDoNotFillInteriorHoles() throws {
        let source = try bitmap(100, 100)
        source.setFillColor(CGColor(gray: 1, alpha: 1))
        source.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
        source.clear(CGRect(x: 40, y: 40, width: 20, height: 20))
        let image = StillFormat.image(try XCTUnwrap(source.makeImage()), logicalSize: CGSize(width: 100, height: 100))
        var style = ShotBackground(style: .transparent, padding: 20, cornerRadius: 16, shadow: 0)
        func alpha() throws -> Data {
            let output = try XCTUnwrap(style.applying(to: image))
            return try pixels(XCTUnwrap(StillFormat.pixels(of: output)))
        }
        let plain = try alpha()
        XCTAssertEqual(plain[4 * (20 * 140 + 20) + 3], 0)
        XCTAssertEqual(plain[4 * (70 * 140 + 16) + 3], 0)
        XCTAssertEqual(plain[4 * (70 * 140 + 28) + 3], 255)
        style.shadow = 14
        let shaded = try alpha()
        XCTAssertGreaterThan(shaded[4 * (70 * 140 + 16) + 3], 0)
        XCTAssertEqual(shaded[4 * (70 * 140 + 70) + 3], 0)
    }

    // Emulate ScreenCaptureKit: the window already has transparent corners.
    // Only the top left is rounded so a flipped or mirrored mask fails too.
    private func window(scale: Int) throws -> NSImage {
        let ctx = try bitmap(160 * scale, 104 * scale)
        ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: 160, height: 104),
                           cornerWidth: 24, cornerHeight: 24, transform: nil))
        ctx.fillPath()
        ctx.fill(CGRect(x: 32, y: 0, width: 128, height: 104))
        ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 52))
        ctx.clear(CGRect(x: 56, y: 32, width: 48, height: 40))
        return StillFormat.image(try XCTUnwrap(ctx.makeImage()), logicalSize: CGSize(width: 160, height: 104))
    }

    func testNativeWindowCornerShadowIsContinuousAcrossBothEdges() throws {
        for scale in [1, 2] {
            let image = try window(scale: scale)
            let style = ShotBackground(style: .transparent, padding: 32, cornerRadius: 0, shadow: 22)
            let result = try XCTUnwrap(StillFormat.pixels(of: XCTUnwrap(style.applying(to: image))))
            let data = try pixels(result)
            func opacity(_ x: Int, _ y: Int) -> Int {
                Int(data[4 * ((32 * scale + y) * result.width + 32 * scale + x) + 3])
            }
            // All three samples are outside the actual window. Crossing the
            // bitmap bounds must not suddenly turn off the shadow.
            let corner = opacity(1, 1)
            XCTAssertGreaterThan(corner, 0)
            XCTAssertEqual(corner, opacity(-1, 1), accuracy: 5)
            XCTAssertEqual(corner, opacity(1, -1), accuracy: 5)
            XCTAssertEqual(opacity(160 * scale - 1, 0), 255)
            XCTAssertEqual(opacity(0, 104 * scale - 1), 255)
            XCTAssertEqual(opacity(80 * scale, 52 * scale), 0)
            XCTAssertGreaterThan(opacity(-1, 52 * scale), corner)
        }
    }

    func testLargeRoundedWindowCastsShadowInsideAllFourEmptyCorners() throws {
        let source = try bitmap(840, 480)
        source.setFillColor(CGColor(gray: 1, alpha: 1))
        source.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: 840, height: 480),
                              cornerWidth: 192, cornerHeight: 192, transform: nil))
        source.fillPath()
        let image = StillFormat.image(try XCTUnwrap(source.makeImage()), logicalSize: CGSize(width: 420, height: 240))
        let style = ShotBackground(style: .transparent, padding: 72, cornerRadius: 0, shadow: 60)
        let result = try XCTUnwrap(StillFormat.pixels(of: XCTUnwrap(style.applying(to: image))))
        let data = try pixels(result)
        let inset = 144 + 32
        for x in [inset, result.width - 1 - inset] {
            for y in [inset, result.height - 1 - inset] {
                let opacity = data[(y * result.width + x) * 4 + 3]
                XCTAssertGreaterThan(opacity, 0)
                XCTAssertLessThan(opacity, 100)
            }
        }
    }

    func testWindowShadowMatchesInZoomedEditorAndPNGAfterCrop() throws {
        let image = try window(scale: 2)
        var style = ShotBackground(style: .solid(0xFFFFFF), padding: 32, cornerRadius: 0, shadow: 22)
        let output = try XCTUnwrap(style.applying(to: image))
        let capture = try pixels(XCTUnwrap(StillFormat.pixels(of: output)))
        var document = EditorDocument(image: image, background: style)
        func exported() throws -> Data {
            let png = try XCTUnwrap(StillFormat.losslessPNG(from: XCTUnwrap(document.flattened())))
            return try pixels(EditorPhoto.read(png).pixels)
        }
        XCTAssertEqual(try exported(), capture)

        // Only render the visible corner of a 4× zoom, like a scrolled viewport.
        let tile = try bitmap(128, 128)
        tile.interpolationQuality = .none
        tile.translateBy(x: 64 - 4 * 64, y: 64 - 4 * document.layout.content.maxY)
        tile.scaleBy(x: 4, y: 4)
        document.draw(in: tile, state: document.state)
        let zoom = try pixels(XCTUnwrap(tile.makeImage()))
        let inside = Int(zoom[(65 * 128 + 65) * 4])
        XCTAssertLessThan(inside, 255)
        XCTAssertEqual(inside, Int(zoom[(65 * 128 + 62) * 4]), accuracy: 3)
        XCTAssertEqual(inside, Int(zoom[(62 * 128 + 65) * 4]), accuracy: 3)

        // A user-defined radius may be smaller than the native rounding.
        style.cornerRadius = 4
        document.setBackground(style)
        XCTAssertLessThan(try exported()[(68 * 448 + 68) * 4], 255)
        style.cornerRadius = 0
        document.setBackground(style)
        document.crop(to: CGRect(x: 64, y: 24, width: 240, height: 128))
        XCTAssertEqual(try exported()[(64 * 368 + 64) * 4], 255)
        document.undo()
        XCTAssertEqual(try exported(), capture)
    }

    func testUnresolvedWallpaperDoesNotImpersonateAGradient() throws {
        let samples = try ShotBackground.gradientNames.indices.map { index in
            try pixels(XCTUnwrap(ShotBackground(style: .gradient(index)).thumbnail(side: 45)))
        }
        XCTAssertGreaterThanOrEqual(samples.count, 10)
        XCTAssertEqual(Set(samples).count, samples.count)
        XCTAssertFalse(ShotBackground.wallpaper.hasImage)
        let unresolved = try pixels(XCTUnwrap(ShotBackground.wallpaper.thumbnail(side: 45)))
        XCTAssertTrue(unresolved.allSatisfy { $0 == 0 })
        let solid = try pixels(XCTUnwrap(ShotBackground(style: .solid(0x123456)).thumbnail(side: 1)))
        XCTAssertEqual(Array(solid), [0x12, 0x34, 0x56, 255])
    }

    func testTranslatedFilterTileMatchesCanvasColorAndRestoresGraphicsState() throws {
        let style = ShotBackground(style: .gradient(5))
        let full = try bitmap(128, 96)
        let canvas = CGRect(x: 0, y: 0, width: 128, height: 96)
        style.paint(in: full, canvas: canvas, scale: 1)
        let tile = try bitmap(48, 32)
        let transform = tile.ctm
        let clip = tile.boundingBoxOfClipPath
        tile.interpolationQuality = .none
        style.paint(in: tile, canvas: canvas.offsetBy(dx: -24, dy: -4), scale: 1)
        XCTAssertEqual(tile.ctm, transform)
        XCTAssertEqual(tile.boundingBoxOfClipPath, clip)
        XCTAssertEqual(tile.interpolationQuality, .none)
        let source = try XCTUnwrap(full.makeImage()?.cropping(to: CGRect(x: 24, y: 60, width: 48, height: 32)))
        let rendered = try pixels(XCTUnwrap(tile.makeImage()))
        let expected = try pixels(source)
        XCTAssertEqual(rendered.count, expected.count)
        // Quartz dithers the three gradient passes in target device space.
        XCTAssertTrue(zip(rendered, expected).allSatisfy { abs(Int($0) - Int($1)) <= 3 })
    }

    @MainActor func testRepeatedScreenshotsNoticeChangedAndRemovedWallpaperFiles() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        try XCTUnwrap(StillFormat.losslessPNG(from: fixture())).write(to: url)
        let first = try XCTUnwrap(ShotBackground.cachedImage(url))
        XCTAssertEqual(first.imagePixels?.width, 121)
        let copy = try XCTUnwrap(ShotBackground.cachedImage(url))
        XCTAssertEqual(copy.imagePixels?.width, first.imagePixels?.width)
        let replacement = try XCTUnwrap(ShotBackground.wallpaper.thumbnail(side: 37))
        try XCTUnwrap(StillFormat.pngData(replacement, dpi: nil)).write(to: url, options: .atomic)
        XCTAssertEqual(ShotBackground.cachedImage(url)?.imagePixels?.width, 37)
        try FileManager.default.removeItem(at: url)
        XCTAssertNil(ShotBackground.cachedImage(url))
        XCTAssertEqual(first.imagePixels?.width, 121)
    }

    func testLocalPhotoIsSharedAfterRemovalAndBlurNeverReadsForeground() throws {
        let image = try fixture()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        try XCTUnwrap(StillFormat.losslessPNG(from: image)).write(to: url)
        let asset = try XCTUnwrap(ShotBackground.load(url))
        try FileManager.default.removeItem(at: url)
        XCTAssertNil(ShotBackground.load(url))
        XCTAssertNil(ShotBackground.load(try XCTUnwrap(URL(string: "https://example.invalid/image.png"))))
        var background = ShotBackground(style: .solid(0), padding: 9, cornerRadius: 0, shadow: 0)
        background.useSource(from: asset)
        XCTAssertTrue(background.hasImage)
        XCTAssertEqual(background.padding, 9)
        let sharp = try pixels(XCTUnwrap(background.thumbnail(side: 64)))
        background.blur = 24
        let softened = try pixels(XCTUnwrap(background.thumbnail(side: 64)))
        XCTAssertNotEqual(softened, sharp)
        let copy = background
        XCTAssertEqual(try pixels(XCTUnwrap(copy.thumbnail(side: 64))), softened)
        let plan = background.layout(content: CGSize(width: 121, height: 61), scale: 2)
        func margin(gray: CGFloat) throws -> Data {
            let ctx = try bitmap(Int(plan.size.width), Int(plan.size.height))
            background.draw(in: ctx, layout: plan) { foreground in
                foreground.setFillColor(CGColor(gray: gray, alpha: 1))
                foreground.fill(CGRect(x: -100, y: -100, width: 500, height: 500))
            }
            let strip = try XCTUnwrap(ctx.makeImage()?.cropping(to: CGRect(x: 0, y: 0, width: 18, height: 97)))
            return try pixels(strip)
        }
        XCTAssertEqual(try margin(gray: 0), try margin(gray: 1))
        background.style = .gradient(1)
        XCTAssertFalse(background.hasImage)
        XCTAssertTrue(copy.hasImage)
    }

    func testEditorAndWindowCaptureProduceSameUnscaledFrameAndUndoExactly() throws {
        let image = try fixture()
        let background = ShotBackground(style: .gradient(7), padding: 12, cornerRadius: 8,
                                        shadow: 14, ratio: 0.8, alignment: 7)
        var document = EditorDocument(image: image)
        document.setBackground(background)
        let fromEditor = try XCTUnwrap(document.flattened())
        let fromCapture = try XCTUnwrap(background.applying(to: image))
        XCTAssertEqual(fromEditor.size, fromCapture.size)
        XCTAssertEqual(try pixels(XCTUnwrap(StillFormat.pixels(of: fromEditor))),
                       try pixels(XCTUnwrap(StillFormat.pixels(of: fromCapture))))
        document.undo()
        XCTAssertEqual(document.state.background, .none)
        XCTAssertEqual(try XCTUnwrap(document.flattened()).size, image.size)
        document.redo()
        XCTAssertEqual(document.state.background, background)
    }
}

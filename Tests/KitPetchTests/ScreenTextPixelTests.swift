import AppKit
import CoreText
import CoreVideo
import Vision
import XCTest
@testable import KitPetch

/// Render only synthetic text. The fixture needs no screen, pasteboard or input events.
enum ScreenTextFixture {
    static let lines = ["KitPetch test 2026", "Hello, Mac mini!", "功能测试 12345"]
    static let expected = lines.joined(separator: "\n")

    // Model a 24 pt TextEdit line. Unlike the opaque dashes in fixture(),
    // these translucent, antialiased circles cross the descenders.
    static func spelling(scale: Int, font: String = "Helvetica", page: Bool = true,
                         prefix: String = "Line 2: ABC ", word: String = "xyz",
                         offset: Int? = nil, strayMark: Bool = false) throws -> CGImage {
        let sample = prefix + word + " 2026-12-25"
        let text = page ? ["KitPetch Test 12345", "中文测试：截图、标注与识别。", sample] : [sample]
        let width = 366, height = 29 * text.count + 11
        let context = try XCTUnwrap(CGContext(data: nil, width: scale * width, height: scale * height,
            bitsPerComponent: 8, bytesPerRow: 0, space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for (index, value) in text.enumerated() {
            let face = value.hasPrefix("中文") ? "PingFangSC-Regular" : font
            let layout = CTLineCreateWithAttributedString(NSAttributedString(string: value, attributes: [
                .font: CTFontCreateWithName(face as CFString, 24, nil), .foregroundColor: NSColor.black
            ]))
            let y = height - 25 - index * 29
            context.textPosition = CGPoint(x: 3, y: y)
            CTLineDraw(layout, context)
            guard value == sample, let offset else { continue }
            let left = CTLineGetOffsetForStringIndex(layout, prefix.utf16.count, nil)
            let right = CTLineGetOffsetForStringIndex(layout, prefix.utf16.count + word.utf16.count, nil)
            let count = Int((right - left + 1) / 5)
            let padding = Int(((right - left - CGFloat(count * 5 - 1)) / 2).rounded())
            context.setFillColor(red: 1, green: 0.23, blue: 0.19, alpha: 0.75)
            for dot in 0..<count {
                let x = 3 + Int(left.rounded()) + padding + 5 * dot + offset
                context.fillEllipse(in: CGRect(x: x, y: y - 4, width: 4, height: 4))
            }
            if strayMark { context.fill(CGRect(x: 24, y: y - 4, width: 1, height: 1)) }
        }
        return try XCTUnwrap(context.makeImage())
    }

    static func fixture(scale: Int, margin: Int, underline: Bool) throws -> CGImage {
        try render(lines, scale: scale, margin: margin, underline: underline)
    }

    static func render(_ text: [String], scale: Int = 1, margin: Int = 12, underline: Bool = false,
                       dark: Bool = false, colored: Bool = false) throws -> CGImage {
        let width = 240 + 2 * margin
        let height = 32 * max(1, text.count) + 2 * margin
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: scale * width, height: scale * height,
                                      bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw CocoaError(.fileReadCorruptFile) }
        context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        context.setFillColor(gray: dark ? 0 : 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let latin = CTFontCreateWithName("Helvetica" as CFString, 24, nil)
        let chinese = CTFontCreateWithName("PingFangSC-Regular" as CFString, 24, nil)
        for (index, value) in text.enumerated() {
            let attributed = NSMutableAttributedString(string: value, attributes: [
                .font: latin, NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true
            ])
            if let range = value.range(of: "功能测试") {
                attributed.addAttribute(.font, value: chinese, range: NSRange(range, in: value))
            }
            if colored { context.setFillColor(red: 0.9, green: 0.08, blue: 0.12, alpha: 1) }
            else { context.setFillColor(gray: dark ? 1 : 0, alpha: 1) }
            let line = CTLineCreateWithAttributedString(attributed)
            let baseline = height - margin - 24 - index * 32
            context.textPosition = CGPoint(x: margin, y: baseline)
            CTLineDraw(line, context)
            if underline && index == 0 {
                let end = Int(CTLineGetOffsetForStringIndex(line, "KitPetch".utf16.count, nil))
                context.setFillColor(red: 0.95, green: 0.1, blue: 0.15, alpha: 1)
                for x in stride(from: 0, to: end, by: 4) {
                    context.fill(CGRect(x: margin + x, y: baseline - 3, width: 2, height: 1))
                }
            }
        }
        guard let image = context.makeImage() else { throw CocoaError(.fileReadCorruptFile) }
        return image
    }
}

final class ScreenTextPixelTests: XCTestCase {
    /// Compare ink coordinates independently of padding, byte order and faint antialiasing.
    private func ink(_ image: CGImage) throws -> (black: [SIMD2<Int>], red: Int) {
        let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        var black: [SIMD2<Int>] = [], red = 0
        for i in 0..<(image.width * image.height) {
            let r = bytes[4*i], g = bytes[4*i+1], b = bytes[4*i+2]
            if max(r, g, b) < 128 { black.append(SIMD2(i % image.width, i / image.width)) }
            if r > 190 && max(g, b) < 80 { red += 1 }
        }
        let origin = SIMD2(try XCTUnwrap(black.map(\.x).min()), try XCTUnwrap(black.map(\.y).min()))
        return (black.map { $0 &- origin }, red)
    }

    func testMarginsAndSpellingDotsDoNotMoveOrEraseGlyphs() throws {
        for scale in [1, 2] {
            let clean = try ScreenTextFixture.fixture(scale: scale, margin: 2, underline: false)
            let marked = try ScreenTextFixture.fixture(scale: scale, margin: 24, underline: true)
            let offset = try XCTUnwrap(marked.cropping(to: CGRect(x: 15 * scale, y: 3 * scale,
                width: marked.width - 21 * scale, height: marked.height - 23 * scale)))
            XCTAssertGreaterThan(try ink(marked).red, 0)
            let reference = try XCTUnwrap(ScreenTextPixels.prepared(clean))
            let expected = try ink(clean).black
            for input in [clean, marked, offset] {
                let image = try XCTUnwrap(ScreenTextPixels.prepared(input))
                XCTAssertEqual(image.width, reference.width)
                XCTAssertEqual(image.height, reference.height)
                let result = try ink(image)
                XCTAssertTrue(result.black == expected)
                XCTAssertEqual(result.red, 0)
            }
        }
    }

    func testNarrowWindowEdgeAndClippedRulerStayOutsidePrintedText() throws {
        let plain = try ScreenTextFixture.fixture(scale: 2, margin: 4, underline: false)
        let w = plain.width + 14, h = plain.height + 20
        let ctx = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(plain, in: CGRect(x: 14, y: 0, width: plain.width, height: plain.height))
        ctx.setFillColor(red: 0.75, green: 0.62, blue: 0.55, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 14, height: h))
        ctx.setFillColor(gray: 0.90, alpha: 1)
        ctx.fill(CGRect(x: 14, y: h - 15, width: plain.width, height: 2))
        ctx.setFillColor(gray: 0.15, alpha: 1)
        for x in stride(from: 22, to: w - 10, by: 108) {
            ctx.fill(CGRect(x: x, y: h - 7, width: 4, height: 7))
        }
        let output = try XCTUnwrap(ScreenTextPixels.prepared(try XCTUnwrap(ctx.makeImage())))
        XCTAssertTrue(try ink(output).black == ink(plain).black)
    }

    func testLiteralLeadingIAndTechnicalIdentifiersRetainInk() throws {
        let original = try ScreenTextFixture.render(["i KitPetch", "192.0.2.17:443", "i 0123456789"])
        let output = try XCTUnwrap(ScreenTextPixels.prepared(original))
        XCTAssertTrue(try ink(output).black == ink(original).black)
    }

    func testUnsupportedBackgroundBlankAndColoredTextFallBackToOriginal() throws {
        XCTAssertNil(try ScreenTextPixels.prepared(ScreenTextFixture.render(ScreenTextFixture.lines, dark: true)))
        XCTAssertNil(try ScreenTextPixels.prepared(ScreenTextFixture.render([])))
        XCTAssertNil(try ScreenTextPixels.prepared(ScreenTextFixture.render(ScreenTextFixture.lines, colored: true)))
    }

    func testTranslucentSpellingDotsPreserveDescendersAndCase() throws {
        for scale in [1, 2] {
            for word in ["xyz", "XYZ", "xYz", "gyp", "pqgy"] {
                let original = try ScreenTextFixture.spelling(scale: scale, word: word)
                let expected = Set(try ink(original).black)
                for offset in [0, 1, -1, 2] {
                    let marked = try ScreenTextFixture.spelling(scale: scale, word: word, offset: offset)
                    let result = try ink(XCTUnwrap(ScreenTextPixels.prepared(marked)))
                    // Permit two threshold crossings due to alpha rounding.
                    let delta = expected.symmetricDifference(result.black).count
                    XCTAssertLessThanOrEqual(delta, 2, "\(word) @\(scale)x, phase \(offset)")
                }
            }
            let mixed = try ScreenTextFixture.spelling(scale: scale, offset: 0, strayMark: true)
            XCTAssertNil(ScreenTextPixels.prepared(mixed), "Never clean up arbitrary red markup")
        }
    }

    func testSpellingAndSpacingWithSystemVision() async throws {
        for scale in [1, 2] {
            for font in ["Helvetica", "HelveticaNeue"] {
                for page in [true, false] {
                    for offset: Int? in [nil, 0, 1, -1, 2] {
                        let input = try ScreenTextFixture.spelling(scale: scale, font: font, page: page, offset: offset)
                        let text = try await selection(input)
                        XCTAssertEqual(text.split(separator: "\n").last, "Line 2: ABC xyz 2026-12-25",
                                       "\(font) @\(scale)x, page=\(page), phase=\(String(describing: offset))")
                    }
                }
                let tight = try ScreenTextFixture.spelling(scale: scale, font: font, page: false, prefix: "Line 2:ABC ")
                let actual = try await selection(tight)
                XCTAssertEqual(actual, "Line 2:ABC xyz 2026-12-25")
            }
        }
    }

    private func selection(_ original: CGImage) async throws -> String {
        do {
            return try await TextRecognizer.recognizeSelection(original)
        } catch {
            // Never skip a mismatch, or a failure of the app's request alone.
            var buffer: CVPixelBuffer?
            let allocation = CVPixelBufferCreate(kCFAllocatorDefault, 128, 128, kCVPixelFormatType_32BGRA,
                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
            let stock = VNImageRequestHandler(cgImage: original, orientation: .up)
            if allocation == kCVReturnAllocationFailed, (try? stock.perform([VNRecognizeTextRequest()])) == nil {
                throw XCTSkip("Vision unavailable. Independent IOSurface allocation failed (\(allocation)).")
            }
            throw error
        }
    }

    func testSelectionWithSystemVision() async throws {
        for scale in [1, 2] {
            for (margin, underline) in [(2, false), (24, true)] {
                let original = try ScreenTextFixture.fixture(scale: scale, margin: margin, underline: underline)
                let result = try await selection(original)
                XCTAssertEqual(result, ScreenTextFixture.expected, "scale \(scale), margin \(margin), underline \(underline)")
            }
            // The recognizer must not fix a specific spelling, erase a
            // literal initial letter or insert a Han/number space by default.
            for control in [["i KitPetch test 2026", "Hello, Mac mini!", "功能测试12345"],
                            ["KitPetcn test 2026", "Hello, Mac mini！", "功能测试 12345"],
                            ["i 192.0.2.17:443", "code 12345", "版本2"]] {
                let input = try ScreenTextFixture.render(control, scale: scale, margin: 5)
                let text = try await TextRecognizer.recognizeSelection(input)
                XCTAssertEqual(text, control.joined(separator: "\n"), "scale \(scale)")
            }
        }
    }
}

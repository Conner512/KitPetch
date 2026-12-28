import AppKit
import CoreText
import CoreVideo
import Vision
import XCTest
@testable import KitPetch

final class TextRecognizerTests: XCTestCase {
    private let lines = ["连接失败：端口无响应", "ERR_O0I1 — 192.0.2.17:443"]

    func testShuffledWordsKeepLineOrderPunctuationAndLiteralIdentifiers() throws {
        let band = try XCTUnwrap(TextRecognizer.Band.slices(width: 800, height: 200).first)
        func word(_ text: String, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat) throws -> TextRecognizer.Fragment {
            try XCTUnwrap(band.fragment(text, normalized:
                CGRect(x: x / 800, y: y / 200, width: width / 800, height: 0.16)))
        }
        let words = try [
            word("192.0.2.17:443", 292, 38, 310), word(" 端口无响应 ", 213, 115, 200),
            word("ERR_O0I1", 10, 34, 191), word("连接失败：", 10, 111, 201), word("—", 228, 39, 42)
        ]
        XCTAssertEqual(TextRecognizer.orderedText(words), lines.joined(separator: "\n"))
        XCTAssertNil(band.fragment(" \n\t ", normalized: CGRect(x: 0, y: 0, width: 1, height: 1)))
        XCTAssertEqual(TextRecognizer.orderedText([]), "")
    }

    func testScreenTextKeepsExplicitMixedNumberSpacesButDoesNotInventThem() throws {
        let band = try XCTUnwrap(TextRecognizer.Band.slices(width: 300, height: 120).first)
        func join(_ first: String, _ last: String, selection: Bool = true) throws -> String {
            // Four pixels between 24 px-high observations is below the geometric word threshold.
            let a = try XCTUnwrap(band.fragment(first, normalized: CGRect(x: 0, y: 0.5, width: 0.4, height: 0.2)))
            let b = try XCTUnwrap(band.fragment(last, normalized: CGRect(x: 124.0 / 300, y: 0.5, width: 0.3, height: 0.2)))
            return TextRecognizer.orderedText([b, a], preserveBoundarySpaces: selection)
        }
        XCTAssertEqual(try join("功能测试 ", "12345"), "功能测试 12345")
        XCTAssertEqual(try join("功能测试", " 12345"), "功能测试 12345")
        XCTAssertEqual(try join("12345 ", " 项"), "12345 项")
        XCTAssertEqual(try join("功能测试", "12345"), "功能测试12345")
        XCTAssertEqual(try join("端口：", " 443"), "端口：443")
        XCTAssertEqual(try join("VLAN", "100"), "VLAN100")
        XCTAssertEqual(try join("功能测试 ", "12345", selection: false), "功能测试12345")
    }

    func testPunctuationNeedsAnExactLatinCounterpartInTheSamePlace() {
        func part(_ text: String, y: CGFloat = 10) -> TextRecognizer.Fragment {
            .init(text: text, bounds: CGRect(x: 10, y: y, width: 270, height: 32))
        }
        let subject = part("Hello, Mac mini！")
        func check(_ value: TextRecognizer.Fragment, _ against: [TextRecognizer.Fragment]) -> String? {
            TextRecognizer.checkedPunctuation([value], against: against).first?.text
        }
        XCTAssertEqual(check(subject, [part("Hello, Mac mini!", y: 12)]), "Hello, Mac mini!")
        XCTAssertEqual(check(subject, [part("Hello, Mac mini!", y: 90)]), subject.text)
        XCTAssertEqual(check(subject, [part("Hello, Mac mini !")]), subject.text)
        XCTAssertEqual(check(subject, [part("hello, Mac mini!")]), subject.text)
        XCTAssertEqual(check(subject, []), subject.text)
        XCTAssertEqual(check(part("中文 hello！"), [part("中文 hello!")]), "中文 hello！")
        XCTAssertEqual(check(part("i KitPetcn"), [part("KitPetch")]), "i KitPetcn")
    }

    func testColonSpaceRequiresMatchingWordsPositionAndPaperGap() {
        let bounds = CGRect(x: 10, y: 10, width: 260, height: 24)
        func resolve(_ input: String, _ english: String, gap: Bool = true, dy: CGFloat = 0) -> String? {
            let vote = TextRecognizer.Fragment(text: english, bounds: bounds.offsetBy(dx: 0, dy: dy), visibleColonGap: gap)
            return TextRecognizer.checkedPunctuation([.init(text: input, bounds: bounds)], against: [vote]).first?.text
        }
        let joined = "Group 7:Results abc", spaced = "Group 7: Results abc"
        XCTAssertEqual(resolve(joined, spaced), spaced)
        XCTAssertEqual(resolve(joined, spaced, gap: false), joined)
        XCTAssertEqual(resolve(joined, spaced, dy: 80), joined)
        XCTAssertEqual(resolve(joined, "Group 7: Results ABC"), joined)
        for literal in ["Key:Value", "UTC 12:34", "SSH 192.0.2.17:443", "a:b:c end", "disk C:path/file", "中文:ABC def"] {
            XCTAssertEqual(resolve(literal, literal.replacingOccurrences(of: ":", with: ": ")), literal)
        }
    }

    func testLongImageOverlapsKeepEachLineOnceInTopToBottomOrder() throws {
        let bands = TextRecognizer.Band.slices(width: 1024, height: 6101)
        XCTAssertGreaterThan(bands.count, 1)
        XCTAssertEqual(bands.flatMap { Array($0.rows) }, Array(0..<6101))
        let cut = CGFloat(bands[0].rows.upperBound)
        let centers = [cut - 4, cut + 44, CGFloat(6040)]
        var fragments = [TextRecognizer.Fragment]()
        for band in bands.reversed() {
            for (i, y) in centers.enumerated() where y > band.crop.minY && y < band.crop.maxY {
                let box = CGRect(x: 0.1, y: (band.crop.maxY - y - 15) / band.crop.height,
                                 width: 0.6, height: 30 / band.crop.height)
                if let piece = band.fragment("row \(i)", normalized: box) {
                    XCTAssertEqual(piece.bounds.midY, y, accuracy: 0.001)
                    fragments.append(piece)
                }
            }
        }
        XCTAssertEqual(TextRecognizer.orderedText(fragments), "row 0\nrow 1\nrow 2")
    }

    func testCancelledWorkDoesNotReturnAnOCRResult() async throws {
        let image = try fixture(lines)
        let work = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await TextRecognizer.recognize(image)
        }
        do {
            _ = try await work.value
            XCTFail("Cancelled recognition returned a result")
        } catch is CancellationError {}
    }

    func testMixedLanguagePixelsAndBlankSelectionWithSystemVision() async throws {
        let image = try fixture(lines)
        let recognized: String
        do {
            recognized = try await TextRecognizer.recognize(image)
        } catch {
            // Only skip when an independent stock request also fails and the
            // host cannot allocate even a tiny IOSurface-backed pixel buffer.
            let baseline = VNRecognizeTextRequest()
            let handler = VNImageRequestHandler(cgImage: image, orientation: .up)
            var buffer: CVPixelBuffer?
            let allocation = CVPixelBufferCreate(kCFAllocatorDefault, 128, 128, kCVPixelFormatType_32BGRA,
                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
            if allocation == kCVReturnAllocationFailed, (try? handler.perform([baseline])) == nil {
                throw XCTSkip("System Vision unavailable. Independent IOSurface allocation failed (\(allocation)).")
            }
            throw error
        }
        XCTAssertEqual(recognized, lines.joined(separator: "\n"))
        let blank = try await TextRecognizer.recognize(fixture([]))
        XCTAssertEqual(blank, "")
    }

    private func fixture(_ lines: [String]) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 840, height: 180,
            bitsPerComponent: 8, bytesPerRow: 0, space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 840, height: 180))
        context.setFillColor(gray: 0, alpha: 1)
        for (i, text) in lines.enumerated() {
            let name = i == 0 ? "PingFangSC-Regular" : "Menlo"
            let font = CTFontCreateWithName(name as CFString, 40, nil)
            let label = NSAttributedString(string: text, attributes: [.font: font])
            context.textPosition = CGPoint(x: 30, y: 116 - i * 66)
            CTLineDraw(CTLineCreateWithAttributedString(label), context)
        }
        return try XCTUnwrap(context.makeImage())
    }
}

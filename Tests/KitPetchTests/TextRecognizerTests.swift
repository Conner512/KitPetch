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

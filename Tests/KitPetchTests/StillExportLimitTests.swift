import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import KitPetch

final class StillExportLimitTests: XCTestCase {
    private func fixture(width: Int = 512, height: Int = 256) throws -> Data {
        let cg = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let pixels = try XCTUnwrap(cg.data?.assumingMemoryBound(to: UInt32.self))
        // Reproducible full-colour detail that is too dense for the original
        // high-quality JPEG to fit within a 5 MB attachment budget.
        var seed: UInt32 = 0xabcdef12
        for i in 0..<(width * height) {
            seed = seed &* 1664525 &+ 1013904223
            pixels[i] = (seed >> 8) | 0xff000000
        }
        return try XCTUnwrap(StillFormat.pngData(XCTUnwrap(cg.makeImage()), dpi: .init(width: 144, height: 144)))
    }

    private func sandbox() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testLargeCopyMeetsDecimalBudgetAndKeepsOriginalPixelsAndFile() throws {
        let source = try fixture(width: 2400, height: 1500)
        let folder = try sandbox()
        let original = folder.appendingPathComponent("Original.png")
        try source.write(to: original)
        let format = StillFormat.jpeg
        let normal = try XCTUnwrap(format.encoded(fromPNG: source))
        let maximum = try XCTUnwrap(StillExportLimit.bytes("5"))
        XCTAssertEqual(maximum, 5_000_000)
        XCTAssertGreaterThan(normal.count, maximum)
        let limited = try format.encoded(fromPNG: source, maximumBytes: maximum)
        let target = folder.appendingPathComponent("Copy.jpg")
        try StillExport(format: format, maximumBytes: maximum).writeCopy(limited, to: target)
        let file = try Data(contentsOf: target)
        XCTAssertEqual(file, limited)
        XCTAssertLessThanOrEqual(file.count, maximum)
        XCTAssertEqual(try Data(contentsOf: original), source)
        let decoded = try XCTUnwrap(CGImageSourceCreateWithData(file as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(decoded) as String?, UTType.jpeg.identifier)
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(decoded, 0, nil))
        XCTAssertEqual(image.width, 2400)
        XCTAssertEqual(image.height, 1500)
        let info = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(decoded, 0, nil) as? [CFString:Any])
        XCTAssertEqual(try XCTUnwrap(info[kCGImagePropertyDPIWidth] as? Double), 144, accuracy: 1)
        print("QA still 2400x1500 PNG \(source.count), JPEG default \(normal.count), limited \(file.count), target \(maximum)")
    }

    func testFitsKeepDefaultEncodingAndImpossibleCapsDoNotChangeFormat() throws {
        let png = try fixture()
        for format in [StillFormat.png, .jpeg, .tiff] {
            let usual = try XCTUnwrap(format.encoded(fromPNG: png))
            let exact = try format.encoded(fromPNG: png, maximumBytes: usual.count)
            XCTAssertEqual(exact, usual)
            XCTAssertThrowsError(try format.encoded(fromPNG: png, maximumBytes: 1)) { error in
                guard case StillExportError.tooLarge(let actual, _) = error else { return XCTFail("\(error)") }
                XCTAssertEqual(actual, format)
            }
        }
        XCTAssertThrowsError(try StillFormat.jpeg.encoded(fromPNG: Data(), maximumBytes: 1_000))
        XCTAssertThrowsError(try StillFormat.png.encoded(fromPNG: png, maximumBytes: png.count - 1))
    }

    func testNoOverwritingOrPublishingOversizedOutput() throws {
        let folder = try sandbox()
        let existing = folder.appendingPathComponent("Prior.png")
        let original = try fixture()
        try original.write(to: existing)
        let options = StillExport(format: .png, maximumBytes: original.count)
        let shorter = try fixture(width: 32, height: 32)
        XCTAssertThrowsError(try options.writeCopy(shorter, to: existing))
        XCTAssertEqual(try Data(contentsOf: existing), original)
        let tooSmall = StillExport(format: .png, maximumBytes: shorter.count - 1)
        XCTAssertThrowsError(try tooSmall.writeCopy(shorter, to: folder.appendingPathComponent("Small.png")))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["Prior.png"])
    }

    func testCustomValuesCannotSilentlyRemoveABudget() throws {
        for value in ["", "  ", "不限"] { XCTAssertNil(try StillExportLimit.bytes(value)) }
        XCTAssertEqual(try StillExportLimit.bytes(" 0.5 MB "), 500_000)
        XCTAssertEqual(try StillExportLimit.bytes("1,05"), 1_050_000)
        XCTAssertEqual(try StillExportLimit.bytes("0.001"), 1_000)
        for value in ["0", "0.000", "-1", "x", "0.0001", "1.0.2", "5 GB", "99999999999999999999"] {
            XCTAssertThrowsError(try StillExportLimit.bytes(value), value)
        }
    }

    @MainActor func testSavePanelStartsUnlimitedAndPreservesLimitAcrossFormatChanges() throws {
        _ = NSApplication.shared
        final class Panel: StillSavePanel {
            var accessoryView: NSView?
            var allowedContentTypes: [UTType] = []
            var nameFieldStringValue = "Export.png"
        }
        let panel = Panel()
        let picker = StillFormatPicker(panel: panel, format: .png)
        let stack = try XCTUnwrap(panel.accessoryView as? NSStackView)
        XCTAssertNil(try picker.maximumBytes)
        let budget = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? NSComboBox }.first)
        let formats = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? NSPopUpButton }.first)
        XCTAssertTrue(budget.objectValues.contains { $0 as? String == "5" })
        budget.stringValue = "5"
        formats.selectItem(withTitle: "JPEG")
        _ = picker.perform(try XCTUnwrap(formats.action), with: formats)
        XCTAssertEqual(try picker.maximumBytes, 5_000_000)
        XCTAssertEqual(panel.nameFieldStringValue, "Export.jpg")
        budget.stringValue = "0"
        XCTAssertThrowsError(try picker.maximumBytes)
        budget.stringValue = "不限"
        XCTAssertNil(try picker.maximumBytes)
        XCTAssertNil(try StillFormatPicker(panel: Panel(), format: .jpeg).maximumBytes)
        guard let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"], !path.isEmpty else { return }
        budget.stringValue = "5"
        let size = stack.fittingSize
        XCTAssertLessThan(size.width, 500)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = stack
        stack.layoutSubtreeIfNeeded()
        XCTAssertFalse(budget.frame.intersects(formats.frame))
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2),
            pixelsHigh: Int(size.height * 2), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = size
        stack.cacheDisplay(in: stack.bounds, to: rep)
        let root = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            .write(to: root.appendingPathComponent("StillExportLimit.png"))
    }
}

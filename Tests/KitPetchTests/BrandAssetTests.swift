import AppKit
import XCTest
@testable import KitPetch

final class BrandAssetTests: XCTestCase {
    private func artifact(_ name: String) throws -> URL {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build").appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: url.path),
           ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] == nil {
            throw XCTSkip("Run Scripts/test.sh to compile the icon assets.")
        }
        return url
    }

    @MainActor func testIconsetHasTransparentCornersAndVisibleArtworkAtEveryScale() async throws {
        let directory = try artifact("KitPetch.iconset")
        for points in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let suffix = scale == 2 ? "@2x" : ""
                let name = "icon_\(points)x\(points)\(suffix).png"
                let bytes = try Data(contentsOf: directory.appendingPathComponent(name))
                XCTAssertEqual(Array(bytes.prefix(8)), [137, 80, 78, 71, 13, 10, 26, 10], name)
                let bitmap = try XCTUnwrap(NSBitmapImageRep(data: bytes), name)
                let side = points * scale
                XCTAssertEqual(bitmap.pixelsWide, side, name)
                XCTAssertEqual(bitmap.pixelsHigh, side, name)
                XCTAssertTrue(bitmap.hasAlpha, name)
                guard bitmap.pixelsWide == side, bitmap.pixelsHigh == side else { continue }
                for x in [0, side - 1] {
                    for y in [0, side - 1] {
                        let alpha = try XCTUnwrap(bitmap.colorAt(x: x, y: y), name).alphaComponent
                        XCTAssertLessThan(alpha, 0.1, name)
                    }
                }
                // Sample a grid, not a fixed motif or a specific brand color.
                let samples = stride(from: side / 8, to: side * 7 / 8, by: side / 16)
                let visible = samples.contains { x in
                    samples.contains { y in
                        (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5
                    }
                }
                XCTAssertTrue(visible, name)
            }
        }
    }

    @MainActor func testSystemReaderDecodesCompiledIcon() async throws {
        let bytes = try Data(contentsOf: artifact("KitPetch.icns"))
        XCTAssertEqual(bytes.prefix(4), Data("icns".utf8))
        let image = try XCTUnwrap(NSImage(data: bytes))
        XCTAssertTrue(image.isValid)
        XCTAssertTrue(image.representations.contains { $0.pixelsWide == 1024 && $0.pixelsHigh == 1024 })
    }

    @MainActor func testMenuBarTemplateRendersDistinctMonochromeMasksAtBothScales() async throws {
        for scale in [1, 2] {
            let active = try mask(paused: false, scale: scale)
            let paused = try mask(paused: true, scale: scale)
            XCTAssertNotEqual(active, paused, "Pause must change the visible alpha mask at \(scale)x")
        }
    }

    @MainActor private func mask(paused: Bool, scale: Int) throws -> [UInt8] {
        let image = KitPetchBrand.statusIcon(paused: paused)
        XCTAssertTrue(image.isTemplate)
        XCTAssertEqual(image.size, NSSize(width: 18, height: 18))
        let side = 18 * scale
        let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let cg = try XCTUnwrap(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                         bytesPerRow: 4 * side, space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: format))
        cg.clear(CGRect(x: 0, y: 0, width: side, height: side))
        cg.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: false)
        image.draw(in: CGRect(origin: .zero, size: image.size), from: .zero, operation: .copy, fraction: 1)
        cg.flush()
        let rgba = try XCTUnwrap(cg.data).assumingMemoryBound(to: UInt8.self)
        var alpha = [UInt8]()
        var chroma = 0
        for i in stride(from: 0, to: side * cg.bytesPerRow, by: 4) {
            let a = rgba[i + 3]
            alpha.append(a)
            guard a > 0 else { continue }
            let r = Int(rgba[i]), g = Int(rgba[i + 1]), b = Int(rgba[i + 2])
            chroma = max(chroma, max(r, g, b) - min(r, g, b))
        }
        XCTAssertLessThanOrEqual(chroma, 2)
        XCTAssertTrue(alpha.contains { $0 > 127 })
        XCTAssertTrue(alpha.contains { $0 == 0 })
        return alpha
    }
}

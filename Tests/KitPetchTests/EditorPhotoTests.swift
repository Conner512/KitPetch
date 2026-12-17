import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import KitPetch

final class EditorPhotoTests: XCTestCase {
    private func pixels(width: Int = 80, height: Int = 40) throws -> CGImage {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        return try XCTUnwrap(ctx.makeImage())
    }

    private func encoded(_ image: CGImage, format: UTType = .png, orientation: Int = 1) throws -> Data {
        let bytes = NSMutableData()
        let writer = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, format.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        return bytes as Data
    }

    func testLocalImportRetainsFullResolutionColourAndAlphaAfterRemovingFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        try encoded(pixels(width: 403, height: 201)).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let photo = try EditorPhoto.read(url)
        try FileManager.default.removeItem(at: url)
        XCTAssertEqual(photo.pixelCount, 403 * 201)
        XCTAssertEqual(photo.pixels.colorSpace?.name, CGColorSpace.displayP3)
        let bitmap = NSBitmapImageRep(cgImage: photo.pixels)
        XCTAssertEqual(try XCTUnwrap(bitmap.colorAt(x: 0, y: 0)).alphaComponent, 1)
        XCTAssertEqual(try XCTUnwrap(bitmap.colorAt(x: 402, y: 0)).alphaComponent, 0)
        XCTAssertEqual(photo, EditorPhoto(pixels: photo.pixels))
        XCTAssertNotEqual(photo, EditorPhoto(pixels: try pixels()))
    }

    func testEXIFOrientationIsAppliedAtFullResolution() throws {
        let image = try pixels()
        let rotated = try EditorPhoto.read(encoded(image, format: .jpeg, orientation: 6))
        XCTAssertEqual(rotated.pixels.width, 40)
        XCTAssertEqual(rotated.pixels.height, 80)
        let mirrored = try EditorPhoto.read(encoded(image, format: .tiff, orientation: 2))
        let bitmap = NSBitmapImageRep(cgImage: mirrored.pixels)
        XCTAssertEqual(try XCTUnwrap(bitmap.colorAt(x: 0, y: 10)).alphaComponent, 0)
        XCTAssertEqual(try XCTUnwrap(bitmap.colorAt(x: 79, y: 10)).alphaComponent, 1)
    }

    func testRejectsRemoteNonImageLinksAndOversizedFiles() throws {
        for text in ["https://example.invalid/slide.png", "file://example.invalid/slide.png",
                     "file:///Network/host/slide.png", "file:///net/share/slide.png"] {
            let url = try XCTUnwrap(URL(string: text))
            XCTAssertThrowsError(try EditorPhoto.read(url)) { error in
                XCTAssertEqual(error as? EditorPhoto.ReadError, .inaccessible)
            }
        }
        XCTAssertThrowsError(try EditorPhoto.read(Data("no pixels".utf8)))
        let manager = FileManager.default
        let dir = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: dir) }
        XCTAssertThrowsError(try EditorPhoto.read(dir))
        let file = dir.appendingPathComponent("image.png")
        let link = dir.appendingPathComponent("linked.png")
        try encoded(pixels()).write(to: file)
        try manager.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try EditorPhoto.read(link))
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 128 * 1_024 * 1_024 + 1)
        try handle.close()
        XCTAssertThrowsError(try EditorPhoto.read(file)) { error in
            XCTAssertEqual(error as? EditorPhoto.ReadError, .tooLarge)
        }
    }

    func testPlacementFitsCroppedAreaAndStaggersWithoutUpsampling() throws {
        let photo = EditorPhoto(pixels: try pixels())
        let crop = CGRect(x: 400, y: 150, width: 100, height: 80)
        XCTAssertEqual(photo.fitted(in: crop), CGRect(x: 420, y: 175, width: 60, height: 30))
        XCTAssertEqual(photo.fitted(in: crop.insetBy(dx: -100, dy: -100)).size, CGSize(width: 80, height: 40))
        XCTAssertNotEqual(photo.fitted(in: crop, index: 1), photo.fitted(in: crop))
        for index in 0..<12 { XCTAssertTrue(crop.contains(photo.fitted(in: crop, index: index))) }
        let portrait = EditorPhoto(pixels: try pixels(width: 40, height: 160))
        XCTAssertEqual(portrait.fitted(in: crop).size, CGSize(width: 12, height: 48))
    }

    func testDraggingEachCornerKeepsOppositeCornerAndAspectRatioInsideCrop() throws {
        let photo = EditorPhoto(pixels: try pixels())
        let crop = CGRect(x: 40, y: 60, width: 500, height: 300)
        let rect = photo.fitted(in: crop)
        for handle in 0...3 {
            let right = handle == 1 || handle == 3
            let top = handle == 1 || handle == 2
            for distance: CGFloat in [24, -20, 1000, -1000] {
                let delta = CGPoint(x: right ? distance : -distance, y: top ? distance : -distance)
                let next = photo.resized(from: rect, handle: handle, delta: delta, in: crop)
                XCTAssertTrue(crop.contains(next))
                XCTAssertEqual(next.width / next.height, 2, accuracy: 0.001)
                XCTAssertEqual(right ? next.minX : next.maxX, right ? rect.minX : rect.maxX, accuracy: 0.001)
                XCTAssertEqual(top ? next.minY : next.maxY, top ? rect.minY : rect.maxY, accuracy: 0.001)
                XCTAssertEqual(next.width > rect.width, distance > 0)
            }
        }
    }
}

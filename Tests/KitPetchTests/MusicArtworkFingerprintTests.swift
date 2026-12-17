import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import KitPetch

final class MusicArtworkFingerprintTests: XCTestCase {
    private typealias Fingerprint = MusicArtwork.Fingerprint
    private enum Pattern { case blue, orange, left, right }

    private func cover(_ pattern: Pattern, width: Int = 192, height: Int = 192,
                       jpeg: Bool = false) throws -> Fingerprint {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(red: 0.15, green: 0.34, blue: 0.79, alpha: 1)
        context.fill(bounds)
        context.setFillColor(red: 0.90, green: 0.42, blue: 0.18, alpha: 1)
        switch pattern {
        case .blue: break
        case .orange: context.fill(bounds)
        case .left, .right:
            let x = pattern == .left ? 0 : bounds.midX
            context.fill(CGRect(x: x, y: 0, width: bounds.midX, height: bounds.height))
        }
        let data = NSMutableData()
        let type = jpeg ? UTType.jpeg : UTType.png
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        let options = [kCGImageDestinationLossyCompressionQuality: 0.65] as CFDictionary
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), jpeg ? options : nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let thumbnail = try XCTUnwrap(MusicArtwork.thumbnail(data as Data))
        return try XCTUnwrap(Fingerprint(thumbnail))
    }

    func testSamePictureSurvivesSizeAndCompressionChanges() throws {
        let original = try cover(.left)
        let smaller = try cover(.left, width: 96, height: 96, jpeg: true)
        XCTAssertTrue(original.resembles(smaller))
        XCTAssertTrue(smaller.resembles(original))
    }

    func testSamePaletteWithDifferentLayoutAndDifferentSolidColoursAreDistinct() throws {
        XCTAssertFalse(try cover(.left).resembles(cover(.right)))
        XCTAssertFalse(try cover(.blue).resembles(cover(.orange)))
    }

    func testSolidCoversRetainAspectRatioAcrossResizing() throws {
        let wide = try cover(.blue, width: 320, height: 240)
        XCTAssertFalse(try wide.resembles(cover(.blue, width: 120, height: 120)))
        XCTAssertTrue(try wide.resembles(cover(.blue, width: 96, height: 72)))
    }

    func testMissingAndInvalidThumbnailsHaveNoFingerprint() {
        XCTAssertNil(Fingerprint(Data()))
        XCTAssertNil(Fingerprint(Data("not an image".utf8)))
    }
}

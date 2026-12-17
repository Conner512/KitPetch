import CoreGraphics
import XCTest
@testable import KitPetch

final class CapturePixelProofTests: XCTestCase {
    private func image(_ width: Int, _ height: Int, stride: Int? = nil,
                       profile: CFString = CGColorSpace.sRGB,
                       alpha: CGImageAlphaInfo = .premultipliedFirst,
                       order: CGImageByteOrderInfo = .order32Little,
                       edit: (inout Data) -> Void = { _ in }) throws -> CGImage {
        let row = stride ?? width * 4
        var bytes = Data(repeating: 255, count: row * height)
        edit(&bytes)
        let provider = try XCTUnwrap(CGDataProvider(data: bytes as CFData))
        let space = try XCTUnwrap(CGColorSpace(name: profile))
        return try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                     bytesPerRow: row, space: space,
                                     bitmapInfo: .init(rawValue: alpha.rawValue | order.rawValue),
                                     provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    func testPaddedRowsIgnoreOnlyPadding() throws {
        let packed = try image(3, 2)
        let padded = try image(3, 2, stride: 20) { $0[12] = 0; $0[39] = 0 }
        XCTAssertTrue(CapturePixelProof.identical(packed, padded))
        let altered = try image(3, 2, stride: 20) { $0[20] = 254 }
        XCTAssertFalse(CapturePixelProof.identical(packed, altered))
    }

    func testOffsetCropIncludesTheLastPixelButNotTheSurroundingImage() throws {
        let rect = CGRect(x: 2, y: 1, width: 3, height: 2)
        let parent = try image(8, 4, stride: 40) { data in
            data[0] = 10
            data[40 + 2 * 4] = 20
            data[40 + 5 * 4] = 30
            data[80 + 4 * 4] = 40
            data[120] = 50
        }
        let crop = try XCTUnwrap(parent.cropping(to: rect))
        let same = try image(3, 2) { $0[0] = 20; $0[20] = 40 }
        let different = try image(3, 2) { $0[0] = 20; $0[20] = 41 }
        XCTAssertTrue(CapturePixelProof.identical(crop, same))
        XCTAssertFalse(CapturePixelProof.identical(crop, different))
    }

    func testRejectsDifferentGeometryProfilesAndFormats() throws {
        let source = try image(4, 2)
        XCTAssertFalse(CapturePixelProof.identical(source, try image(2, 4)))
        XCTAssertFalse(CapturePixelProof.identical(source, try image(4, 2, profile: CGColorSpace.displayP3)))
        XCTAssertFalse(CapturePixelProof.identical(source, try image(4, 2, alpha: .noneSkipFirst)))
        XCTAssertFalse(CapturePixelProof.identical(source, try image(4, 2, order: .order32Big)))
        let gray = try XCTUnwrap(CGContext(data: nil, width: 4, height: 2, bitsPerComponent: 8,
                                          bytesPerRow: 4, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue)?.makeImage())
        XCTAssertFalse(CapturePixelProof.identical(gray, gray))
    }

    func testOneUnitDifferenceAtFarCornerOf4KDisplayP3() throws {
        let source = try image(3840, 2160, profile: CGColorSpace.displayP3)
        XCTAssertTrue(CapturePixelProof.identical(source, try image(3840, 2160, profile: CGColorSpace.displayP3)))
        let changed = try image(3840, 2160, profile: CGColorSpace.displayP3) { $0[$0.count - 4] = 254 }
        XCTAssertFalse(CapturePixelProof.identical(source, changed))
    }
}

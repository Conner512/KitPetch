import AppKit
import CoreVideo
import Vision
import XCTest
@testable import KitPetch

final class QRPreviewTests: XCTestCase {
    private let one = ShotQRCode(payload: "https://example.test/one", bounds: CGRect(x: 48, y: 60, width: 200, height: 200))
    private let two = ShotQRCode(payload: "https://example.test/two", bounds: CGRect(x: 580, y: 230, width: 200, height: 200))

    func testVisionAndCoreImageCoordinatesKeepDistinctRotatedTargets() throws {
        let tile = CGRect(x: 90, y: 140, width: 1000, height: 800)
        let points = [CGPoint(x: 0.2, y: 0.75), CGPoint(x: 0.3, y: 0.625),
                      CGPoint(x: 0.2, y: 0.5), CGPoint(x: 0.1, y: 0.625)]
        let code = try XCTUnwrap(ShotQRCode(payload: "1", bottomLeftPoints: points, in: tile, normalized: true))
        XCTAssertEqual(code.bounds, CGRect(x: 190, y: 340, width: 200, height: 200))
        let second = try XCTUnwrap(ShotQRCode(payload: "2", bottomLeftPoints: points.map {
            CGPoint(x: $0.x * 1000 + 120, y: $0.y * 800 - 120)
        }, in: tile, normalized: false))
        XCTAssertTrue(code.bounds.intersects(second.bounds))
        XCTAssertTrue(code.contains(CGPoint(x: 317, y: 463)))
        XCTAssertFalse(second.contains(CGPoint(x: 317, y: 463)))
        XCTAssertFalse(code.contains(CGPoint(x: 379, y: 528)))
        XCTAssertTrue(second.contains(CGPoint(x: 379, y: 528)))
        XCTAssertFalse(QRScanner.duplicates(code, second))
        XCTAssertNil(ShotQRCode(payload: nil, bottomLeftPoints: points, in: tile, normalized: true))
        XCTAssertNil(ShotQRCode(payload: "", bottomLeftPoints: points, in: tile, normalized: true))
        XCTAssertNil(ShotQRCode(payload: "x", bottomLeftPoints: [.zero, .zero, .zero, .zero], in: tile, normalized: true))
    }

    func testTilesOverlapAcrossSeamsAndSuppressOnlyDuplicatesAtSamePosition() {
        let tiles = QRScanner.tiles(width: 4096, height: 8000)
        XCTAssertEqual(tiles.reduce(CGRect.null) { $0.union($1) }, CGRect(x: 0, y: 0, width: 4096, height: 8000))
        XCTAssertTrue(tiles.allSatisfy { $0.width <= 3584 && $0.height <= 3584 })
        let across = CGRect(x: 1800, y: 1600, width: 500, height: 600)
        XCTAssertGreaterThan(tiles.filter { $0.contains(across) }.count, 1)
        XCTAssertTrue(QRScanner.duplicates(one, ShotQRCode(payload: one.payload, bounds: one.bounds.offsetBy(dx: 2, dy: -3))))
        XCTAssertFalse(QRScanner.duplicates(one, ShotQRCode(payload: two.payload, bounds: one.bounds)))
        XCTAssertFalse(QRScanner.duplicates(one, ShotQRCode(payload: one.payload, bounds: two.bounds)))
    }

    func testScalingLetterboxingRetinaZoomAndPan() {
        for density in [CGFloat(1), 2] {
            for size in [CGSize(width: 390, height: 300), CGSize(width: 843, height: 600),
                         CGSize(width: 1800, height: 1400)] {
                let view = QRViewport(pixels: CGSize(width: 828, height: 480), size: size, density: density)
                XCTAssertNil(view.hit(CGPoint(x: 1, y: 1), codes: [one, two]))
                for code in [one, two] {
                    let frame = view.project(code.bounds)
                    for x in [frame.minX + 1, frame.midX, frame.maxX - 1] {
                        for y in [frame.minY + 1, frame.midY, frame.maxY - 1] {
                            let click = CGPoint(x: x, y: y)
                            XCTAssertEqual(view.hit(click, codes: [one, two])?.payload, code.payload)
                            let zoomed = view.zoomed(by: 2.3, around: click)
                            XCTAssertEqual(zoomed.hit(click, codes: [one, two])?.payload, code.payload)
                        }
                    }
                }
            }
        }
    }

    func testCardStaysWithinWindowAndAvoidsBothTargetsAtEdges() {
        let size = CGSize(width: 828, height: 480)
        let view = QRViewport(pixels: size, size: size, density: 2)
        let safe = CGRect(origin: .zero, size: size).insetBy(dx: 12, dy: 12)
        for code in [one, two] {
            for height in [CGFloat(132), 239] {
                let card = view.placement(for: code, among: [one, two], card: CGSize(width: 344, height: height))
                XCTAssertTrue(safe.contains(card))
                XCTAssertFalse(view.project(one.bounds).intersects(card))
                XCTAssertFalse(view.project(two.bounds).intersects(card))
            }
        }
        let zoom = QRViewport(pixels: size, size: size, density: 1, scale: 3, pan: CGPoint(x: 916, y: 460))
        let clipped = zoom.placement(for: two, among: [one, two], card: CGSize(width: 344, height: 239))
        XCTAssertTrue(safe.contains(clipped))
    }

    func testOnlyUnambiguousHTTPOrHTTPSCanOfferOpen() {
        func code(_ text: String) -> ShotQRCode { .init(payload: text, bounds: .zero) }
        XCTAssertEqual(code("HTTPS://example.test/path?q=1#anchor").domain, "example.test")
        XCTAssertEqual(code("http://127.0.0.1:8080/").domain, "127.0.0.1:8080")
        XCTAssertEqual(code("https://[::1]:8443/").domain, "[::1]:8443")
        XCTAssertEqual(code("https://例子.中国/你好").domain, "xn--fsqu00a.xn--fiqs8s")
        for unsafe in ["WIFI:T:WPA;S:synthetic;P:secret;;", "weixin://login/sample", "alipays://sample",
                       "example.test", "javascript:alert(0)", "file:///tmp/image", "mailto:user@example.test",
                       "https://", "https://example.test:9999999999999999999999999999", "https://example.test:99999",
                       "https://[bad::::ip]/", "https://user:pass@example.test", "https://example.test%40evil.test",
                       "https://example.test\\@evil.test", "https://host\nsomething", "https://a..b", " https://host",
                       "https://host/\u{202e}spoof", "文字 https://example.test"] {
            XCTAssertNil(code(unsafe).webURL, unsafe)
            XCTAssertNil(code(unsafe).domain, unsafe)
        }
    }

    @MainActor func testOpenAndCopyActOnlyOnCurrentlySelectedCode() {
        let text = ShotQRCode(payload: "WIFI:T:WPA;S:sample;P:example;;", bounds: .zero)
        var copies = [String](), opens = [URL]()
        var finishOpen: ((Bool) -> Void)?
        let state = QRPreviewSession(codes: [one, two, text], copy: { copies.append($0); return true },
                                     open: { opens.append($0); finishOpen = $1 })
        state.select(one)
        state.toggle(one.id)
        XCTAssertTrue(state.expanded)
        state.select(two)
        XCTAssertFalse(state.expanded)
        state.openWeb(one.id)
        state.copyContent(one.id)
        XCTAssertTrue(copies.isEmpty)
        XCTAssertTrue(opens.isEmpty)
        state.toggle(two.id)
        state.copyContent(two.id)
        XCTAssertEqual(copies, [two.payload])
        XCTAssertEqual(state.feedback, "已复制")
        XCTAssertTrue(opens.isEmpty)
        state.openWeb(two.id)
        finishOpen?(false)
        XCTAssertTrue(state.openFailed)
        XCTAssertEqual(state.feedback, "已复制")
        state.select(text)
        finishOpen?(false)
        XCTAssertFalse(state.openFailed)
        XCTAssertNil(state.feedback)
        state.openWeb(text.id)
        state.copyContent(text.id)
        state.select(nil)
        state.copyContent(text.id)
        state.openWeb(two.id)
        XCTAssertEqual(copies, [two.payload, text.payload])
        XCTAssertEqual(opens.map(\.absoluteString), [two.payload])
    }

    @MainActor func testReplacingWindowClosesOldSessionExactlyOnceAndRetiresActions() throws {
        _ = NSApplication.shared
        let image = try fixture(2)
        var window: NSWindow?
        let controller = QRPreviewController(present: { window = $0 })
        var closed = 0
        let copy: (String) -> Bool = { _ in XCTFail("Only explicit copy may access content"); return false }
        controller.show(image: image, codes: [], copy: copy)
        XCTAssertNil(window)
        controller.show(image: image, codes: [one], copy: copy) { closed += 1 }
        let old = try XCTUnwrap(window?.contentView as? QRPreviewSurface)
        old.session.select(one)
        controller.show(image: image, codes: [two], copy: copy) { closed += 1 }
        XCTAssertEqual(closed, 1)
        XCTAssertNil(old.session.selected)
        old.session.copyContent(one.id)
        let new = try XCTUnwrap(window?.contentView as? QRPreviewSurface)
        XCTAssertNil(new.session.selected)
        XCTAssertEqual(new.session.codes, [two])
        new.session.select(two)
        new.cancelOperation(nil)
        XCTAssertNil(new.session.selected)
        XCTAssertEqual(closed, 1)
        controller.close()
        controller.close()
        XCTAssertFalse(controller.isVisible)
        XCTAssertEqual(closed, 2)
    }

    func testCancelledOrTimedOutWorkDoesNotReturnResults() async throws {
        let code = one
        let timeout = await QRScanner.scan(timeout: .milliseconds(10)) {
            try? await Task.sleep(for: .seconds(5))
            return [code]
        }
        XCTAssertTrue(timeout.isEmpty)
        let task = Task {
            await QRScanner.scan {
                try? await Task.sleep(for: .seconds(5))
                return [code]
            }
        }
        task.cancel()
        let cancelled = await task.value
        XCTAssertTrue(cancelled.isEmpty)
        let quick = await QRScanner.scan { [code] }
        XCTAssertEqual(quick, [code])
    }

    func testBlankImageGivesNoCodes() async throws {
        let codes = await QRScanner.detect(try fixture(0))
        XCTAssertTrue(codes.isEmpty)
    }

    func testSystemDetectionOnSingleAndMultipleRealQRCodes() async throws {
        let image = try fixture(1)
        let single = await QRScanner.detect(image)
        let pair = await QRScanner.detect(try fixture(2))
        if single.isEmpty && pair.isEmpty {
            let baseline = VNImageRequestHandler(cgImage: image, orientation: .up)
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(kCFAllocatorDefault, 128, 128, kCVPixelFormatType_32BGRA,
                                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
            if status == kCVReturnAllocationFailed, (try? baseline.perform([VNDetectBarcodesRequest()])) == nil {
                throw XCTSkip("System barcode detection unavailable. Independent IOSurface allocation failed (\(status)).")
            }
        }
        XCTAssertEqual(single.map(\.payload), [one.payload])
        XCTAssertEqual(pair.map(\.payload).sorted(), [one.payload, two.payload])
        for code in [one, two] {
            let point = CGPoint(x: code.bounds.midX, y: code.bounds.midY)
            XCTAssertEqual(pair.filter { $0.contains(point) }.map(\.payload), [code.payload])
        }
    }

    @MainActor func testOffscreenOriginalImageAndCardSwitchInLightAndDark() async throws {
        _ = NSApplication.shared
        let frame = CGRect(x: 0, y: 0, width: 852, height: 504)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let session = QRPreviewSession(codes: [one, two], copy: { _ in XCTFail(); return false },
                                       open: { _, _ in XCTFail() })
        let surface = QRPreviewSurface(frame: frame, image: try fixture(2, patterned: true), session: session)
        window.contentView = surface
        func click(_ point: CGPoint) throws {
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: surface.convert(point, to: nil),
                    modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: 1))
            }
            surface.mouseDown(with: try event(.leftMouseDown))
            surface.mouseUp(with: try event(.leftMouseUp))
        }
        XCTAssertTrue(surface.subviews.isEmpty)
        XCTAssertNil(session.selected)
        for code in [one, two] {
            let dark = code == two
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let area = surface.map.project(code.bounds)
            try click(CGPoint(x: area.minX + 7, y: area.minY + 3))
            XCTAssertEqual(session.selected?.id, code.id)
            XCTAssertFalse(session.expanded)
            XCTAssertEqual(surface.subviews.count, 1)
            if dark { session.toggle(code.id) }
            let card = try XCTUnwrap(surface.subviews.first)
            try await Task.sleep(for: .milliseconds(100))
            surface.layoutSubtreeIfNeeded()
            XCTAssertTrue(surface.bounds.contains(card.frame))
            XCTAssertFalse(card.frame.intersects(area))
            XCTAssertFalse(window.isVisible)
            if let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"], !path.isEmpty {
                let folder = URL(fileURLWithPath: path, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let bitmap = try XCTUnwrap(surface.bitmapImageRepForCachingDisplay(in: surface.bounds))
                surface.cacheDisplay(in: surface.bounds, to: bitmap)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: folder.appendingPathComponent(dark ? "QRPreviewDark.png" : "QRPreview.png"), options: .atomic)
            }
        }
        try click(CGPoint(x: 35, y: 400))
        XCTAssertNil(session.selected)
        XCTAssertTrue(surface.subviews.isEmpty)
    }

    // Fixed QR matrices for the two example.test addresses. Drawing their
    // modules directly avoids depending on a second image-decoding framework.
    private func fixture(_ count: Int, patterned: Bool = false) throws -> CGImage {
        let matrices: [[UInt32]] = [
            [0x1fd717f, 0x1057041, 0x1747c5d, 0x1757f5d, 0x174635d,
             0x1046141, 0x1fd557f, 0x0019300, 0x16e474b, 0x079a4a2,
             0x11f61f0, 0x0d0080c, 0x137aad7, 0x0d0eff1, 0x0d6d516,
             0x16957f1, 0x015ebff, 0x001d115, 0x1fdbd57, 0x1059312,
             0x174a5f9, 0x1755adf, 0x17578d6, 0x1041ad4, 0x1fddcff],
            [0x1fcec7f, 0x1053441, 0x175575d, 0x175185d, 0x174855d,
             0x104b841, 0x1fd557f, 0x0011700, 0x1052cce, 0x069d3be,
             0x00f572b, 0x0826169, 0x0d60761, 0x1e29b22, 0x14f4e7b,
             0x16290ed, 0x17c9df4, 0x0014510, 0x1fcd951, 0x104e311,
             0x1743ff4, 0x174d1c3, 0x1744e0d, 0x104a7b1, 0x1fd5149]
        ]
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 828, height: 480, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 828, height: 480))
        if patterned {
            let gradient = try XCTUnwrap(CGGradient(colorSpace: CGColorSpaceCreateDeviceRGB(),
                colorComponents: [0.19, 0.79, 0.79, 1, 0.13, 0.43, 0.83, 1, 0.06, 0.14, 0.37, 1],
                locations: nil, count: 3))
            ctx.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 828, y: 480), options: [])
            ctx.setStrokeColor(gray: 1, alpha: 0.68)
            ctx.setLineWidth(1)
            for i in stride(from: 20, through: 880, by: 11) {
                ctx.strokeEllipse(in: CGRect(x: 520 - i, y: -310, width: 2 * i, height: 310 + i))
            }
        }
        for (bounds, matrix) in zip([one.bounds, two.bounds], matrices.prefix(count)) {
            let frame = CGRect(x: bounds.minX, y: 480 - bounds.maxY, width: bounds.width, height: bounds.height)
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.addPath(CGPath(roundedRect: frame.insetBy(dx: -36, dy: -36), cornerWidth: 24,
                               cornerHeight: 24, transform: nil))
            ctx.fillPath()
            ctx.setFillColor(gray: 0, alpha: 1)
            for (j, row) in matrix.enumerated() {
                for i in 0..<25 where row & (1 << (24 - i)) != 0 {
                    ctx.fill(CGRect(x: frame.minX + CGFloat(i * 8), y: frame.maxY - CGFloat(j + 1) * 8,
                                    width: 8, height: 8))
                }
            }
        }
        return try XCTUnwrap(ctx.makeImage())
    }
}

import AppKit
import CoreGraphics
import XCTest
@testable import KitPetch

final class ComparisonPrecisionRecallTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    func testExtremeCachedBoundsAreClampedBeforeIntegerConversion() throws {
        let full = CGRect(x: 0, y: 0, width: 800, height: 600)
        let outside = CGRect(x: CGFloat.greatestFiniteMagnitude, y: 0, width: 100, height: 100)
        XCTAssertEqual(ComparisonFeatures.sanitizeContentRect(outside, width: 800, height: 600), full)
        let large = CGRect(x: 10, y: 20, width: CGFloat.greatestFiniteMagnitude, height: 100)
        XCTAssertEqual(ComparisonFeatures.sanitizeContentRect(large, width: 800, height: 600),
                       CGRect(x: 10, y: 20, width: 790, height: 100))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func makeContext(_ width: Int, _ height: Int) throws -> CGContext {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx
    }

    private func drawWallpaper(_ ctx: CGContext, rect: CGRect, seed: UInt64,
                               rBias: Double, gBias: Double, bBias: Double) {
        var s = seed
        func rnd(_ n: Int) -> Int {
            s = s &* 6364136223846793005 &+ 1442695040888963407
            return Int((s >> 32) % UInt64(max(1, n)))
        }
        ctx.saveGState()
        ctx.clip(to: rect)
        ctx.setFillColor(red: rBias * 0.3, green: gBias * 0.3, blue: bBias * 0.35, alpha: 1)
        ctx.fill(rect)
        let cols = max(1, Int(rect.width) / 36), rows = max(1, Int(rect.height) / 28)
        for ry in 0...rows {
            for rx in 0...cols {
                let x = Int(rect.minX) + rx * 36 + rnd(12)
                let y = Int(rect.minY) + ry * 28 + rnd(10)
                let v = Double(40 + rnd(200)) / 255.0
                ctx.setFillColor(red: min(1, v * (0.6 + rBias)),
                                 green: min(1, v * (0.6 + gBias)),
                                 blue: min(1, v * (0.6 + bBias)), alpha: 1)
                ctx.fill(CGRect(x: x, y: y, width: 6 + rnd(20), height: 6 + rnd(16)))
            }
        }
        ctx.restoreGState()
    }

    private func drawDocument(_ ctx: CGContext, rect: CGRect, seed: UInt64, bg: Double = 1.0) {
        var s = seed
        func rnd(_ n: Int) -> Int {
            s = s &* 6364136223846793005 &+ 1442695040888963407
            return Int((s >> 32) % UInt64(max(1, n)))
        }
        ctx.saveGState()
        ctx.clip(to: rect)
        ctx.setFillColor(red: bg, green: bg, blue: bg, alpha: 1)
        ctx.fill(rect)
        for y in stride(from: Int(rect.minY) + 12, to: Int(rect.maxY) - 16, by: 28) {
            var x = Int(rect.minX) + 16
            for _ in 0..<(4 + rnd(10)) {
                let len = 14 + rnd(52)
                if x + len > Int(rect.maxX) - 16 { break }
                let fg = bg > 0.5 ? Double(20 + rnd(90)) / 255.0 : Double(160 + rnd(85)) / 255.0
                for gx in stride(from: x, to: x + len, by: 7) {
                    ctx.setFillColor(red: fg, green: fg, blue: fg, alpha: 1)
                    ctx.fill(CGRect(x: gx, y: y + rnd(4), width: 3 + rnd(3), height: 8 + rnd(6)))
                }
                x += len + 8 + rnd(10)
            }
        }
        ctx.restoreGState()
    }

    private func appWindow(bodySeed: UInt64, sparseBody: Bool = false, editPatch: Bool = false) throws -> CGImage {
        let w = 1200, h = 800
        let ctx = try makeContext(w, h)
        drawDocument(ctx, rect: CGRect(x: 0, y: 32, width: 240, height: h - 88), seed: 555, bg: 0.93)
        drawDocument(ctx, rect: CGRect(x: 0, y: h - 56, width: w, height: 56), seed: 556, bg: 0.90)
        drawDocument(ctx, rect: CGRect(x: 0, y: 0, width: w, height: 32), seed: 557, bg: 0.90)
        let body = CGRect(x: 240, y: 32, width: w - 240, height: h - 88)
        if sparseBody {
            ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            ctx.fill(body)
            drawDocument(ctx, rect: CGRect(x: 640, y: 380, width: 140, height: 44), seed: bodySeed, bg: 0.95)
        } else {
            drawDocument(ctx, rect: body, seed: bodySeed, bg: 1.0)
            if editPatch {
                drawDocument(ctx, rect: CGRect(x: 360, y: 320, width: 360, height: 170), seed: 9999, bg: 0.94)
            }
        }
        return try XCTUnwrap(ctx.makeImage())
    }

    @MainActor private func settle(_ service: ComparisonService, _ session: ComparisonSession) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while service.busy || session.searching || session.selecting {
            guard ContinuousClock.now < deadline else { throw CocoaError(.executableRuntimeMismatch) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testWindowWallpaperBordersNeverMatchUnrelatedWindowsButSurviveWallpaperChange() throws {
        let wallpaperCtx = try makeContext(1400, 1000)
        drawWallpaper(wallpaperCtx, rect: CGRect(x: 0, y: 0, width: 1400, height: 1000),
                      seed: 777, rBias: 0.2, gBias: 0.6, bBias: 0.9)
        let wallpaperA = ShotBackground.wallpaper(try XCTUnwrap(wallpaperCtx.makeImage()))

        let altWallpaperCtx = try makeContext(1400, 1000)
        drawWallpaper(altWallpaperCtx, rect: CGRect(x: 0, y: 0, width: 1400, height: 1000),
                      seed: 3333, rBias: 0.9, gBias: 0.2, bBias: 0.2)
        let wallpaperB = ShotBackground.wallpaper(try XCTUnwrap(altWallpaperCtx.makeImage()))

        let rawA = try appWindow(bodySeed: 101)
        let rawB = try appWindow(bodySeed: 202)
        let rawAEdited = try appWindow(bodySeed: 101, editPatch: true)

        func compose(_ cg: CGImage, _ bg: ShotBackground) throws -> (CGImage, CGRect) {
            let logical = CGSize(width: cg.width / 2, height: cg.height / 2)
            let ns = StillFormat.image(cg, logicalSize: logical)
            var styled = bg
            styled.padding = 56
            styled.shadow = 22
            styled.cornerRadius = 0
            let comp = WindowComposition(original: ns, background: styled)
            let roi = try XCTUnwrap(comp.contentRect)
            let output = try XCTUnwrap(styled.applying(to: ns).flatMap(StillFormat.pixels))
            return (output, roi)
        }

        let (shotA, roiA) = try compose(rawA, wallpaperA)
        let (shotB, roiB) = try compose(rawB, wallpaperA)
        let (shotANewWP, roiANew) = try compose(rawAEdited, wallpaperB)

        let featA = ComparisonFeatures.extract(shotA, contentRect: roiA)
        let featB = ComparisonFeatures.extract(shotB, contentRect: roiB)
        XCTAssertNil(featA.match(featB))
        XCTAssertNil(ComparisonFeatures.extract(shotA).match(ComparisonFeatures.extract(shotB)))

        let featANew = ComparisonFeatures.extract(shotANewWP, contentRect: roiANew)
        let match = try XCTUnwrap(featANew.match(featA))
        XCTAssertTrue(match.confident)
        let aligned = try XCTUnwrap(featANew.verifiedAlignment(with: featA, currentImage: shotANewWP, oldImage: shotA))
        XCTAssertEqual(aligned.scale, 1, accuracy: 0.001)
    }

    func testSharedSidebarToolbarSparseDialogAndFullscreenMenuDockAreRejected() throws {
        let docA = ComparisonFeatures.extract(try appWindow(bodySeed: 1001))
        let docB = ComparisonFeatures.extract(try appWindow(bodySeed: 2002))
        let sparse = ComparisonFeatures.extract(try appWindow(bodySeed: 3003, sparseBody: true))
        XCTAssertNil(docA.match(docB))
        XCTAssertNil(sparse.match(docA))
        XCTAssertNil(docA.match(sparse))

        func fullscreen(_ seed: UInt64) throws -> ComparisonFeatures {
            let w = 1920, h = 1200
            let ctx = try makeContext(w, h)
            drawWallpaper(ctx, rect: CGRect(x: 0, y: 0, width: w, height: h), seed: 888, rBias: 0.3, gBias: 0.5, bBias: 0.8)
            drawDocument(ctx, rect: CGRect(x: 0, y: h - 36, width: w, height: 36), seed: 901, bg: 0.88)
            drawWallpaper(ctx, rect: CGRect(x: 420, y: 10, width: 1080, height: 76), seed: 902, rBias: 0.9, gBias: 0.7, bBias: 0.4)
            drawDocument(ctx, rect: CGRect(x: 140, y: 110, width: w - 280, height: h - 170), seed: seed, bg: 0.99)
            return ComparisonFeatures.extract(try XCTUnwrap(ctx.makeImage()))
        }
        XCTAssertNil(try fullscreen(11).match(try fullscreen(22)))
    }

    func testShiftedManualRegionEditAndLowCornerChartChangesUnlockSlider() throws {
        let before = try appWindow(bodySeed: 1001)
        let after = try appWindow(bodySeed: 1001, editPatch: true)
        let reg1 = try XCTUnwrap(before.cropping(to: CGRect(x: 260, y: 120, width: 700, height: 500)))
        let reg2 = try XCTUnwrap(after.cropping(to: CGRect(x: 284, y: 138, width: 710, height: 495)))
        let f1 = ComparisonFeatures.extract(reg1), f2 = ComparisonFeatures.extract(reg2)
        let match = try XCTUnwrap(f2.match(f1))
        XCTAssertTrue(match.confident)
        let alignment = try XCTUnwrap(f2.verifiedAlignment(with: f1, currentImage: reg2, oldImage: reg1))
        XCTAssertEqual(alignment.offset.x, 24, accuracy: 2)
        XCTAssertEqual(alignment.offset.y, 18, accuracy: 2)

        // Low-corner smooth chart card: rescues genuine update while rejecting unrelated color/curve chart.
        func smoothChart(variant: Int) throws -> CGImage {
            let w = 640, h = 420
            let ctx = try makeContext(w, h)
            ctx.setFillColor(red: 0.97, green: 0.98, blue: 1.0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.setLineWidth(5)
            ctx.setLineCap(.round)
            ctx.setStrokeColor(red: variant == 2 ? 0.92 : 0.16,
                               green: variant == 2 ? 0.25 : 0.48,
                               blue: variant == 2 ? 0.18 : 0.90, alpha: 1)
            ctx.move(to: CGPoint(x: 48, y: 90))
            for i in 1...12 {
                let x = CGFloat(48 + i * 45)
                let base = variant == 2
                    ? 320 - CGFloat((i * 37) % 210)
                    : 100 + CGFloat(sin(Double(i) * 0.55) * 95 + Double(i * 11))
                let y = (variant == 1 && i == 8) ? base + 36 : base
                ctx.addLine(to: CGPoint(x: x, y: y))
            }
            ctx.strokePath()
            return try XCTUnwrap(ctx.makeImage())
        }
        let chart0 = try smoothChart(variant: 0)
        let chart1 = try smoothChart(variant: 1)
        let chart2 = try smoothChart(variant: 2)
        let fc0 = ComparisonFeatures.extract(chart0)
        let fc1 = ComparisonFeatures.extract(chart1)
        let fc2 = ComparisonFeatures.extract(chart2)
        XCTAssertNotNil(fc1.match(fc0))
        XCTAssertNil(fc2.match(fc0))
    }

    @MainActor func testAutoSelectPreselectsHighConfidenceTopMatchAndRebuildsOldVersionDescriptors() async throws {
        _ = NSApplication.shared
        var prefs = Preferences()
        prefs.comparison.enabled = true
        let folder = directory.appendingPathComponent("auto")
        let before = try appWindow(bodySeed: 707)
        let unrelated = try appWindow(bodySeed: 808)
        let current = try appWindow(bodySeed: 707, editPatch: true)

        // Seed an older record with a v1/stale descriptor blob to verify automatic lazy migration.
        let legacyID = UUID()
        do {
            let store = ComparisonStore(directory: folder)
            let png = try XCTUnwrap(StillFormat.pngData(before, dpi: nil))
            let thumb = try XCTUnwrap(ComparisonPixels.thumbnail(before))
            let record = ComparisonRecord(id: legacyID, date: Date().addingTimeInterval(-60), source: "app",
                                          width: before.width, height: before.height, scale: 2, expiresAt: nil)
            try store.save(record, png: png, thumbnail: thumb, limit: .max)
            var oldBlob = Data([1, 0, 0, 0])
            oldBlob.append(Data(repeating: 0, count: 60))
            try store.saveFeatures(oldBlob, for: legacyID, limit: .max)
        }

        let service = ComparisonService(directory: folder)
        service.configure(prefs)
        let distractorRef = ShotReference(id: nil)
        let distractorImg = StillFormat.image(unrelated, logicalSize: CGSize(width: unrelated.width, height: unrelated.height))
        XCTAssertTrue(service.enqueue(distractorImg, reference: distractorRef, source: "app", png: nil))

        let session = ComparisonSession(current: current, date: Date())
        session.start(service, id: UUID(), autoSelect: true)
        try await settle(service, session)

        let rebuilt = await service.repository.rebuildReads
        // 1 rebuild for the migrated v1 record + 1 background index extraction for the newly enqueued shot.
        XCTAssertEqual(rebuilt, 2)
        XCTAssertEqual(session.candidates.map(\.id), [legacyID])
        XCTAssertEqual(session.selectedID, legacyID)
        XCTAssertNotNil(session.old)
        XCTAssertNotNil(session.alignment)
        session.close()
    }
}

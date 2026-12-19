import AppKit
import SwiftUI
import XCTest
@testable import KitPetch

final class ComparisonViewTests: XCTestCase {
    func testTranslationScalingAndClampingToCommonPixels() throws {
        let current = CGSize(width: 640, height: 400), old = CGSize(width: 1500, height: 900)
        let requested = CGRect(x: -20, y: -20, width: 800, height: 520)
        let region = try XCTUnwrap(ComparisonRegion(current: current, old: old,
            alignment: .init(scale: 2, offset: CGPoint(x: -40, y: 120), overlap: requested)))
        XCTAssertEqual(region.old, CGRect(x: 20, y: -60, width: 750, height: 450))
        XCTAssertEqual(region.overlap, CGRect(x: 20, y: 0, width: 620, height: 390))
        let projected = ComparisonProjection(document: region.overlap, size: CGSize(width: 900, height: 600),
                                             density: 2, level: 1, pan: .zero)
        XCTAssertEqual(projected.frame.size, CGSize(width: 310, height: 195))
        XCTAssertEqual(projected.project(region.old).minY, projected.frame.minY - 30)
        XCTAssertEqual(projected.project(region.current).minX, projected.frame.minX - 10)
        for scale in [CGFloat.nan, .infinity, 0, -1] {
            XCTAssertNil(ComparisonRegion(current: current, old: old,
                alignment: .init(scale: scale, offset: .zero, overlap: requested)))
        }
        XCTAssertNil(ComparisonRegion(current: current, old: old,
            alignment: .init(scale: 1, offset: CGPoint(x: 2000, y: 0), overlap: requested)))
    }

    func testZoomAndPanOnLongCapture() {
        let doc = CGRect(x: 90, y: 10, width: 1024, height: 30_000)
        let viewport = CGSize(width: 508, height: 350)
        let fit = ComparisonProjection(document: doc, size: viewport, density: 2,
                                       level: nil, pan: CGPoint(x: 0, y: 400))
        XCTAssertLessThan(fit.scale, 0.05)
        XCTAssertTrue(CGRect(origin: .zero, size: viewport).contains(fit.frame))
        XCTAssertEqual(fit.pan, .zero)
        let zoomed = ComparisonProjection(document: doc, size: viewport, density: 2, level: 8,
                                          pan: CGPoint(x: -1_000_000, y: 1_000_000))
        XCTAssertEqual(zoomed.frame.maxX, viewport.width)
        XCTAssertEqual(zoomed.frame.minY, 0)
        XCTAssertEqual(zoomed.frame.height, 120_000)
    }

    @MainActor func testDividerRevealsOnlyTheRequestedImage() throws {
        _ = NSApplication.shared
        func tile(_ color: CGColor) throws -> CGImage {
            let cg = try XCTUnwrap(CGContext(data: nil, width: 200, height: 180, bitsPerComponent: 8,
                bytesPerRow: 800, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            cg.setFillColor(color)
            cg.fill(CGRect(x: 0, y: 0, width: 200, height: 180))
            return try XCTUnwrap(cg.makeImage())
        }
        let old = try tile(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        let current = try tile(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        let size = CGSize(width: 200, height: 180)
        let region = try XCTUnwrap(ComparisonRegion(current: size, old: size,
            alignment: .init(scale: 1, offset: .zero, overlap: CGRect(x: 24, y: 5, width: 152, height: 170))))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let surface = ComparisonCanvas.Surface(frame: CGRect(origin: .zero, size: size))
        window.contentView = surface
        surface.update(.init(image: current, previous: old, region: region, density: 1, zoom: .constant(1)))
        func pixel(_ x: CGFloat) throws -> NSColor {
            let rep = try XCTUnwrap(surface.bitmapImageRepForCachingDisplay(in: surface.bounds))
            surface.cacheDisplay(in: surface.bounds, to: rep)
            return try XCTUnwrap(rep.colorAt(x: Int(CGFloat(rep.pixelsWide) * x / size.width),
                                             y: rep.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        }
        XCTAssertGreaterThan(try pixel(46).redComponent, 0.95)
        XCTAssertGreaterThan(try pixel(150).blueComponent, 0.95)
        XCTAssertLessThan(try pixel(8).saturationComponent, 0.5)
        for _ in 0..<12 { XCTAssertTrue(surface.accessibilityPerformIncrement()) }
        XCTAssertGreaterThan(try pixel(150).redComponent, 0.95)
        for _ in 0..<24 { XCTAssertTrue(surface.accessibilityPerformDecrement()) }
        XCTAssertGreaterThan(try pixel(46).blueComponent, 0.95)
        for _ in 0..<10 { XCTAssertTrue(surface.accessibilityPerformIncrement()) }
        let now = Date()
        let pair = ComparisonWorkspace(old: old, current: current,
                                       order: .init(reference: now.addingTimeInterval(-60), current: now))
        surface.update(.init(image: current, previous: old, region: region, density: 1, zoom: .constant(1), pair: pair))
        XCTAssertGreaterThan(try pixel(46).blueComponent, 0.95)
        XCTAssertGreaterThan(try pixel(150).redComponent, 0.95)
        XCTAssertFalse(window.isVisible)
    }

    @MainActor func testManualChoiceAndOffscreenComparisonLayouts() async throws {
        _ = NSApplication.shared
        func sample(_ revision: Int) throws -> CGImage {
            let renderer = ImageRenderer(content: SampleScreen(revision: revision))
            renderer.scale = 2
            return try XCTUnwrap(renderer.cgImage)
        }
        let image = try sample(0), old = try sample(1), other = try sample(2)
        let model = ComparisonSession(current: image, date: Date(timeIntervalSince1970: 1_797_485_106))
        model.status = nil
        model.searching = false
        let candidates = (0..<16).map { index in
            ComparisonCandidate(id: UUID(), date: model.date.addingTimeInterval(-Double(520 + index * 4260)),
                                width: image.width, height: image.height)
        }
        model.candidates = [candidates[0]]
        let view = ComparisonView(session: model, thumbnailProvider: { id in
            (candidates.firstIndex { $0.id == id } ?? 0).isMultiple(of: 2) ? old : other
        })
        let host = NSHostingView(rootView: view.environment(\.controlActiveState, .key))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 740, height: 460),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.title = "截图对照"
        host.sizingOptions = []
        window.contentView = host
        func render(_ name: String) async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
            let surface = try XCTUnwrap(host.superview)
            surface.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(surface.bitmapImageRepForCachingDisplay(in: surface.bounds))
            surface.cacheDisplay(in: surface.bounds, to: rep)
            let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(data.count, 5000)
            XCTAssertFalse(window.isVisible)
            if let dir = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] {
                let folder = URL(fileURLWithPath: dir, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try data.write(to: folder.appendingPathComponent(name + ".png"))
            }
        }
        try await render("ComparisonPicker")
        XCTAssertNil(model.selectedID)
        XCTAssertNil(model.old)
        model.selectedID = candidates[0].id
        model.old = old
        model.alignment = .init(scale: 1, offset: .zero, overlap: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        model.candidates = candidates
        try await render("ComparisonSliderCompact")
        window.setContentSize(CGSize(width: 1060, height: 720))
        try await render("ComparisonSlider")
        model.alignment = nil
        window.appearance = NSAppearance(named: .darkAqua)
        try await render("ComparisonSideBySide")
        let pair = try XCTUnwrap(model.workspace)
        pair.choose(.rectangle)
        pair.canvas(.history).document.put(EditorMark(kind: .rect, a: CGPoint(x: 56, y: 420),
                                                    b: CGPoint(x: 508, y: 610), ink: .red, weight: 7))
        pair.canvas(.current).document.put(EditorMark(kind: .ellipse, a: CGPoint(x: 49, y: 420),
                                                    b: CGPoint(x: 181, y: 531), ink: .green, weight: 7))
        pair.canvas(.current).document.put(EditorMark(kind: .solid, a: CGPoint(x: 376, y: 174),
                                                    b: CGPoint(x: 546, y: 222), ink: .black, weight: 1))
        pair.clearSelection()
        window.appearance = NSAppearance(named: .aqua)
        try await render("ComparisonAnnotated")
        pair.setLinked(false)
        window.setContentSize(CGSize(width: 740, height: 460))
        try await render("ComparisonUnlinked")
        XCTAssertEqual(model.selectedID, candidates[0].id)
    }
}

/// Synthetic screenshots for the offscreen window test. No live data is read.
private struct SampleScreen: View {
    let revision: Int
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                Image(systemName: "network").font(.system(size: 22)).foregroundStyle(.blue)
                Text("网络概览").font(.system(size: 22, weight: .bold))
                Spacer()
                Text("核心机房  /  边界路由器").foregroundStyle(.secondary)
            }.padding(.bottom, 5)
            HStack(spacing: 14) {
                metric("活动端口", ["42", "38", "36"][revision], .blue)
                metric("链路利用率", ["28%", "45%", "32%"][revision], .teal)
                metric("平均时延", ["16 ms", "24 ms", "18 ms"][revision], .indigo)
            }
            Text("出口链路").font(.system(size: 16, weight: .semibold))
            ForEach(0..<3, id: \.self) { index in
                HStack {
                    Circle().fill(index == 2 && revision == 1 ? Color.orange : .green).frame(width: 8, height: 8)
                    Text(["办公网络", "生产网络", "备用线路"][index]).frame(width: 140, alignment: .leading)
                    Text(["10.10.0.1", "10.20.0.1", "10.30.0.1"][index]).monospacedDigit().foregroundStyle(.secondary)
                    Spacer()
                    Text(index == 2 && revision == 1 ? "待切换" : "在线")
                }
                if index < 2 { Divider() }
            }
        }
        .font(.system(size: 14)).padding(30).frame(width: 760, height: 390)
        .background(.white).environment(\.colorScheme, .light)
    }
    private func metric(_ title: String, _ value: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).foregroundStyle(.secondary)
            Text(value).font(.system(size: 24, weight: .semibold)).foregroundStyle(color)
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }
}

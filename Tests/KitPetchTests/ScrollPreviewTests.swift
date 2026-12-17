import SwiftUI
import XCTest
@testable import KitPetch

final class ScrollPreviewTests: XCTestCase {
    func testPreviewUsesStitchedPixelsAndDoesNotRetainMutableStorage() throws {
        let stitch = ScrollStitcher()
        XCTAssertNil(stitch.preview(maxWidth: 336, maxHeight: 640))
        let context = try XCTUnwrap(CGContext(data: nil, width: 400, height: 600, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for y in 0..<600 {
            let g = CGFloat((y * 53 + y * y * 31) % 1021) / 1021
            context.setFillColor(red: y < 200 ? 1 : 0, green: g, blue: y >= 200 ? 1 : 0, alpha: 1)
            context.fill(CGRect(x: 0, y: y, width: 400, height: 1))
        }
        let source = try XCTUnwrap(context.makeImage())
        func part(_ y: Int) throws -> CGImage {
            try XCTUnwrap(source.cropping(to: CGRect(x: 0, y: y, width: 400, height: 400)))
        }
        XCTAssertEqual(stitch.append(try part(0)), .appended)
        XCTAssertNil(stitch.preview(maxWidth: 0, maxHeight: 200))
        let first = try XCTUnwrap(stitch.preview(maxWidth: 200, maxHeight: 200))
        XCTAssertEqual(first.height, 200)
        let before = try XCTUnwrap(first.dataProvider?.data) as Data
        XCTAssertEqual(stitch.append(try part(150)), .appended)
        XCTAssertEqual(stitch.append(try part(200)), .appended)
        XCTAssertEqual(try XCTUnwrap(first.dataProvider?.data) as Data, before)
        let reduced = try XCTUnwrap(stitch.preview(maxWidth: 336, maxHeight: 150))
        XCTAssertEqual(reduced.width, 100)
        XCTAssertEqual(reduced.height, 150)
        let rgba = try XCTUnwrap(reduced.dataProvider?.data) as Data
        XCTAssertGreaterThan(rgba[10 * reduced.bytesPerRow + 2], 245)
        XCTAssertGreaterThan(rgba[145 * reduced.bytesPerRow], 245)
        let small = try XCTUnwrap(stitch.preview(maxWidth: 336, maxHeight: 32))
        XCTAssertEqual(small.width, 21)
        XCTAssertEqual(small.height, 32)
        let compact = try XCTUnwrap(small.dataProvider?.data) as Data
        XCTAssertGreaterThan(compact[2], 245)
        XCTAssertGreaterThan(compact[31 * small.bytesPerRow], 245)
        XCTAssertEqual(try XCTUnwrap(stitch.output()?.dataProvider?.data) as Data,
                       try XCTUnwrap(source.dataProvider?.data) as Data)
    }

    func testLivePreviewGrowsByHalfWithFullRetinaDetailAndUnscaledOutput() async throws {
        let visible = CGRect(x: -1440, y: -200, width: 1440, height: 860)
        let area = visible.insetBy(dx: 340, dy: 120)
        let bar = CaptureHUD.frame(around: area, visible: visible)
        let slot = try XCTUnwrap(ScrollPreviewLayout.slot(around: area, visible: visible, avoiding: bar))
        XCTAssertEqual(slot.width, 168 * 1.5)
        XCTAssertEqual(slot.height, 320 * 1.5)
        XCTAssertFalse(slot.intersects(area))
        XCTAssertFalse(slot.intersects(bar))
        let context = try XCTUnwrap(CGContext(data: nil, width: 1008, height: 1920,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let source = try XCTUnwrap(context.makeImage())
        let assembler = ScrollAssembler()
        let (_, _, _, preview) = await assembler.append(source, waitForStill: false)
        let thumbnail = try XCTUnwrap(preview)
        XCTAssertEqual(thumbnail.width, 504)
        XCTAssertEqual(thumbnail.height, 960)
        XCTAssertEqual(ScrollPreviewLayout.frame(in: slot, image: thumbnail), slot)
        let output = await assembler.output()
        XCTAssertEqual(output?.width, source.width)
        XCTAssertEqual(output?.height, source.height)
    }

    func testPreviewPlacementLeavesScrollTargetAndToolbarClear() throws {
        for x in [-1440, 0, 1680] {
            let visible = CGRect(x: x, y: -200, width: 1440, height: 860)
            for selection in [visible, visible.insetBy(dx: 120, dy: 40),
                              CGRect(x: x + 16, y: -180, width: 625, height: 620),
                              CGRect(x: x + 660, y: 224, width: 760, height: 400)] {
                let bar = CaptureHUD.frame(around: selection, visible: visible)
                let slot = try XCTUnwrap(ScrollPreviewLayout.slot(around: selection, visible: visible, avoiding: bar))
                XCTAssertTrue(visible.contains(slot))
                XCTAssertFalse(slot.contains(CGPoint(x: selection.midX, y: selection.midY)))
                XCTAssertFalse(slot.intersects(bar))
                if selection.width < 800 { XCTAssertFalse(slot.intersects(selection)) }
            }
        }
        let small = CGRect(x: 0, y: 0, width: 360, height: 310)
        let bar = CaptureHUD.frame(around: small, visible: small)
        let slot = try XCTUnwrap(ScrollPreviewLayout.slot(around: small, visible: small, avoiding: bar))
        XCTAssertTrue(small.contains(slot))
        XCTAssertFalse(bar.intersects(slot))
        XCTAssertFalse(slot.contains(CGPoint(x: small.midX, y: small.midY)))
    }

    @MainActor func testPreviewShowsOnlyTheStitchedImageAcrossAspectRatios() throws {
        _ = NSApplication.shared
        let slot = CGRect(x: -550, y: -120, width: 252, height: 480)
        for (w, h) in [(504, 96), (504, 504), (144, 960), (1, 960)] {
            let context = try XCTUnwrap(CGContext(data: nil, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: 0, space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: w, height: h))
            let image = try XCTUnwrap(context.makeImage())
            let frame = ScrollPreviewLayout.frame(in: slot, image: image)
            XCTAssertTrue(slot.contains(frame))
            XCTAssertEqual(frame.maxY, slot.maxY)
            XCTAssertEqual(frame.width, max(1, CGFloat(w) / 2))
            XCTAssertEqual(frame.height, CGFloat(h) / 2)
            guard frame.width >= 8 else { continue }
            // A header, an inset, or a tinted viewport would overwrite these pixels.
            let renderer = ImageRenderer(content: ScrollPreviewCard(image: image, size: frame.size))
            renderer.scale = 2
            let rendered = try XCTUnwrap(renderer.cgImage)
            XCTAssertEqual(rendered.width, w)
            XCTAssertEqual(rendered.height, h)
            let bitmap = NSBitmapImageRep(cgImage: rendered)
            // Use the same color-managed renderer as the card for a device-independent reference.
            let raw = ImageRenderer(content: Image(decorative: image, scale: 2))
            raw.scale = 2
            let original = NSBitmapImageRep(cgImage: try XCTUnwrap(raw.cgImage))
            let reference = try XCTUnwrap(original.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB))
            for (x, y) in [(w / 2, 4), (w / 2, h - 5), (4, h / 2), (w - 5, h / 2), (w / 2, h / 2)] {
                let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                XCTAssertEqual(color.redComponent, reference.redComponent, accuracy: 0.01)
                XCTAssertEqual(color.greenComponent, reference.greenComponent, accuracy: 0.01)
                XCTAssertEqual(color.blueComponent, reference.blueComponent, accuracy: 0.01)
                XCTAssertGreaterThan(color.alphaComponent, 0.98)
            }
        }
    }

    @MainActor func testScrollPreviewProof() throws {
        guard let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] else { return }
        _ = NSApplication.shared
        let visible = CGRect(x: 0, y: 0, width: 936, height: 540)
        let selection = CGRect(x: 32, y: 130, width: 600, height: 360)
        let bar = CaptureHUD.frame(around: selection, visible: visible)
        let slot = try XCTUnwrap(ScrollPreviewLayout.slot(around: selection, visible: visible, avoiding: bar))
        let rows = ["核对设备清单", "确认现场物料", "检查机柜与布线", "配置管理地址", "同步设备时间",
                    "确认网络互通", "测试链路切换", "验证访问策略", "导出设备配置", "整理测试记录",
                    "更新网络拓扑", "提交验收文档"]
        let page = VStack(spacing: 0) {
            HStack {
                Text("项目交付清单").font(.system(size: 32, weight: .bold))
                Spacer()
                Image(systemName: "checklist").font(.system(size: 32)).foregroundStyle(.white)
            }.padding(.horizontal, 30).frame(height: 72)
                .background(LinearGradient(colors: [.indigo, .blue], startPoint: .leading, endPoint: .trailing))
                .foregroundStyle(.white)
            ForEach(rows.indices, id: \.self) { index in
                HStack(spacing: 16) {
                    Text(String(format: "%02d", index + 1)).font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.secondary).monospacedDigit()
                    Text(rows[index]).font(.system(size: 21, weight: .medium))
                    Spacer()
                    Image(systemName: index < 10 ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 23)).foregroundStyle(index < 10 ? .green : .gray)
                }.padding(.horizontal, 30).frame(height: 84).overlay(alignment: .bottom) {
                    Divider().padding(.horizontal, 30)
                }
            }
        }.frame(width: 600).background(.white).environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: page)
        renderer.scale = 2
        let source = try XCTUnwrap(renderer.cgImage)
        let stitch = ScrollStitcher()
        var latest: CGImage?
        for offset in stride(from: 0, through: 1_440, by: 240) {
            let crop = try XCTUnwrap(source.cropping(to: CGRect(x: 0, y: offset, width: 1_200, height: 720)))
            XCTAssertEqual(stitch.append(crop), .appended)
            latest = crop
        }
        let pixels = ScrollPreviewLayout.thumbnailPixels
        let full = try XCTUnwrap(stitch.preview(maxWidth: pixels.width, maxHeight: pixels.height))
        let current = try XCTUnwrap(latest)
        let frame = ScrollPreviewLayout.frame(in: slot, image: full)
        XCTAssertEqual(frame.maxY, slot.maxY)
        XCTAssertEqual(frame.size, CGSize(width: 252, height: 454))
        XCTAssertEqual(stitch.height, source.height)
        let progress = CaptureProgress(tool: .scroll, video: .mp4)
        progress.phase = .running
        progress.automaticScroll = true
        progress.scrollThumbnail = full
        progress.hint = "正在自动滚动"
        progress.scrollSize = "\(stitch.height) px  ·  \(stitch.count) 帧"
        let proof = ZStack(alignment: .topLeading) {
            LinearGradient(colors: [Color(red: 0.64, green: 0.82, blue: 1), Color(red: 0.84, green: 0.82, blue: 1)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Image(decorative: current, scale: 2)
                .position(x: selection.midX, y: visible.height - selection.midY)
            Canvas { context, size in
                context.withCGContext { cg in
                    let frame = CGRect(x: selection.minX, y: size.height - selection.maxY,
                                       width: selection.width, height: selection.height)
                    cg.setFillColor(ScrollOutline.veil.cgColor)
                    for strip in ScrollOutline.outside(frame, in: CGRect(origin: .zero, size: size)) {
                        cg.fill(strip)
                    }
                    ScrollOutline.draw(around: frame, scale: 2, in: cg)
                }
            }
            ScrollPreviewCard(image: full, size: frame.size)
                .shadow(color: .black.opacity(0.15), radius: 12, y: 5)
                .position(x: frame.midX, y: visible.height - frame.midY)
            ScrollControlStrip(state: progress, end: {}, discard: {})
                .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
                .position(x: bar.midX, y: visible.height - bar.midY)
        }.frame(width: visible.width, height: visible.height).environment(\.colorScheme, .light)
        let output = ImageRenderer(content: proof)
        output.scale = 2
        let rendered = try XCTUnwrap(output.cgImage)
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: rendered).representation(using: .png, properties: [:]))
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try png.write(to: directory.appendingPathComponent("ScrollPreview.png"), options: .atomic)
    }
}

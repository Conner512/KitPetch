import SwiftUI
import XCTest
@testable import KitPetch

/// Render production controls inside private windows, never the desktop.
/// All photos, wallpaper substitutes and document pixels are synthetic.
@MainActor
final class BackgroundFilmTests: XCTestCase {
    private let project = CGSize(width: 1408, height: 792)
    private let mask = EditorMark(kind: .solid, a: .init(x: 392, y: 93), b: .init(x: 720, y: 151),
                                  ink: .black, weight: 1)

    private func fixture() throws -> NSImage {
        let main = try XCTUnwrap(ShotBackground.bitmap(project, space: nil))
        let ink = NSColor(srgbRed: 0.12, green: 0.16, blue: 0.23, alpha: 1)
        let muted = NSColor(srgbRed: 0.38, green: 0.44, blue: 0.55, alpha: 1)
        let primary = NSColor(srgbRed: 0.17, green: 0.37, blue: 0.82, alpha: 1)
        main.setFillColor(NSColor.white.cgColor)
        main.fill(CGRect(origin: .zero, size: project))
        main.setFillColor(NSColor(srgbRed: 0.94, green: 0.96, blue: 0.99, alpha: 1).cgColor)
        main.fill(CGRect(x: 0, y: 0, width: 292, height: project.height))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: main, flipped: false)
        func text(_ value: String, _ x: Int, _ y: Int, _ fontSize: CGFloat, _ color: NSColor,
                  _ weight: NSFont.Weight = .medium) {
            (value as NSString).draw(at: CGPoint(x: x, y: y),
                withAttributes: [.font: NSFont.systemFont(ofSize: fontSize, weight: weight), .foregroundColor: color])
        }
        text("W  工作台", 44, 676, 36, primary, .bold)
        for (i, name) in ["项目清单", "本周安排", "归档资料"].enumerated() {
            text(name, 50, 548 - i * 84, 29, i == 0 ? primary : muted)
        }
        text("项目交付清单", 380, 626, 53, ink, .bold)
        text("联调环境   /   交付验收", 384, 564, 28, muted)
        for (i, name) in ["设备清单", "测试记录", "使用说明"].enumerated() {
            let y = 442 - i * 100
            text(name, 396, y, 35, ink)
            text(["已完成", "待确认", "已完成"][i], 1104, y, 29, i == 1 ? primary : muted)
            main.setFillColor(muted.withAlphaComponent(0.22).cgColor)
            main.fill(CGRect(x: 378, y: y - 28, width: 874, height: 2))
        }
        text("KP–DEMO–0001", 408, 100, 33, ink)
        return StillFormat.image(try XCTUnwrap(main.makeImage()), logicalSize: CGSize(width: 704, height: 396))
    }

    private func style() -> ShotBackground {
        ShotBackground(style: .gradient(0), padding: 72, cornerRadius: 20, shadow: 38, ratio: 16 / 9)
    }

    private func assertBlack(_ image: CGImage, at point: CGPoint, file: StaticString = #filePath,
                             line: UInt = #line) throws {
        let rep = NSBitmapImageRep(cgImage: image)
        let pixel = try XCTUnwrap(rep.colorAt(x: Int(point.x), y: image.height - 1 - Int(point.y))?.usingColorSpace(.sRGB))
        XCTAssertEqual(pixel.alphaComponent, 1, file: file, line: line)
        XCTAssertLessThan(pixel.redComponent + pixel.greenComponent + pixel.blueComponent, 0.035,
                          file: file, line: line)
    }

    func testMasksInvalidateEveryOldFrameAndProtectExportAndLens() throws {
        var doc = EditorDocument(image: try fixture(), background: style())
        let before = BackgroundFilmFrame(doc)
        doc.put(mask)
        XCTAssertNotEqual(before, BackgroundFilmFrame(doc))
        XCTAssertNil(before.render(doc), "An unmasked cache entry cannot render after a mask is committed")
        let lens = EditorMark(kind: .magnifier(.init(origin: .init(x: 765, y: 32), factor: 2)),
                              a: CGPoint(x: 414, y: 96), b: CGPoint(x: 657, y: 150), ink: .red, weight: 2)
        doc.put(lens)
        doc.crop(to: CGRect(x: 50, y: 16, width: 1312, height: 748))
        let protected = doc.state
        for source in [ShotBackground.Style.gradient(12), .solid(0x445566), .transparent, .none] {
            var next = style()
            next.style = source
            next.alignment = 8
            doc.setBackground(next)
            let export = try XCTUnwrap(doc.flattened())
            XCTAssertEqual(export.representations.count, 1)
            let png = try XCTUnwrap(export.outputPNG())
            let final = try EditorPhoto.read(png).pixels
            let frame = BackgroundFilmFrame(doc)
            let small = try XCTUnwrap(frame.render(doc))
            XCTAssertLessThanOrEqual(small.width, 240)
            XCTAssertLessThanOrEqual(small.height, 160)
            let thumbPlan = frame.state.background.layout(content: doc.state.crop.size, scale: doc.scale)
            let thumbCanvas = thumbPlan.canvas(for: doc.state.crop)
            let destination = try XCTUnwrap(doc.state.marks.last?.magnifiedFrame)
            for rect in [mask.bounds, destination] {
                let p = CGPoint(x: rect.midX, y: rect.midY)
                try assertBlack(final, at: CGPoint(x: p.x - doc.canvas.minX, y: p.y - doc.canvas.minY))
                try assertBlack(small, at: CGPoint(x: (p.x - thumbCanvas.minX) * CGFloat(small.width) / thumbCanvas.width,
                                                    y: (p.y - thumbCanvas.minY) * CGFloat(small.height) / thumbCanvas.height))
            }
            doc.undo()
            XCTAssertEqual(doc.state, protected)
            doc.redo()
            XCTAssertEqual(doc.state.background, next)
            doc.undo()
        }
        var invalid = style()
        invalid.ratio = 1000
        doc.setBackground(invalid)
        XCTAssertNil(doc.flattened())
        XCTAssertNil(BackgroundFilmFrame(doc).render(doc))
    }

    func testNativeBilingualFilmstripAndInspector() async throws {
        _ = NSApplication.shared
        let english = BackgroundText(Locale(identifier: "en-US"))
        XCTAssertEqual(english("背景"), "Background")
        XCTAssertEqual(english("透明"), "Transparent")
        for index in 0..<4 {
            let narrow = index == 1 || index == 3
            let dark = index == 1 || index == 2
            let portrait = index == 3
            let language = index == 1 || index == 3 ? "en" : "zh-Hans"
            let size = narrow ? CGSize(width: 760, height: 440) : CGSize(width: 1140, height: 816)
            let name = ["Gradient-ZH", "Solid-EN", "Image-ZH", "Portrait-EN"][index]
            var background = style()
            if index == 1 { background.style = .solid(0xE8EBF1) }
            if index == 2 {
                // Local file, not a desktop-wallpaper lookup.
                let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
                defer { try? FileManager.default.removeItem(at: temp) }
                let sample = try XCTUnwrap(ShotBackground(style: .gradient(7)).thumbnail(side: 512))
                try XCTUnwrap(StillFormat.pngData(sample, dpi: nil)).write(to: temp)
                background.useSource(from: try XCTUnwrap(ShotBackground.load(temp)))
                background.blur = 18
                background.ratio = 4 / 3
            }
            let frame = CGRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.integrateContentWithTitlebar()
            var outputs: [(ImageAction?, NSImage)] = []
            let editor = ImageEditorView(image: try fixture(), output: { image, action in
                outputs.append((action, image))
                return false
            }, cancel: {}, copyOnly: { image in
                outputs.append((nil, image))
                return true
            }, background: background, backgroundPanelOpen: true)
            let host = NSHostingView(rootView: editor.ignoresSafeArea(.container, edges: .top)
                .environment(\.locale, Locale(identifier: language))
                .environment(\.displayScale, 2)
                .environment(\.colorScheme, dark ? .dark : .light)
                .environment(\.controlActiveState, .key))
            host.sizingOptions = []
            window.contentView = host
            window.setContentSize(size)
            if NSScreen.screens.isEmpty { window.orderFrontRegardless() }
            func settle() async throws {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(120))
                host.layoutSubtreeIfNeeded()
            }
            func surface(in view: NSView) -> EditorSurface? {
                if let result = view as? EditorSurface { return result }
                for child in view.subviews { if let result = surface(in: child) { return result } }
                return nil
            }
            func snapshot(_ suffix: String) throws {
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                XCTAssertGreaterThan(data.count, 16_000)
                if let path = ProcessInfo.processInfo.environment["KITPETCH_BACKGROUND_PROOF"] {
                    let dir = URL(fileURLWithPath: path)
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    try data.write(to: dir.appendingPathComponent("Background-\(suffix).png"))
                }
            }
            try await settle()
            let view = try XCTUnwrap(surface(in: host))
            let stage = try XCTUnwrap(view.stage)
            stage.document.put(mask)
            stage.document.put(EditorMark(kind: .rect, a: .init(x: 372, y: 327), b: .init(x: 574, y: 399),
                                          ink: .red, weight: 6))
            stage.document.put(EditorMark(kind: .arrow, a: .init(x: 773, y: 407), b: .init(x: 612, y: 366),
                                          ink: .red, weight: 7))
            stage.document.put(EditorMark(kind: .number(1), a: .init(x: 805, y: 414), b: .zero,
                                          ink: .red, weight: 64))
            if portrait {
                stage.document.crop(to: CGRect(x: 330, y: 32, width: 540, height: 696))
                background.ratio = 9 / 16
                stage.document.setBackground(background)
            }
            try await settle()
            let rect = view.convert(view.bounds, to: host)
            XCTAssertEqual(rect.height, narrow ? 201 : 451, accuracy: 1)
            XCTAssertEqual(view.enclosingScrollView?.documentView?.bounds.height,
                           view.enclosingScrollView?.contentView.bounds.height)
            try snapshot(name)
            let state = stage.document.state
            stage.selected = mask.id
            try await settle()
            XCTAssertEqual(view.convert(view.bounds, to: host), rect)
            if narrow { try snapshot(name + "-Inspector") }
            stage.selected = nil
            try await settle()
            XCTAssertEqual(stage.document.state, state)
            guard index == 0, NSScreen.screens.isEmpty else { continue }
            // Send events only to this synthetic window. No global event posting.
            func click(_ x: CGFloat, top: CGFloat) throws {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: size.height - top),
                        modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                    window.sendEvent(event)
                }
            }
            try click(218, top: 652)
            try await settle()
            XCTAssertEqual(stage.document.state.background.style, .gradient(1))
            XCTAssertEqual(stage.document.state.marks, state.marks)
            XCTAssertEqual(stage.document.layout.size, CGSize(width: 1920, height: 1080))
            try snapshot("Peach-ZH")
            let export = try XCTUnwrap(stage.document.flattened())
            let final = try EditorPhoto.read(XCTUnwrap(export.outputPNG())).pixels
            try assertBlack(final, at: CGPoint(x: mask.bounds.midX - stage.document.canvas.minX,
                                               y: mask.bounds.midY - stage.document.canvas.minY))
            // Only capture the already-rendered application view. Each callback
            // terminates in this fixture, including Save As, Pin, and Done.
            for x: CGFloat in [900, 987, 1084] {
                try click(x, top: 32)
                try await settle()
            }
            try click(1109, top: 789)
            try await settle()
            XCTAssertEqual(outputs.map(\.0), [nil, .save, .copy, .pin])
            for (_, image) in outputs {
                try assertBlack(XCTUnwrap(StillFormat.pixels(of: image)),
                                at: CGPoint(x: mask.bounds.midX - stage.document.canvas.minX,
                                            y: mask.bounds.midY - stage.document.canvas.minY))
            }
            let png = try XCTUnwrap(export.outputPNG())
            for format in [StillFormat.png, .jpeg, .tiff] {
                let data = try format.encoded(fromPNG: png, maximumBytes: nil)
                let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
                XCTAssertEqual(CGImageSourceGetCount(source), 1)
                let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
                XCTAssertEqual(CGSize(width: decoded.width, height: decoded.height), stage.document.layout.size)
                try assertBlack(decoded, at: CGPoint(x: mask.bounds.midX - stage.document.canvas.minX,
                                                      y: mask.bounds.midY - stage.document.canvas.minY))
            }
            try click(1010, top: 656)
            try await Task.sleep(for: .milliseconds(240))
            try await settle()
            try snapshot("Scrolled-ZH")
            try click(935, top: 650)
            try await settle()
            XCTAssertEqual(stage.document.state.background.style, .gradient(14))
            try snapshot("Graphite-ZH")
            try click(341, top: 589)
            try await settle()
            XCTAssertEqual(stage.document.state.background.style, .transparent)
            XCTAssertEqual(stage.document.layout.size, CGSize(width: 1920, height: 1080))
            try snapshot("Transparent-ZH")
            try click(265, top: 589)
            try await settle()
            XCTAssertEqual(stage.document.state.background.style, .none)
            XCTAssertEqual(stage.document.layout.size, project)
            try snapshot("None-ZH")
            try click(110, top: 648)
            try await settle()
            XCTAssertEqual(stage.document.layout.size, CGSize(width: 1920, height: 1080))
            let restored = ShotBackground(style: stage.document.state.background.style)
            try click(951, top: 587)
            try await settle()
            XCTAssertEqual(stage.document.state.background, restored)
            XCTAssertEqual(stage.document.state.marks, state.marks)
            try snapshot("Reset-ZH")
            // Optional frame-by-frame proof of the real renderer, separate
            // from the synthetic button events above. No screen recording.
            if let path = ProcessInfo.processInfo.environment["KITPETCH_BACKGROUND_FRAMES"] {
                let dir = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                for i in 0...24 {
                    var next = restored
                    next.padding = CGFloat(48 + 3 * i)
                    stage.document.setBackground(next)
                    try await Task.sleep(for: .milliseconds(45))
                    host.layoutSubtreeIfNeeded()
                    let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    try data.write(to: dir.appendingPathComponent(String(format: "Frame-%02d.png", i)))
                }
            }
        }
    }
}

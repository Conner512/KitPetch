import SwiftUI
import XCTest
import ImageIO
@testable import KitPetch

@MainActor
final class EditorMagnifierTests: XCTestCase {
    private let source = CGRect(x: 50, y: 252, width: 214, height: 92)
    private let destination = CGPoint(x: 320, y: 132)
    private let detail = CGRect(x: 68, y: 288, width: 16, height: 16)
    private let enlarged = CGRect(x: 356, y: 204, width: 32, height: 32)

    private func fixture(dark: Bool = false, indicator: NSColor = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)) throws -> NSImage {
        _ = NSApplication.shared
        let size = CGSize(width: 800, height: 440)
        let ctx = try XCTUnwrap(ShotBackground.bitmap(size, space: CGColorSpace(name: CGColorSpace.sRGB)))
        ctx.setFillColor((dark ? NSColor(white: 0.1, alpha: 1) : NSColor.white).cgColor)
        ctx.fill(CGRect(origin: .zero, size: size))
        ctx.setFillColor(indicator.cgColor)
        ctx.fill(detail)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        for (index, line) in ["ALERT E-042", "S/N DEMO-000123"].enumerated() {
            (line as NSString).draw(at: CGPoint(x: 98, y: 296 - index * 23), withAttributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 15, weight: .medium),
                .foregroundColor: dark ? NSColor.white : NSColor.black
            ])
        }
        return StillFormat.image(try XCTUnwrap(ctx.makeImage()), logicalSize: CGSize(width: 400, height: 220))
    }

    private func mark(_ kind: EditorMark.Kind, _ rect: CGRect, ink: EditorInk = .black,
                      weight: CGFloat = 1) -> EditorMark {
        EditorMark(kind: kind, a: rect.origin, b: CGPoint(x: rect.maxX, y: rect.maxY), ink: ink, weight: weight)
    }

    private func callout() -> EditorMark {
        mark(.magnifier(EditorMagnifier(origin: destination, factor: 2)), source, ink: .blue, weight: 2)
    }

    private func bitmap(_ doc: EditorDocument) throws -> NSBitmapImageRep {
        let output = try XCTUnwrap(doc.flattened())
        XCTAssertEqual(output.representations.count, 1)
        return try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(output.outputPNG())))
    }

    private func color(_ bitmap: NSBitmapImageRep, _ rect: CGRect) throws -> NSColor {
        try XCTUnwrap(bitmap.colorAt(x: Int(rect.midX), y: bitmap.pixelsHigh - 1 - Int(rect.midY))?.usingColorSpace(.sRGB))
    }

    private func assertBlack(_ bitmap: NSBitmapImageRep, _ rect: CGRect,
                             file: StaticString = #filePath, line: UInt = #line) throws {
        let pixel = try color(bitmap, rect)
        XCTAssertEqual(pixel.alphaComponent, 1, file: file, line: line)
        XCTAssertLessThan(pixel.redComponent + pixel.greenComponent + pixel.blueComponent, 0.07, file: file, line: line)
    }

    func testNativePixelsLightDarkAndOverlappingCalloutsNeverRecurse() throws {
        for dark in [false, true] {
            let original = try fixture(dark: dark)
            let raw = try XCTUnwrap(original.outputPNG())
            var doc = EditorDocument(image: original)
            let initial = try bitmap(doc)
            let first = callout()
            doc.put(first)
            let result = try bitmap(doc)
            XCTAssertEqual(result.size, original.size)
            XCTAssertEqual(result.pixelsWide, 800)
            XCTAssertEqual(result.pixelsHigh, 440)
            // Compare the entire simulated code and serial number, including
            // anti-aliased glyphs, against the native 2x2 pixel blocks.
            let input = try XCTUnwrap(initial.bitmapData)
            let output = try XCTUnwrap(result.bitmapData)
            let stride = initial.bitsPerPixel / 8
            XCTAssertEqual(result.bitsPerPixel, initial.bitsPerPixel)
            for y in 3..<(Int(source.height) - 3) {
                let row = (initial.pixelsHigh - 1 - Int(source.minY) - y) * initial.bytesPerRow
                for x in 3..<(Int(source.width) - 3) {
                    let a = input + row + (Int(source.minX) + x) * stride
                    for dy in 0...1 {
                        let j = result.pixelsHigh - 1 - Int(destination.y) - y * 2 - dy
                        let b = output + j * result.bytesPerRow + (Int(destination.x) + x * 2) * stride
                        if memcmp(a, b, stride) != 0 || memcmp(a, b + stride, stride) != 0 {
                            XCTFail("Unexpected magnified pixel at \(x), \(y)")
                            return
                        }
                    }
                }
            }
            // Its source sits in the first inset, its output over the first
            // source. Only the background should appear in the second inset.
            let other = mark(.magnifier(.init(origin: .init(x: 44, y: 264), factor: 2)), enlarged)
            doc.put(other)
            let two = try bitmap(doc)
            XCTAssertGreaterThan(try color(two, enlarged).redComponent, 0.95)
            XCTAssertEqual(try color(two, detail).greenComponent, try color(initial, enlarged).greenComponent, accuracy: 0.01)
            doc.delete(id: other.id)
            XCTAssertEqual(doc.state.marks, [first])
            doc.undo()
            XCTAssertEqual(doc.state.marks.count, 2)
            doc.redo()
            XCTAssertEqual(doc.state.marks, [first])
            XCTAssertEqual(try XCTUnwrap(original.outputPNG()), raw)
        }
    }

    func testSourceAndDestinationRespectEveryMaskOrderMovementAndHistory() throws {
        for kind in [EditorMark.Kind.solid, .mosaic, .blur] {
            for atSource in [false, true] {
                for maskFirst in [false, true] {
                    var doc = EditorDocument(image: try fixture())
                    let lens = callout()
                    let expected = try color(bitmap(doc), detail)
                    var mask = mark(kind, (atSource ? detail : enlarged).insetBy(dx: -20, dy: -18), weight: 32)
                    if maskFirst { doc.put(mask); doc.put(lens) }
                    else { doc.put(lens); doc.put(mask) }
                    let output = try bitmap(doc)
                    if kind == .solid {
                        if atSource { try assertBlack(output, detail) }
                        try assertBlack(output, enlarged)
                    } else {
                        XCTAssertGreaterThan(try color(output, enlarged).greenComponent, expected.greenComponent + 0.1)
                    }
                    mask.move(by: CGPoint(x: 0, y: -120))
                    doc.put(mask)
                    XCTAssertEqual(try color(bitmap(doc), enlarged), expected)
                    doc.undo()
                    XCTAssertEqual(try color(bitmap(doc), enlarged), try color(output, enlarged))
                    doc.redo()
                    XCTAssertEqual(try color(bitmap(doc), enlarged), expected)
                }
            }
        }
    }

    func testSolidCannotLeakThroughOverlappingFiltersOrEncodedFiles() throws {
        func protected(_ ink: NSColor, coverInset: Bool) throws -> NSImage {
            var doc = EditorDocument(image: try fixture(indicator: ink))
            doc.put(callout())
            doc.put(mark(.blur, source, weight: 7))
            doc.put(mark(.mosaic, enlarged.insetBy(dx: -40, dy: -40), weight: 18))
            _ = try bitmap(doc) // Warm possible caches before the cover is added.
            doc.put(mark(.solid, detail))
            if coverInset { doc.put(mark(.solid, enlarged)) }
            return try XCTUnwrap(doc.flattened())
        }
        let sourceRed = try XCTUnwrap(protected(.red, coverInset: false).outputPNG())
        let sourceGreen = try XCTUnwrap(protected(.green, coverInset: false).outputPNG())
        XCTAssertEqual(sourceRed, sourceGreen, "A filter leaked source detail into the inset")
        let red = try protected(.red, coverInset: true)
        let green = try protected(.green, coverInset: true)
        let png = try XCTUnwrap(red.outputPNG())
        XCTAssertEqual(png, try XCTUnwrap(green.outputPNG()), "Redacted pixels affected the output")
        XCTAssertEqual(red.representations.count, 1)
        for format in StillFormat.allCases {
            let encoded = format.encoded(fromPNG: png)
            if format == .heic && encoded == nil { continue } // System encoder may be unavailable.
            let data = try XCTUnwrap(encoded)
            let image = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            XCTAssertEqual(CGImageSourceGetCount(image), 1)
            let pixels = try XCTUnwrap(CGImageSourceCreateImageAtIndex(image, 0, nil))
            let result = NSBitmapImageRep(cgImage: pixels)
            try assertBlack(result, detail)
            try assertBlack(result, enlarged)
        }
    }

    func testCropJoinsAndBackgroundConfineTheInsetAndDiscardOldSource() throws {
        var doc = EditorDocument(image: try fixture())
        let lens = callout()
        doc.put(lens)
        let background = ShotBackground(style: .solid(0x303030), padding: 130, cornerRadius: 4, shadow: 0)
        doc.setBackground(background)
        doc.setMagnification(5, for: lens.id)
        doc.setBackground(.none)
        XCTAssertLessThan(try XCTUnwrap(doc.state.marks.first?.magnifier?.factor), 5)
        doc.setBackground(background)
        XCTAssertEqual(doc.state.marks.first?.magnifier?.factor, 5)
        doc.setMagnification(8, for: lens.id)
        var fitted = try XCTUnwrap(doc.state.marks.first)
        let large = try XCTUnwrap(fitted.magnifiedFrame)
        XCTAssertTrue(doc.canvas.contains(large))
        XCTAssertEqual(large.width / large.height, source.width / source.height, accuracy: 0.0001)
        XCTAssertEqual(fitted.bounds, source)
        fitted.kind = .magnifier(.init(origin: .init(x: 300, y: -222), factor: 2))
        doc.put(fitted)
        let red = enlarged.offsetBy(dx: -20, dy: -354)
        let point = red.offsetBy(dx: -doc.canvas.minX, dy: -doc.canvas.minY)
        XCTAssertGreaterThan(try color(bitmap(doc), point).redComponent, 0.95)
        doc.put(mark(.solid, red))
        try assertBlack(bitmap(doc), point)
        let tile = try XCTUnwrap(ShotBackground.bitmap(CGSize(width: 12, height: 16), space: nil)?.makeImage())
        try doc.insert([EditorPhoto(pixels: tile)], placement: .right)
        try assertBlack(bitmap(doc), point)
        doc.delete(id: lens.id)
        try assertBlack(bitmap(doc), point)
        doc.undo()
        doc.undo()
        doc.setBackground(.none)
        XCTAssertTrue(doc.canvas.contains(try XCTUnwrap(doc.state.marks.first?.magnifiedFrame)))
        doc.crop(to: CGRect(x: 90, y: 215, width: 640, height: 180))
        let clipped = try XCTUnwrap(doc.state.marks.first)
        XCTAssertEqual(clipped.bounds, source.intersection(doc.state.crop))
        XCTAssertTrue(doc.canvas.contains(try XCTUnwrap(clipped.magnifiedFrame)))
        doc.crop(to: CGRect(x: 320, y: 220, width: 350, height: 156))
        XCTAssertFalse(doc.state.marks.contains { $0.id == lens.id })
        doc.undo()
        try doc.insert([EditorPhoto(pixels: tile)], placement: .right)
        XCTAssertEqual(doc.state.marks.first?.bounds, clipped.bounds)
        XCTAssertEqual(doc.state.marks.first?.magnifiedFrame, clipped.magnifiedFrame)
    }

    /// Real AppKit windows and the editor's normal event methods. No global
    /// events, live screen captures, clipboard access or modal save dialogs.
    func testWindowMagnifierEditingAndRendering() async throws {
        let image = try fixture()
        let frame = CGRect(x: 0, y: 0, width: 1060, height: 720)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var outputs: [NSImage] = []
        let editor = ImageEditorView(image: image, output: { result, _ in outputs.append(result); return false },
                                     cancel: {}, copyOnly: { result in outputs.append(result); return true })
        let host = NSHostingView(rootView: editor)
        host.sizingOptions = []
        window.contentView = host
        window.setContentSize(frame.size)
        func settle() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(80))
            host.layoutSubtreeIfNeeded()
        }
        try await settle()
        func find(_ view: NSView) -> EditorViewport? {
            if let result = view as? EditorViewport { return result }
            return view.subviews.compactMap { find($0) }.first
        }
        let viewport = try XCTUnwrap(find(host))
        let surface = viewport.surface
        let stage = try XCTUnwrap(surface.stage)
        XCTAssertEqual(stage.brush.tool, .rect)
        XCTAssertEqual(RecordingStrings.text("magnifier.name", table: "Editor", language: "zh-Hans"), "局部放大")
        XCTAssertEqual(RecordingStrings.text("magnifier.name", table: "Editor", language: "en"), "Magnify")
        XCTAssertNotNil(NSImage(systemSymbolName: EditorTool.magnifier.symbol, accessibilityDescription: nil))
        func click(_ point: CGPoint) async throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
            try await settle()
        }
        if NSScreen.screens.isEmpty {
            window.orderFrontRegardless()
            try await settle()
            let layout = ImageEditorLayout(size: frame.size)
            try await click(XCTUnwrap(layout.controlPoint(.tool(.magnifier))))
            XCTAssertEqual(surface.stage?.brush.tool, .magnifier)
        }
        func local(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            let canvas = stage.document.canvas
            return CGPoint(x: (x - canvas.minX) * surface.bounds.width / canvas.width,
                           y: (y - canvas.minY) * surface.bounds.height / canvas.height)
        }
        func drag(_ start: CGPoint, _ end: CGPoint, tool: EditorTool = .magnifier) throws {
            surface.stage?.brush.tool = tool
            func event(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: surface.convert(point, to: nil),
                                                 modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                 context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            surface.mouseDown(with: try event(.leftMouseDown, start))
            surface.mouseDragged(with: try event(.leftMouseDragged, end))
            surface.mouseUp(with: try event(.leftMouseUp, end))
        }
        try drag(local(source.maxX, source.maxY), local(source.minX, source.minY))
        try await settle()
        let lens = try XCTUnwrap(stage.document.state.marks.first)
        XCTAssertEqual(lens.id, stage.selected)
        XCTAssertEqual(lens.bounds, source)
        XCTAssertEqual(lens.magnifier?.factor, 2)
        let first = try XCTUnwrap(lens.magnifiedFrame)
        XCTAssertFalse(first.intersects(source))
        XCTAssertTrue(stage.document.canvas.contains(first))
        try drag(local(first.midX, first.midY), local(destination.x + source.width, destination.y + source.height))
        try await settle()
        let moved = try XCTUnwrap(stage.document.state.marks.first)
        XCTAssertEqual(moved.magnifiedFrame?.origin, destination)
        XCTAssertEqual(moved.bounds, source)
        XCTAssertGreaterThan(try color(bitmap(stage.document), enlarged).redComponent, 0.95)
        let previewPixels = try bitmap(stage.document)
        XCTAssertEqual(try color(previewPixels, enlarged), try color(previewPixels, detail))
        if let dir = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] {
            let root = URL(fileURLWithPath: dir)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let preview = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: preview)
            try XCTUnwrap(preview.representation(using: .png, properties: [:]))
                .write(to: root.appendingPathComponent("EditorMagnifier.png"))
        }

        // Pan and zoom the viewport without moving any document pixels.
        let encoded = try XCTUnwrap(stage.document.flattened()?.outputPNG())
        stage.zoom.wrappedValue = 4
        try await settle()
        viewport.contentView.scroll(to: CGPoint(x: 40, y: 80))
        viewport.reflectScrolledClipView(viewport.contentView)
        XCTAssertEqual(stage.document.flattened()?.outputPNG(), encoded)
        let guide = EditorSelection(moved, crop: stage.document.state.crop, frame: surface.contentFrame,
                                    canvas: surface.bounds)
        let corner = guide.handles[1]
        let offset = surface.bounds.width / stage.document.canvas.width
        try drag(corner, CGPoint(x: corner.x - 8 * offset, y: corner.y - 4 * offset))
        let resized = try XCTUnwrap(stage.document.state.marks.first)
        XCTAssertEqual(resized.bounds.size, CGSize(width: source.width - 8, height: source.height - 4))
        XCTAssertEqual(resized.magnifiedFrame?.origin, destination)
        XCTAssertEqual(resized.magnifier?.factor, 2)
        stage.document.setMagnification(1.5, for: lens.id)
        XCTAssertEqual(stage.document.state.marks.first?.bounds, resized.bounds)
        XCTAssertEqual(stage.document.state.marks.first?.magnifiedFrame?.width, resized.bounds.width * 1.5)
        stage.document.undo()
        XCTAssertEqual(stage.document.state.marks, [resized])
        stage.document.undo()
        XCTAssertEqual(stage.document.state.marks, [moved])
        stage.zoom.wrappedValue = nil
        stage.document.setBackground(.init(style: .solid(0x101010), padding: 110, cornerRadius: 0, shadow: 0))
        try await settle()
        let frameBefore = stage.document.layout.size
        let box = try XCTUnwrap(moved.magnifiedFrame)
        try drag(local(box.midX, box.midY), local(480, -200))
        try await settle()
        let inset = try XCTUnwrap(stage.document.state.marks.first?.magnifiedFrame)
        XCTAssertTrue(stage.document.canvas.contains(inset))
        XCTAssertEqual(inset.minY, stage.document.canvas.minY)
        XCTAssertLessThan(inset.maxY, 0)
        XCTAssertEqual(stage.document.layout.size, frameBefore)
        let target = enlarged.offsetBy(dx: inset.minX - box.minX, dy: inset.minY - box.minY)
        try drag(local(target.minX - 2, target.minY - 2), local(target.maxX + 2, target.maxY + 2), tool: .mask)
        try assertBlack(bitmap(stage.document), target.offsetBy(dx: -stage.document.canvas.minX, dy: -stage.document.canvas.minY))
        XCTAssertEqual(stage.document.state.marks.last?.kind, .solid)
        if NSScreen.screens.isEmpty {
            try await settle()
            // Copy Only, Save As, Done and Pin all go to private callbacks.
            for p in [CGPoint(x: 823, y: 688), CGPoint(x: 914, y: 688),
                      CGPoint(x: 1004, y: 688), CGPoint(x: 1029, y: 27)] { try await click(p) }
            XCTAssertEqual(outputs.count, 4)
            let expected = try XCTUnwrap(stage.document.flattened()?.outputPNG())
            for output in outputs { XCTAssertEqual(output.outputPNG(), expected) }
        }
        stage.document.undo()
        try drag(local(inset.midX, inset.midY), local(inset.midX, inset.midY), tool: .select)
        XCTAssertEqual(stage.selected, lens.id)
        let delete = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                   timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                   characters: "\u{7F}", charactersIgnoringModifiers: "\u{7F}",
                                                   isARepeat: false, keyCode: 51))
        surface.keyDown(with: delete)
        XCTAssertTrue(stage.document.state.marks.isEmpty)
        stage.document.undo()
        XCTAssertEqual(stage.document.state.marks.first?.id, lens.id)
        stage.document.redo()
        XCTAssertTrue(stage.document.state.marks.isEmpty)
    }
}

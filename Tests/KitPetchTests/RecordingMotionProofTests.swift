import AppKit
import XCTest
@testable import KitPetch

final class RecordingMotionProofTests: XCTestCase {
    private struct Layers {
        let title: String
        let glass, outgoing, incoming: NSImage
    }

    @MainActor private func bitmap(_ size: CGSize) throws -> NSBitmapImageRep {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2),
            pixelsHigh: Int(size.height * 2), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = size
        return rep
    }

    @MainActor private func snapshot(_ view: NSView, background: Bool = false) throws -> NSImage {
        let rep = try bitmap(view.bounds.size)
        view.cacheDisplay(in: view.bounds, to: rep)
        // A captured foreground must contain readable controls but not a
        // second copy of the glass, which would pulse during the crossfade.
        var bright = 0, opaque = 0, total = 0
        for y in stride(from: 2, to: rep.pixelsHigh, by: 5) {
            for x in stride(from: 2, to: rep.pixelsWide, by: 5) {
                total += 1
                guard let c = rep.colorAt(x: x, y: y), c.alphaComponent > 0.6 else { continue }
                opaque += 1
                if c.redComponent > 0.8 { bright += 1 }
            }
        }
        if background {
            XCTAssertGreaterThan(opaque, total * 3 / 4)
        } else {
            XCTAssertLessThan(opaque, total / 2)
            XCTAssertGreaterThan(bright, 32)
        }
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }

    @MainActor private func layers(for format: RecordingFormat, in canvas: CGRect) throws -> Layers {
        let state = CaptureProgress(tool: .video, video: format)
        let picker = RegionSelectionView(size: canvas.size, visible: canvas, scale: 2, state: state, labels: .init(language: "zh-Hans"))
        let window = NSWindow(contentRect: canvas, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = picker
        let area = CGRect(x: 45, y: 94, width: 640, height: 216)
        picker.setSelection(area)
        picker.layoutSubtreeIfNeeded()
        let toolbar = try XCTUnwrap(picker.recordingToolbar)
        toolbar.transfer(to: .zero, pixels: CaptureGeometry.pixels(area.size, scale: 2))
        let panel = CaptureHUD().recordingPanel(toolbar, visible: canvas)
        defer { panel.close() }
        state.phase = .starting
        toolbar.bind(CaptureStrip(state: state, togglePause: {}, end: {}, discard: {}), animated: true)
        state.phase = .running
        panel.contentView?.layoutSubtreeIfNeeded()
        let outgoing = try XCTUnwrap(toolbar.outgoingContent)
        let glass = try XCTUnwrap(toolbar.subviews.first)
        XCTAssertFalse(glass === outgoing || glass === toolbar.content || outgoing === toolbar.content)
        XCTAssertEqual(outgoing.bounds.size, toolbar.bounds.size)
        XCTAssertEqual(toolbar.content.bounds.size, toolbar.bounds.size)
        func actions(in view: NSView) -> [String] {
            guard !view.isHidden else { return [] }
            if let button = view as? NSButton, ["开始录制", "暂停录制", "结束录制"].contains(button.title) {
                return [button.title]
            }
            return view.subviews.flatMap { actions(in: $0) }
        }
        XCTAssertEqual(actions(in: outgoing), ["开始录制"])
        XCTAssertEqual(actions(in: toolbar.content).sorted(), ["暂停录制", "结束录制"].sorted())
        // Read the two model layers synchronously, without asking the desktop
        // compositor to show either window or waiting for a refresh tick.
        outgoing.alphaValue = 1
        toolbar.content.alphaValue = 1
        return try Layers(title: format.title + " 录制",
                          glass: snapshot(glass, background: true),
                          outgoing: snapshot(outgoing), incoming: snapshot(toolbar.content))
    }

    @MainActor func testRecordingStartMotionProof() throws {
        _ = NSApplication.shared
        let canvas = CGRect(x: 0, y: 0, width: 730, height: 330)
        let bars = try [RecordingFormat.mp4, .gif].map { try layers(for: $0, in: canvas) }
        let motion = RecordingToolbarMotion(reduceMotion: false)
        func frame(at fraction: Double) throws -> Data {
            let sample = motion.sample(at: fraction)
            let rep = try bitmap(canvas.size)
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
            NSGradient(starting: NSColor(srgbRed: 0.94, green: 0.97, blue: 1, alpha: 1),
                       ending: NSColor(srgbRed: 0.77, green: 0.85, blue: 0.98, alpha: 1))?.draw(in: canvas, angle: -28)
            for (index, bar) in bars.enumerated() {
                let rect = CGRect(x: 55, y: 184 - index * 137, width: 620, height: 66)
                (bar.title as NSString).draw(at: CGPoint(x: rect.minX + 10, y: rect.maxY + 11),
                    withAttributes: [.font: NSFont.systemFont(ofSize: 16, weight: .semibold),
                                     .foregroundColor: NSColor(srgbRed: 0.16, green: 0.23, blue: 0.35, alpha: 1)])
                NSGraphicsContext.saveGraphicsState()
                let shadow = NSShadow()
                shadow.shadowOffset = CGSize(width: 0, height: -5)
                shadow.shadowBlurRadius = 12
                shadow.shadowColor = NSColor.black.withAlphaComponent(0.16)
                shadow.set()
                bar.glass.draw(in: rect)
                NSGraphicsContext.restoreGraphicsState()
                bar.outgoing.draw(in: rect.offsetBy(dx: 0, dy: sample.outgoingY), from: .zero,
                                  operation: .sourceOver, fraction: sample.outgoingAlpha)
                bar.incoming.draw(in: rect.offsetBy(dx: 0, dy: sample.incomingY), from: .zero,
                                  operation: .sourceOver, fraction: sample.incomingAlpha)
            }
            return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        }
        let first = try frame(at: 0), middle = try frame(at: 0.5), last = try frame(at: 1)
        XCTAssertTrue(first != middle && middle != last && first != last)
        let env = ProcessInfo.processInfo.environment
        if let path = env["KITPETCH_LAYOUT_DIR"], !path.isEmpty {
            let folder = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try middle.write(to: folder.appendingPathComponent("RecordingMotion.png"), options: .atomic)
        }
        if let path = env["KITPETCH_MOTION_FRAMES"], path.hasPrefix("/") {
            let folder = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let ticks = motion.duration * 60
            for i in 0...Int(ceil(ticks)) {
                let data = try frame(at: min(1, Double(i) / ticks))
                try data.write(to: folder.appendingPathComponent(String(format: "%03d.png", i)), options: .atomic)
            }
        }
    }
}

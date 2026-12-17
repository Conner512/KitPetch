import XCTest
import SwiftUI
import AVFoundation
@testable import KitPetch

final class RecordingEditorTests: XCTestCase {
    func testSelectionClampsAndReopensNondestructively() {
        var state = RecordingSelection(duration: 10, range: 2...8)
        XCTAssertEqual(state.length, 6)
        state.move(.playhead, to: 9)
        XCTAssertEqual(state.playbackStart, 2)
        state.move(.playhead, to: 4)
        XCTAssertEqual(state.playbackStart, 4)
        XCTAssertEqual(state.range, 2...8)
        state.move(.start, to: 11)
        XCTAssertEqual(state.length, 0.02, accuracy: 0.0001)
        state.move(.end, to: 1)
        XCTAssertGreaterThan(state.length, 0)
        state.move(.start, to: -1)
        state.move(.end, to: 14)
        XCTAssertFalse(state.trimmed)
        XCTAssertEqual(state.range, 0...10)
        state.move(.end, to: .nan)
        XCTAssertEqual(state.range, 0...10)
    }

    func testShortClipsAndTimestamps() {
        var state = RecordingSelection(duration: 0.01, range: 0...0.01)
        state.move(.start, to: 1)
        state.move(.end, to: 0)
        XCTAssertEqual(state.range, 0...0.01)
        XCTAssertEqual(RecordingSelection.clock(59.999), "01:00.00")
        XCTAssertEqual(RecordingSelection.clock(601.23), "10:01.23")
    }

    @MainActor
    func testEditorWithRealLocalGIFAndWindowSizes() async throws {
        _ = NSApplication.shared
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".gif")
        defer { try? FileManager.default.removeItem(at: url) }
        let encoder = try RecordingGIF(url: url, width: 800, height: 450)
        let schedule = try XCTUnwrap(DesignFixture.schedule().cgImage(forProposedRect: nil, context: nil, hints: nil))
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 800, 450, kCVPixelFormatType_32BGRA, nil, &buffer), noErr)
        let pixels = try XCTUnwrap(buffer)
        for i in 0..<10 {
            CVPixelBufferLockBaseAddress(pixels, [])
            let ctx = try XCTUnwrap(CGContext(data: CVPixelBufferGetBaseAddress(pixels), width: 800, height: 450,
                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixels),
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue |
                    CGImageAlphaInfo.noneSkipFirst.rawValue))
            ctx.setFillColor(CGColor(red: 0.68, green: 0.8, blue: 0.99, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 800, height: 450))
            ctx.draw(schedule, in: CGRect(x: 76, y: 45, width: 648, height: 360))
            ctx.setFillColor(CGColor(red: 0, green: 0.43, blue: 0.92, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: 544 - i * 21, y: 214 - i * 9, width: 18, height: 18))
            CVPixelBufferUnlockBaseAddress(pixels, [])
            try encoder.append(pixels, at: CMTime(value: Int64(i), timescale: 1))
        }
        try encoder.finish(at: CMTime(value: 10, timescale: 1))
        let clip = try await RecordingClip.load(url: url, format: .gif)
        XCTAssertEqual(clip.duration, 10, accuracy: 0.01)
        let transport = RecordingTransport(clip: clip, range: 2...8.5)
        transport.open()
        defer { transport.close() }
        transport.move(.playhead, to: 9)
        transport.toggle()
        XCTAssertTrue(transport.playing)
        XCTAssertEqual(transport.selection.position, 2)
        transport.toggle()
        XCTAssertFalse(transport.playing)
        transport.move(.end, to: 6)
        XCTAssertEqual(transport.selection.range, 2...6)
        transport.reset()
        XCTAssertEqual(transport.selection.range, clip.fullRange)
        XCTAssertEqual(transport.selection.position, 0)

        let edit = RecordingFrameEdit(sourceSize: clip.size, crop: CGRect(x: 76, y: 45, width: 648, height: 360),
                                      outputSize: CGSize(width: 486, height: 270))
        for cropping in [false, true] {
            let view = RecordingEditor(clip: clip, range: 2...8.5, frameEdit: edit, cropping: cropping,
                                       done: { _ in }, save: { _ in }, cancel: {})
            let host = NSHostingView(rootView: view.environment(\.controlActiveState, .key))
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 600),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.integrateContentWithTitlebar()
            window.isReleasedWhenClosed = false
            defer { window.close() }
            host.sizingOptions = []
            window.contentView = host
            let compact = CGSize(width: 660, height: 430), standard = CGSize(width: 900, height: 600)
            for (size, dark) in [(compact, false), (standard, false), (standard, true)] {
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.setContentSize(size)
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(190))
                host.layoutSubtreeIfNeeded()
                XCTAssertEqual(host.bounds.size, size)
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                XCTAssertGreaterThan(data.count, 5000)
                if let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] {
                    let dir = URL(fileURLWithPath: path)
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let name = cropping ? "RecordingCrop" : "RecordingEditor"
                    let suffix = dark ? "Dark" : size == compact ? "Compact" : ""
                    try data.write(to: dir.appendingPathComponent(name + suffix + ".png"), options: .atomic)
                }
            }
        }
    }
}

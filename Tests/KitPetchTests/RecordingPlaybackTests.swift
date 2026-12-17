import AVFoundation
import SwiftUI
import XCTest
@testable import KitPetch

final class RecordingPlaybackTests: XCTestCase {
    /// Red, blue, green. Trim to the middle frame so either leaked edge is visible.
    private func clip(_ format: RecordingFormat) async throws -> RecordingClip {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(format.rawValue)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let size = try RecordingSize(points: CGSize(width: 96, height: 64), scale: 1, format: format)
        let gif = format == .gif ? try RecordingGIF(url: url, width: 96, height: 64) : nil
        let movie = format == .mov ? try MotionJPEG(url: url, size: size) : nil
        for (i, color) in [UInt32(0xffff0000), 0xff0000ff, 0xff00ff00].enumerated() {
            var result: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, 96, 64, kCVPixelFormatType_32BGRA, nil, &result), noErr)
            let pixels = try XCTUnwrap(result)
            CVPixelBufferLockBaseAddress(pixels, [])
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)).assumingMemoryBound(to: UInt32.self)
            base.initialize(repeating: color, count: CVPixelBufferGetDataSize(pixels) / 4)
            CVPixelBufferUnlockBaseAddress(pixels, [])
            let time = CMTime(value: Int64(i), timescale: 2)
            if let gif { try gif.append(pixels, at: time) }
            if let movie {
                var description: CMVideoFormatDescription?
                var sample: CMSampleBuffer?
                var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
                XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels,
                    formatDescriptionOut: &description), noErr)
                XCTAssertEqual(CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixels,
                    formatDescription: try XCTUnwrap(description), sampleTiming: &timing, sampleBufferOut: &sample), noErr)
                try movie.append(XCTUnwrap(sample), at: time)
            }
        }
        let end = CMTime(value: 3, timescale: 2)
        try gif?.finish(at: end)
        if let movie {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                do { try movie.movie.finish(at: end) { c.resume(with: $0) } }
                catch { c.resume(throwing: error) }
            }
        }
        return try await RecordingClip.load(url: url, format: format)
    }

    @MainActor func testHoverClicksReachPlaybackAndSeparateTools() async throws {
        _ = NSApplication.shared
        try XCTSkipUnless(NSScreen.screens.isEmpty, "仅测试离屏窗口。")
        let clip = try await clip(.gif)
        let player = RecordingPlayback(clip: clip, range: clip.fullRange)
        defer { player.stop() }
        var edits = 0, copies = 0, saves = 0, closes = 0
        let card = CaptureCard(image: DesignFixture.schedule(), copyStatus: nil,
            hovered: true, recording: .init(format: .gif, duration: clip.duration, phase: .ready),
            playback: player, action: {
                switch $0 {
                case .edit: edits += 1
                case .copy: copies += 1
                case .save: saves += 1
                case .pin, .compare: XCTFail("Recording does not support Pin or still comparison")
                }
            },
            dismiss: { closes += 1 })
        let host = NSHostingView(rootView: card)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: CapturePreviewLayout.size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        host.sizingOptions = []
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        func click(_ x: CGFloat, _ y: CGFloat) async throws {
            // These events stay inside this one offscreen test window.
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let tap = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(tap)
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        try await click(27, 27)
        XCTAssertTrue(player.playing)
        XCTAssertEqual(edits + copies + saves + closes, 0)
        try await click(100, 77)
        XCTAssertFalse(player.playing)
        XCTAssertEqual(edits + copies + saves + closes, 0)
        try await click(114, 28)
        XCTAssertEqual(edits, 1)
        try await click(148, 28)
        XCTAssertEqual(copies, 1)
        try await click(182, 28)
        XCTAssertEqual(saves, 1)
        try await click(185, 125)
        XCTAssertEqual(closes, 1)
        XCTAssertFalse(player.playing)
    }

    private func assertBlue(_ frame: CGImage) throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(frame, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let bytes = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
        XCTAssertGreaterThan(bytes[2], 215)
        XCTAssertLessThan(bytes[0], 32)
        XCTAssertLessThan(bytes[1], 32)
    }

    @MainActor func testTrimmedGIFPlaysInlinePausesAndResumesWithoutOpeningEditor() async throws {
        _ = NSApplication.shared
        let clip = try await clip(.gif)
        let player = RecordingPlayback(clip: clip, range: 0.5...1)
        defer { player.stop() }
        XCTAssertNil(player.transport)
        XCTAssertFalse(player.playing)
        player.toggle()
        XCTAssertTrue(player.playing)
        let transport = try XCTUnwrap(player.transport)
        try await Task.sleep(for: .milliseconds(110))
        player.pause()
        let position = transport.selection.position
        XCTAssertTrue((0.5..<1).contains(position))
        XCTAssertFalse(player.playing)
        try assertBlue(transport.frame)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(transport.selection.position, position)
        player.toggle()
        XCTAssertTrue(player.transport === transport)
        XCTAssertTrue(player.playing)
        for _ in 0..<60 where player.transport != nil { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertFalse(player.playing)
        XCTAssertNil(player.transport)
        XCTAssertFalse(player.failed)
        try assertBlue(XCTUnwrap(player.lastFrame))
        player.toggle()
        XCTAssertTrue(player.playing)
        XCTAssertEqual(player.transport?.selection.position, 0.5)
        player.stop()
        XCTAssertNil(player.transport)
        XCTAssertNil(player.lastFrame)
        XCTAssertFalse(player.playing)
    }

    @MainActor func testTrimmedMOVEndsOnLastIncludedFrameAndCanReplay() async throws {
        _ = NSApplication.shared
        let clip = try await clip(.mov)
        let player = RecordingPlayback(clip: clip, range: 0.5...1)
        defer { player.stop() }
        player.toggle()
        let initial = try XCTUnwrap(player.transport)
        XCTAssertTrue(player.playing)
        XCTAssertTrue(initial.strip.isEmpty)
        for _ in 0..<120 where player.transport != nil { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertFalse(player.playing)
        XCTAssertNil(player.transport)
        XCTAssertFalse(player.failed)
        try assertBlue(XCTUnwrap(player.lastFrame))
        player.toggle()
        XCTAssertTrue(player.playing)
        XCTAssertEqual(player.transport?.selection.position, 0.5)
        XCTAssertFalse(player.transport === initial)
    }

    @MainActor func testInlineViewUsesSelectedPosterAndRepaintsTheActualFrame() async throws {
        _ = NSApplication.shared
        let clip = try await clip(.gif)
        let image = try await clip.frame(at: 0.85)
        let poster = NSImage(cgImage: image, size: clip.size)
        let player = RecordingPlayback(clip: clip, range: 0.85...1.5)
        defer { player.stop() }

        func render() throws -> CGImage {
            let view = RecordingPlaybackView(playback: player, poster: poster).frame(width: 192, height: 128)
            return try XCTUnwrap(ImageRenderer(content: view).cgImage)
        }
        try assertBlue(render())
        player.toggle()
        // Before the asynchronous seek, show the trimmed poster, never frame 0.
        try assertBlue(render())
        try await Task.sleep(for: .milliseconds(320))
        player.pause()
        let paused = try render()
        XCTAssertEqual(paused.width, 192)
        XCTAssertEqual(paused.height, 128)
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(paused, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        XCTAssertGreaterThan(bytes[1], 215)
        XCTAssertLessThan(bytes[0], 32)
        XCTAssertLessThan(bytes[2], 32)
        player.stop()
        try assertBlue(render())
    }

    @MainActor func testStoppingDuringDecodeCancelsLateUpdates() async throws {
        let clip = try await clip(.gif)
        let player = RecordingPlayback(clip: clip, range: 0.6...0.8)
        for _ in 0..<4 {
            player.toggle()
            player.pause()
            player.toggle()
            player.stop()
        }
        try await Task.sleep(for: .milliseconds(275))
        XCTAssertFalse(player.playing)
        XCTAssertNil(player.transport)
        XCTAssertNil(player.lastFrame)
        XCTAssertFalse(player.failed)
    }
}

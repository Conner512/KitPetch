import XCTest
import SwiftUI
import AVFoundation
@testable import KitPetch

final class RecordingDraftTests: XCTestCase {
    func testActiveTimeAndBadge() {
        var clock = CaptureStopwatch()
        clock.resume(at: 10)
        clock.resume(at: 11)
        clock.pause(at: 13)
        clock.pause(at: 15)
        XCTAssertEqual(clock.seconds(at: 90), 3)
        clock.resume(at: 100)
        XCTAssertEqual(clock.seconds(at: 102), 5)
        XCTAssertEqual(RecordingInfo(format: .gif, duration: 0.2, phase: .ready).label, "GIF  <1 秒")
        XCTAssertEqual(RecordingInfo(format: .mp4, duration: 132, phase: .ready).label, "MP4  02:12")
    }

    @MainActor func testPreviewBeforeExportAndReopenEditor() async throws {
        _ = NSApplication.shared
        try XCTSkipUnless(NSScreen.screens.isEmpty, "避免测试窗口遮挡用户桌面。")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = HistoryStore(directory: dir.appendingPathComponent("History"), days: 30)
        let owner = AppController(defaults: defaults, store: store)
        let folder = dir.appendingPathComponent("Final", isDirectory: true)
        owner.prefs.folder = folder.path
        owner.prefs.autoSave = true
        owner.prefs.showPreview = false
        owner.prefs.previewSeconds = 1
        var scratch: RecordingScratch? = try RecordingScratch(format: .gif, base: dir)
        let original = try XCTUnwrap(scratch?.url)
        // Use the same complete, independent frames as the recorder. Some
        // other GIF encoders optimize subsequent images into partial frames.
        let encoder = try RecordingGIF(url: original, width: 96, height: 64)
        for (index, color) in [UInt32(0xffff0000), 0xff0000ff].enumerated() {
            var result: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, 96, 64, kCVPixelFormatType_32BGRA, nil, &result), noErr)
            let pixels = try XCTUnwrap(result)
            CVPixelBufferLockBaseAddress(pixels, [])
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)).assumingMemoryBound(to: UInt32.self)
            base.initialize(repeating: color, count: CVPixelBufferGetDataSize(pixels) / 4)
            CVPixelBufferUnlockBaseAddress(pixels, [])
            try encoder.append(pixels, at: CMTime(value: Int64(index), timescale: 1))
        }
        try encoder.finish(at: CMTime(value: 2, timescale: 1))
        let draft = owner.presentRecording(try XCTUnwrap(scratch), on: nil, elapsed: 2)
        scratch = nil
        await draft.waitForPreparation()
        guard draft.info.phase == .ready else { return XCTFail("未生成录制预览") }
        XCTAssertTrue(owner.panels.hasPendingPreview)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertTrue(store.records.isEmpty)
        let first = try XCTUnwrap(draft.playback)
        owner.panels.togglePlayback(draft.reference.sessionID)
        XCTAssertTrue(first.playing)
        XCTAssertNil(draft.editor)
        owner.panels.togglePlayback(draft.reference.sessionID)
        XCTAssertFalse(first.playing)
        XCTAssertNil(draft.editor)
        owner.panels.togglePlayback(draft.reference.sessionID)
        owner.panels.suspendForCapture()
        XCTAssertFalse(first.playing)
        owner.panels.togglePlayback(draft.reference.sessionID)
        XCTAssertFalse(first.playing)
        owner.panels.finishCapture()
        owner.panels.togglePlayback(draft.reference.sessionID)
        XCTAssertTrue(first.playing)
        draft.edit()
        XCTAssertFalse(first.playing)
        owner.panels.togglePlayback(draft.reference.sessionID)
        XCTAssertFalse(first.playing)
        let win = try XCTUnwrap(draft.editor)
        win.orderOut(nil)
        draft.edit()
        XCTAssertTrue(draft.editor === win)
        draft.commit(0.5...1.5)
        XCTAssertNil(draft.editor)
        XCTAssertEqual(draft.selection, 0.5...1.5)
        let next = try XCTUnwrap(draft.playback)
        XCTAssertFalse(first === next)
        XCTAssertEqual(next.range, 0.5...1.5)
        owner.panels.togglePlayback(draft.reference.sessionID)
        XCTAssertTrue(next.playing)
        XCTAssertNil(draft.editor)
        XCTAssertEqual(draft.info.duration, 1, accuracy: 0.001)
        draft.edit()
        XCTAssertNotNil(draft.editor)
        draft.editor?.close()
        let chosen = dir.appendingPathComponent("Edited.gif")
        try await draft.export(to: chosen)
        let cut = try await RecordingClip.load(url: chosen, format: .gif)
        XCTAssertEqual(cut.duration, 1, accuracy: 0.01)
        do {
            try await draft.export(to: chosen)
            XCTFail("不应直接覆盖已有文件")
        } catch { XCTAssertEqual(draft.info.phase, .ready) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
        XCTAssertTrue(owner.panels.hasPendingPreview)
        owner.panels.closePreview(matching: draft.reference)
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertFalse(owner.panels.hasPendingPreview)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: chosen.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertTrue(store.records.isEmpty)
    }

    @MainActor func testRecordingCards() async throws {
        _ = NSApplication.shared
        let size = CapturePreviewLayout.size
        let image = DesignFixture.schedule()
        let group = HStack(spacing: 20) {
            ForEach([false, true], id: \.self) { hover in
                CaptureCard(image: image, copyStatus: nil, hovered: hover,
                            recording: RecordingInfo(format: .gif, duration: 6, phase: .ready),
                            action: { _ in }, dismiss: {})
                    .frame(width: size.width, height: size.height)
                    .shadow(color: .black.opacity(0.14), radius: 8, y: 4)
            }
        }.padding(24)
            .background(LinearGradient(colors: [Color(red: 0.76, green: 0.85, blue: 1), Color(red: 0.85, green: 0.83, blue: 0.94)], startPoint: .topLeading, endPoint: .bottomTrailing))
        let host = NSHostingView(rootView: group.environment(\.controlActiveState, .key))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 2 * size.width + 68, height: size.height + 48),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        host.sizingOptions = []
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(140))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 4500)
        if let folder = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] {
            try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("RecordingPreview.png"))
        }
    }
}

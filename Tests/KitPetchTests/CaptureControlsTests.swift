import SwiftUI
import XCTest
@testable import KitPetch

final class CaptureControlsTests: XCTestCase {
    @MainActor func testReadableLongAndNativeImageSizes() {
        let frame = CGSize(width: 800, height: 500)
        let odd = CGSize(width: 403, height: 201)
        let long = CGSize(width: 2000, height: 10000)
        XCTAssertEqual(HistoryPixelPreview.size(pixels: odd, available: frame, density: 2, actual: false),
                       CGSize(width: 201.5, height: 100.5))
        XCTAssertEqual(HistoryPixelPreview.size(pixels: long, available: frame, density: 2, actual: false),
                       CGSize(width: 780, height: 3900))
        XCTAssertEqual(HistoryPixelPreview.size(pixels: long, available: frame, density: 1, actual: true), long)
        let wide = CGSize(width: 2560, height: 1600)
        XCTAssertEqual(HistoryPixelPreview.size(pixels: wide, available: frame, density: 2, actual: false),
                       CGSize(width: 768, height: 480))
    }

    func testControlsAvoidScrollTargetAcrossDisplays() {
        for x in [-1720.0, 0.0, 1952.0] {
            let visible = CGRect(x: x, y: -180, width: 1600, height: 946)
            for rect in [visible, visible.insetBy(dx: 70, dy: 112), CGRect(x: x, y: -179, width: 200, height: 80),
                         CGRect(x: x+1330, y: 284, width: 270, height: 470)] {
                let frame = CaptureHUD.frame(around: rect, visible: visible)
                XCTAssertTrue(visible.contains(frame))
                XCTAssertEqual(frame.size, CaptureHUD.size)
                XCTAssertFalse(frame.contains(CGPoint(x: rect.midX, y: rect.midY)))
                if rect != visible { XCTAssertFalse(frame.intersects(rect)) }
            }
        }
        let small = CGRect(x: 0, y: 0, width: 440, height: 320)
        XCTAssertTrue(small.contains(CaptureHUD.frame(around: small, visible: small)))
    }

    func testOutputNamingAndDefaultFormats() throws {
        let base = FileManager.default.temporaryDirectory
        for kind in RecordingFormat.allCases {
            let a = AdvancedCapture.fileURL(in: base, format: kind)
            let b = AdvancedCapture.fileURL(in: base, format: kind)
            XCTAssertEqual(a.deletingLastPathComponent().path, base.path)
            XCTAssertNotEqual(a, b)
            XCTAssertEqual(a.pathExtension, kind.rawValue)
            XCTAssertEqual(kind.durationLimit, kind == .gif ? 30 : 600)
        }
        var old = Preferences()
        old.autoSave = true
        old.history = false
        old.folder = "/dummy"
        let data = try JSONEncoder().encode(old)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("storedVideoFormat"))
        var upgraded = try JSONDecoder().decode(Preferences.self, from: data)
        XCTAssertEqual(upgraded, old)
        XCTAssertEqual(upgraded.videoFormat, .mp4)
        XCTAssertEqual(upgraded.stillFormat, .png)
        upgraded.stillFormat = .tiff
        upgraded.videoFormat = .mov
        upgraded.videoFormat = .gif
        let after = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(upgraded))
        XCTAssertEqual(after.videoFormat, .mov)
        XCTAssertEqual(after.stillFormat, .tiff)
        XCTAssertFalse(after.history)
        XCTAssertTrue(after.autoSave)
        XCTAssertEqual(after.folder, old.folder)
    }

    @MainActor func testNewMenuActionsAndBusyState() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var prefs = Preferences()
        prefs.completeOnboarding(history: true)
        prefs.save(defaults)
        let controller = AppController(defaults: defaults)
        let menu = NSMenu()
        controller.menuNeedsUpdate(menu)
        XCTAssertEqual(menu.items.first?.title, MenuCommand.area.title)
        XCTAssertNil(menu.item(withTitle: "GIF 录制"))
        XCTAssertNil(menu.item(withTitle: MenuCommand.scroll.title))
        let palette = try XCTUnwrap(menu.item(withTitle: MenuCommand.allInOne.title))
        let tools: [MenuCommand] = [.area, .window, .screen, .allInOne, .screenText, .video, .videoWindow, .videoScreen]
        XCTAssertEqual(menu.items.prefix(while: { !$0.isSeparatorItem }).map(\.title), tools.map(\.title))
        XCTAssertEqual(palette.keyEquivalent, "s")
        XCTAssertEqual(palette.keyEquivalentModifierMask, [.option, .shift])
        for tool in tools {
            let item = try XCTUnwrap(menu.item(withTitle: tool.title))
            XCTAssertEqual(item.representedObject as? String, tool.rawValue)
            XCTAssertNotNil(item.action)
            XCTAssertNotNil(item.image)
        }
        controller.advancedCapture = AdvancedCapture(owner: controller, tool: .scroll)
        controller.isCapturing = true
        controller.menuNeedsUpdate(menu)
        XCTAssertEqual(menu.items.map(\.title), ["取消滚动截图"])
        controller.advancedCapture?.requestEnd()
        XCTAssertNil(controller.advancedCapture)
        XCTAssertFalse(controller.isCapturing)
    }

    @MainActor func testRecordingMenuRejectsAnOutdatedActionOrSession() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var prefs = Preferences()
        prefs.completeOnboarding(history: false)
        prefs.save(defaults)
        let controller = AppController(defaults: defaults)
        let menu = NSMenu()
        let session = AdvancedCapture(owner: controller, tool: .video)
        controller.advancedCapture = session
        controller.menuNeedsUpdate(menu)
        let item = try XCTUnwrap(menu.items.first)
        // Simulate a menu held open across a phase change without starting a real stream.
        item.title = "取消启动录制"
        menu.performActionForItem(at: 0)
        XCTAssertTrue(controller.advancedCapture === session)
        item.title = session.menuTitle
        controller.advancedCapture = AdvancedCapture(owner: controller, tool: .video)
        menu.performActionForItem(at: 0)
        XCTAssertNotNil(controller.advancedCapture)
        controller.menuNeedsUpdate(menu)
        menu.performActionForItem(at: 0)
        XCTAssertNil(controller.advancedCapture)
    }

    @MainActor func testScrollRecoveryRequiresExplicitChoiceAndIgnoresRepeatedClicks() {
        let state = CaptureProgress(tool: .scroll, video: .mp4)
        var events: [CaptureProgress.Recovery] = []
        state.retryScroll = { events.append(.retry) }
        state.manualScroll = { events.append(.manual) }
        state.phase = .running
        XCTAssertFalse(state.scrollBlocked)
        state.recoverScroll(.manual)
        state.scrollBlocked = true
        XCTAssertTrue(events.isEmpty)
        state.recoverScroll(.retry)
        state.recoverScroll(.manual)
        XCTAssertEqual(events, [.retry])
        state.scrollBlocked = true
        state.recoverScroll(.manual)
        XCTAssertEqual(events, [.retry, .manual])
        state.scrollBlocked = true
        state.phase = .saving
        state.recoverScroll(.retry)
        XCTAssertEqual(events, [.retry, .manual])
    }

    @MainActor func testRecordingFormatIsLocalToSelectionAndLockedFromStart() {
        for initial in [RecordingFormat.mp4, .mov] {
            var preferences = Preferences()
            preferences.videoFormat = initial
            let state = CaptureProgress(tool: .video, video: preferences.videoFormat)
            XCTAssertEqual(state.format, initial)
            for selected in RecordingFormat.allCases {
                state.selectFormat(selected)
                XCTAssertEqual(state.format, selected)
            }
            state.selectFormat(.gif)
            for phase in [CapturePhase.starting, .running, .paused, .saving] {
                state.phase = phase
                state.selectFormat(.mp4)
                XCTAssertEqual(state.format, .gif)
            }
            XCTAssertEqual(CaptureProgress(tool: .video, video: preferences.videoFormat).format, initial)
        }
        let scroll = CaptureProgress(tool: .scroll, video: .mov)
        scroll.selectFormat(.gif)
        XCTAssertEqual(scroll.format, .mov)
    }

    @MainActor func testControlStates() throws {
        XCTAssertEqual(CaptureProgress.clock(30), "00:30")
        XCTAssertEqual(CaptureProgress.clock(600), "10:00")
        let scroll = CaptureProgress(tool: .scroll, video: .mp4)
        let auto = CaptureProgress(tool: .scroll, video: .mp4)
        let gif = CaptureProgress(tool: .video, video: .gif)
        let movie = CaptureProgress(tool: .video, video: .mov)
        let running = CaptureProgress(tool: .video, video: .mp4)
        XCTAssertEqual(gif.format, .gif)
        XCTAssertEqual(movie.format, .mov)
        scroll.phase = .running
        scroll.hint = "请缓慢向下滚动"
        scroll.scrollSize = "1440 px  ·  1 帧"
        auto.phase = .running
        auto.automaticScroll = true
        auto.hint = "正在自动滚动"
        auto.scrollSize = "5280 px  ·  6 帧"
        gif.phase = .starting
        movie.phase = .paused
        running.phase = .running
        running.elapsed = 63
        XCTAssertEqual(auto.menuTitle, "完成滚动截图")
        XCTAssertEqual(running.menuTitle, "结束录制")
        XCTAssertEqual(movie.menuTitle, "结束录制")
        XCTAssertEqual(gif.menuTitle, "取消启动录制")
        gif.phase = .saving
        XCTAssertEqual(gif.menuTitle, "正在生成预览…")
        guard let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] else { return }
        _ = NSApplication.shared
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let blocked = CaptureProgress(tool: .scroll, video: .mp4)
        blocked.phase = .running
        blocked.scrollBlocked = true
        blocked.hint = "页面没有响应"
        blocked.scrollSize = "1440 px  ·  1 帧"
        let states = [scroll, auto, blocked]
        let proof = VStack(spacing: 24) {
            ForEach(states.indices, id: \.self) { i in
                ScrollControlStrip(state: states[i], end: {}, discard: {})
                    .shadow(color: .black.opacity(0.15), radius: 10, y: 5)
            }
        }.padding(40).background(LinearGradient(colors: [
            Color(red: 0.67,green: 0.87,blue: 1), Color(red: 0.79,green: 0.79,blue: 1),
            Color(red: 0.95,green: 0.83,blue: 0.9)], startPoint: .topLeading, endPoint: .bottomTrailing))
            .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: proof)
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.cgImage)
        XCTAssertEqual(image.width, Int(CaptureHUD.size.width + 80) * 2)
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try png.write(to: directory.appendingPathComponent("CaptureControls.png"), options: .atomic)
    }
}

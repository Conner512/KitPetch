import AppKit
import SwiftUI
import XCTest
@testable import KitPetch

/// Exercise the same Escape handoff as Carbon without reserving any real shortcuts.
@MainActor private final class PresentationKeys: HotKeyRegistry {
    var escape: (() -> Void)?
    func install(_ chords: [ShortcutAction: KeyChord],
                 action: @escaping (ShortcutAction) -> Void) -> Set<ShortcutAction> { [] }
    func suspendBindings() {}
    func stop() { escape = nil }
    func setEscape(_ action: (() -> Void)?) -> Bool {
        escape = action
        return action != nil
    }
}

final class PresentationHistoryTests: XCTestCase, SilentRecordingFixtures {
    @MainActor private func controller() throws -> (AppController, HotKeys, PresentationKeys) {
        _ = NSApplication.shared
        guard let screen = NSScreen.screens.first(where: { $0.visibleFrame.width >= 600 }) else {
            throw XCTSkip("Needs a WindowServer desktop")
        }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let app = AppController(defaults: defaults, store: HistoryStore(directory: try sandbox(), days: 30),
                                clipboard: ClipboardService(board: WorkflowBoard()))
        app.prefs.completeOnboarding(history: true)
        let registry = PresentationKeys()
        let keys = HotKeys(defaults: defaults, registry: registry)
        keys.start()
        app.presentationSession = PresentationSession(screen: screen, keys: keys) { [weak app] _ in
            app?.stopPresentation()
        }
        return (app, keys, registry)
    }

    @MainActor private func historyWindow() -> KeyPanel {
        let rect = CGRect(x: 100, y: 60, width: 1080, height: HistoryPanelView.idealHeight)
        let panel = KeyPanel(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.alphaValue = 0
        panel.level = .floating
        return panel
    }

    @MainActor func testMOVFilterSpaceAndTimelineKeepPresentationAliveUntilSecondEscape() async throws {
        let clip = try await fixture(sandbox(), format: .mov)
        let (app, keys, registry) = try controller()
        defer { app.closeHistory(animated: false); app.stopPresentation(); keys.stop() }
        let session = try XCTUnwrap(app.presentationSession)
        let canvas = try XCTUnwrap(NSApp.windows.first { session.hud.ink.isPassiveCanvas($0) })
        let tools = try XCTUnwrap(session.hud.controls.tools.window)
        let id = try XCTUnwrap(app.store.add(.files([clip.url]), source: "Finder"))
        app.store.add(.text("Select the video filter"), source: "Test")
        session.hud.ink.enabled = true
        let panel = historyWindow()
        app.panel = panel
        XCTAssertFalse(session.hud.ink.enabled)
        XCTAssertTrue(canvas.ignoresMouseEvents)
        XCTAssertGreaterThan(panel.level.rawValue, tools.level.rawValue)
        XCTAssertNil(registry.escape)
        let root = HistoryPanelView(store: app.store, targetName: nil, paused: false, enabled: true,
                                    playback: app.historyPlayback) { action, _ in
            guard action == .close else { return XCTFail("Unexpected action outside the inline player") }
            app.closeHistory(animated: false)
        }
        let host = NSHostingView(rootView: root.environment(\.locale, Locale(identifier: "zh-Hans")))
        host.sizingOptions = []
        panel.contentView = host
        panel.order(.below, relativeTo: 0)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        func checkHit(_ point: CGPoint) throws {
            // A queued mouse-down can still name the former drawing window.
            let old = canvas.convertPoint(fromScreen: panel.convertPoint(toScreen: point))
            let dismissal = try XCTUnwrap(app.historyDismissal)
            dismissal.localClick(in: canvas, at: old)
            dismissal.localClick(in: panel, at: point)
        }
        func mouse(_ type: NSEvent.EventType, _ point: CGPoint) async throws {
            if type == .leftMouseDown { try checkHit(point) }
            panel.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
            try await Task.sleep(for: .milliseconds(45))
            XCTAssertIdentical(app.panel, panel)
            host.layoutSubtreeIfNeeded()
        }
        func key(_ code: UInt16, _ text: String) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: text,
                charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
            XCTAssertFalse(keys.consumeLocal(event))
            // XCTest need not own desktop focus. Invoke the attached handler only.
            let handle = try XCTUnwrap(panel.historyKeyObserver?.handler)
            XCTAssertTrue(handle(event, false))
        }
        let filter = CGPoint(x: 600, y: host.bounds.height - HistoryPanelView.headerHeight / 2)
        try await mouse(.leftMouseDown, filter)
        try await mouse(.leftMouseUp, filter)
        try key(49, " ")
        for _ in 0..<100 where !app.historyPlayback.playing { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(app.historyPlayback.current?.id, id)
        XCTAssertTrue(app.historyPlayback.playing)
        try key(49, " ")
        XCTAssertFalse(app.historyPlayback.playing)
        // SwiftUI can defer creating a gesture recognizer in a zero-alpha window.
        // Exercise the inspector's real MOV player and dismissal monitors here.
        // HistoryLocalPlaybackTests covers the gesture on an isolated timeline.
        let player = try XCTUnwrap(app.historyPlayback.video?.player)
        let transport = try XCTUnwrap(player.transport)
        for (x, seconds) in [(550.0, 1.5), (925.0, 0.35)] {
            try checkHit(CGPoint(x: x, y: 92))
            player.seek(to: seconds)
            // Allow the next-turn outside-click dismissal to run, if any.
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            XCTAssertIdentical(app.panel, panel)
            XCTAssertIdentical(app.presentationSession, session)
            XCTAssertIdentical(app.historyPlayback.video?.player, player)
            XCTAssertIdentical(player.transport, transport)
            XCTAssertEqual(transport.selection.position, seconds, accuracy: 0.001)
            XCTAssertFalse(app.historyPlayback.playing)
        }
        try key(53, "\u{1b}")
        XCTAssertNil(app.panel)
        XCTAssertNil(app.historyPlayback.current)
        XCTAssertIdentical(app.presentationSession, session)
        XCTAssertEqual(app.store.content(id), .files([clip.url]))
        try XCTUnwrap(registry.escape)()
        XCTAssertNil(app.presentationSession)
        XCTAssertNil(registry.escape)
    }

    @MainActor func testRepeatedHistoryHandoffRevealsToolsAndRestoresEscape() async throws {
        let (app, keys, registry) = try controller()
        defer { app.closeHistory(animated: false); app.stopPresentation(); keys.stop() }
        let session = try XCTUnwrap(app.presentationSession)
        let main = try XCTUnwrap(session.hud.controls.main.window)
        let canvas = try XCTUnwrap(NSApp.windows.first { session.hud.ink.isPassiveCanvas($0) })
        for i in 0..<100 {
            let panel = historyWindow()
            app.panel = panel
            XCTAssertNil(registry.escape)
            if i.isMultiple(of: 2) {
                session.hud.controls.onFold?()
                XCTAssertTrue(main.ignoresMouseEvents)
                app.handle(.presentation)
                XCTAssertTrue(main.isVisible && !main.ignoresMouseEvents)
            } else {
                let outside = canvas.convertPoint(fromScreen: panel.convertPoint(toScreen: CGPoint(x: -20, y: 10)))
                app.historyDismissal?.localClick(in: canvas, at: outside)
                await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            }
            XCTAssertNil(app.panel)
            XCTAssertIdentical(app.presentationSession, session)
            XCTAssertNotNil(registry.escape)
        }
        let panel = historyWindow()
        app.panel = panel
        app.stopPresentation()
        XCTAssertEqual(panel.level, .floating)
        app.closeHistory(animated: false)
        XCTAssertNil(registry.escape)
    }
}

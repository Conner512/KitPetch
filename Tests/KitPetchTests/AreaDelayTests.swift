import AppKit
import XCTest
@testable import KitPetch

@MainActor
final class AreaDelayTests: XCTestCase {
    func testOnlyStillSelectionsOfferDelayAndChoiceRequiresConfirmation() throws {
        _ = NSApplication.shared
        for width in [320, 360, 533, 534, 620, 1440] {
            let frame = CGRect(x: 0, y: 0, width: width, height: 600)
            let selection = CGRect(x: 23.5, y: 150, width: 256, height: 305.5)
            for tool: CaptureTool in [.scroll, .video, .area, .area] {
                let picker = RegionSelectionView(size: frame.size, visible: frame, scale: 2,
                                                 state: CaptureProgress(tool: tool, video: .mp4))
                XCTAssertEqual(picker.captureDelay, .immediate)
                XCTAssertTrue(picker.bar.findDelayButton?.isHiddenOrHasHiddenAncestor ?? true)
                picker.setSelection(selection)
                picker.layoutSubtreeIfNeeded()
                guard tool == .area else { XCTAssertNil(picker.bar.findDelayButton); continue }
                let button = try XCTUnwrap(picker.bar.findDelayButton)
                XCTAssertFalse(button.isHiddenOrHasHiddenAncestor)
                XCTAssertNotNil(button.image)
                XCTAssertNotNil(button.accessibilityLabel())
                var confirmations = [AreaDelay]()
                picker.onConfirm = { [weak picker] rect, action in
                    XCTAssertEqual(rect, selection)
                    XCTAssertEqual(action, .captureStill)
                    if let picker { confirmations.append(picker.captureDelay) }
                }
                XCTAssertEqual(button.options().items.map(\.tag), [0, 3, 5, 10])
                for choice: AreaDelay in [.three, .five, .ten, .immediate] {
                    let count = confirmations.count
                    try button.pick(choice)
                    XCTAssertEqual(picker.captureDelay, choice)
                    XCTAssertEqual(button.options().items.filter { $0.state == .on }.map(\.tag), [choice.rawValue])
                    XCTAssertEqual(confirmations.count, count)
                    picker.layoutSubtreeIfNeeded()
                    let rows = picker.bar.subviews.compactMap { $0 as? NSStackView }
                    XCTAssertEqual(rows.count, 2)
                    XCTAssertTrue(rows.allSatisfy { picker.bar.bounds.contains($0.frame) })
                    XCTAssertFalse(rows[0].frame.intersects(rows[1].frame))
                    XCTAssertTrue(picker.bar.bounds.contains(button.convert(button.bounds, to: picker.bar)))
                    if choice == .five { picker.confirmSelection() } else { picker.pressReturn() }
                    XCTAssertEqual(confirmations.count, count + 1)
                    XCTAssertEqual(confirmations.last, choice)
                }
                picker.clear()
                XCTAssertTrue(button.isHiddenOrHasHiddenAncestor || button.superview == nil)
            }
        }
    }

    func testBilingualMenuAndCountdown() {
        for (locale, now, remaining) in [("zh-Hans", "立即", "10 秒  ·  Esc 取消"), ("en", "Immediately", "10s  ·  Esc to cancel")] {
            XCTAssertEqual(RecordingStrings.text("immediate", table: "Delay", language: locale), now)
            XCTAssertEqual(RecordingStrings.text("countdown", table: "Delay", language: locale, 10), remaining)
            for key in ["delay", "changed", "escape", "seconds", "short"] {
                XCTAssertNotEqual(RecordingStrings.text(key, table: "Delay", language: locale), key)
            }
        }
    }

    func testDeadlineIntervalsAndSingleHandoff() async throws {
        for value: AreaDelay in [.three, .five, .ten] {
            let timer = AreaCountdown()
            var escape: (() -> Void)?
            var ticks = [Int]()
            var deadlines = [ContinuousClock.Instant]()
            try await timer.wait(value, bind: { escape = $0; return true }, abort: { XCTFail("Unexpected cancellation") },
                                 update: { ticks.append($0) }, sleep: { deadlines.append($0) })
            XCTAssertNotNil(escape)
            XCTAssertEqual(ticks, Array((1...value.rawValue).reversed()))
            for (previous, next) in zip(deadlines, deadlines.dropFirst()) { XCTAssertEqual(next - previous, .seconds(1)) }
            try timer.beginCapture()
            XCTAssertNil(escape)
            XCTAssertThrowsError(try timer.beginCapture())
            timer.cancel()
            XCTAssertEqual(timer.phase, .capturing)
            timer.finish()
            XCTAssertEqual(timer.phase, .finished)
        }
    }

    func testCountdownIndicatorIsPassiveAndPrefersSpaceOutsideSelection() {
        _ = NSApplication.shared
        let visible = CGRect(x: -1440, y: 110, width: 1440, height: 872)
        let hud = CaptureHUD()
        for area in [visible, visible.insetBy(dx: 25, dy: 120), visible.insetBy(dx: 400, dy: 0)] {
            let label = NSTextField(labelWithString: "10s  ·  Esc to cancel")
            let panel = hud.countdownPanel(label, around: area, visible: visible)
            defer { panel.close() }
            XCTAssertTrue(visible.contains(panel.frame))
            if area != visible { XCTAssertFalse(area.intersects(panel.frame)) }
            XCTAssertTrue(panel.ignoresMouseEvents)
            XCTAssertFalse(panel.isVisible || panel.canBecomeKey || panel.canBecomeMain || panel.hasShadow)
            XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
            XCTAssertTrue(panel is CaptureOverlayPanel)
            XCTAssertTrue(label.window === panel)
        }
    }

    func testEscReplacementAndDisplayChangesTearDownOnce() async throws {
        _ = NSApplication.shared
        for event in ["escape", "replace", "display", "space"] {
            let timer = AreaCountdown()
            var aborts = 0, unbindings = 0
            var escape: (() -> Void)?
            do {
                try await timer.wait(.ten, bind: { action in
                    escape = action
                    if action == nil { unbindings += 1 }
                    return true
                }, abort: { aborts += 1 }, update: { _ in }, sleep: { _ in
                    switch event {
                    case "escape": escape?()
                    case "replace": timer.cancel()
                    case "display": NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
                    default: NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
                    }
                })
                XCTFail("Cancellation reached capture")
            } catch is CancellationError {}
            XCTAssertEqual(timer.phase, .finished)
            XCTAssertThrowsError(try timer.beginCapture())
            timer.cancel()
            timer.finish()
            XCTAssertEqual(timer.invalidated, event == "display" || event == "space")
            XCTAssertEqual(aborts, 1)
            XCTAssertEqual(unbindings, 1)
            XCTAssertNil(escape)
        }
    }

    func testDelayedDesktopIconsRequirePermissionAtBothEnds() throws {
        _ = NSApplication.shared
        let suite = "KitPetch.AreaDelay.Visibility." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppController(defaults: defaults, panels: ImagePanels(availableScreens: { [] }))
        for initial in [false, true] {
            app.prefs.showDesktopIconsDuringCapture = initial
            let snapshot = app.captureVisibility
            for current in [false, true] {
                app.prefs.showDesktopIconsDuringCapture = current
                XCTAssertEqual(snapshot.forDelayedAcquisition().showDesktopIcons, initial && current)
                XCTAssertEqual(snapshot.showDesktopIcons, initial)
            }
        }
    }

    func testToastsAreExcludedLikeTheCountdownControls() {
        _ = NSApplication.shared
        for interactive in [false, true] {
            let panel = AppController.makeToastPanel(CGRect(x: 20, y: 20, width: 220, height: 40),
                                                     interactive: interactive)
            defer { panel.close() }
            XCTAssertTrue(panel is CaptureOverlayPanel)
            XCTAssertEqual(panel.ignoresMouseEvents, !interactive)
            XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        }
    }

    func testUnavailableEscapeFailsBeforePresenting() async throws {
        let timer = AreaCountdown()
        var registrations = [Bool]()
        do {
            try await timer.wait(.three, bind: { registrations.append($0 != nil); return false },
                                 abort: { XCTFail() }, update: { _ in XCTFail() })
            XCTFail()
        } catch AreaCountdown.Failure.escape {}
        XCTAssertEqual(registrations, [true, false])
        XCTAssertEqual(timer.phase, .finished)
        XCTAssertThrowsError(try timer.beginCapture())
    }

    func testDisplayChangeCancelsAnInFlightFrame() async throws {
        let timer = AreaCountdown()
        var aborts = 0
        try await timer.wait(.three, bind: { _ in true }, abort: { aborts += 1 },
                             update: { _ in }, sleep: { _ in })
        try timer.beginCapture()
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        XCTAssertTrue(timer.invalidated)
        XCTAssertEqual(timer.phase, .finished)
        XCTAssertEqual(aborts, 1)
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        XCTAssertEqual(aborts, 1)
    }

    func testFixedDisplayIdentityZoomAndPixelBounds() {
        let frame = CGRect(x: -1440, y: 110, width: 1440, height: 900)
        let mode = RecentCaptureRegion.Display(uuid: "left", size: frame.size, scale: 2,
                                                pixels: CGSize(width: 2880, height: 1800), rotation: 0)
        let rect = CGRect(x: 120.5, y: 70, width: 581.5, height: 304)
        func selection(_ rect: CGRect) -> DelayedSelection {
            DelayedSelection(id: 5, frame: frame, region: RecentCaptureRegion(display: mode, rect: rect))
        }
        let selectionAtStart = selection(rect)
        XCTAssertTrue(selectionAtStart.matches(id: 5, frame: frame, mode: mode))
        XCTAssertFalse(selectionAtStart.matches(id: 6, frame: frame, mode: mode))
        XCTAssertFalse(selectionAtStart.matches(id: 5, frame: frame.offsetBy(dx: 10, dy: 0), mode: mode))
        let scaled = RecentCaptureRegion.Display(uuid: "left", size: frame.size, scale: 1, pixels: frame.size, rotation: 0)
        XCTAssertFalse(selectionAtStart.matches(id: 5, frame: frame, mode: scaled))
        for invalid in [CGRect.zero, rect.offsetBy(dx: 1000, dy: 0), rect.offsetBy(dx: 0.1, dy: 0)] {
            XCTAssertFalse(selection(invalid).matches(id: 5, frame: frame, mode: mode))
        }
    }
}

extension NSView {
    @MainActor var findDelayButton: AreaDelayButton? {
        if let button = self as? AreaDelayButton { return button }
        return subviews.lazy.compactMap(\.findDelayButton).first
    }
}

extension AreaDelayButton {
    @MainActor func pick(_ value: AreaDelay) throws {
        let menu = options()
        let item = try XCTUnwrap(menu.item(withTag: value.rawValue))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
    }
}

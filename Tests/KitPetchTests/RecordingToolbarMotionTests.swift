import AppKit
import QuartzCore
import XCTest
@testable import KitPetch

final class RecordingToolbarMotionTests: XCTestCase {
    func testHandoffCurveAndReducedMotion() {
        for reduced in [false, true] {
            let motion = RecordingToolbarMotion(reduceMotion: reduced)
            let start = motion.sample(at: -1)
            let end = motion.sample(at: 2)
            XCTAssertEqual(start.outgoingAlpha, 1)
            XCTAssertEqual(start.outgoingY, 0)
            XCTAssertEqual(start.incomingAlpha, 0)
            XCTAssertEqual(end.incomingAlpha, 1)
            XCTAssertEqual(end.incomingY, 0)
            XCTAssertEqual(end.outgoingAlpha, 0)
            var last = start
            for i in 0...120 {
                let frame = motion.sample(at: Double(i) / 120)
                XCTAssertGreaterThanOrEqual(frame.incomingAlpha, last.incomingAlpha)
                XCTAssertLessThanOrEqual(frame.outgoingAlpha, last.outgoingAlpha)
                XCTAssertGreaterThanOrEqual(frame.incomingY, last.incomingY)
                XCTAssertGreaterThanOrEqual(frame.outgoingY, last.outgoingY)
                XCTAssertGreaterThan(frame.incomingAlpha + frame.outgoingAlpha, 0.25)
                if reduced {
                    XCTAssertEqual(frame.incomingY, 0)
                    XCTAssertEqual(frame.outgoingY, 0)
                    XCTAssertEqual(frame.incomingAlpha + frame.outgoingAlpha, 1, accuracy: 0.0001)
                } else {
                    XCTAssertLessThan(min(frame.incomingAlpha, frame.outgoingAlpha), 0.2)
                }
                last = frame
            }
            XCTAssertLessThanOrEqual(motion.duration, reduced ? 0.15 : 0.3)
        }
    }

    @MainActor func testReducedMotionUsesOpacityOnly() throws {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 350, height: 102))
        let old = NSView(frame: root.bounds), new = NSView(frame: root.bounds)
        for view in [old, new] {
            view.wantsLayer = true
            root.addSubview(view)
        }
        let motion = RecordingToolbarMotion(reduceMotion: true)
        motion.animate(from: old, to: new)
        for view in [old, new] {
            let group = try XCTUnwrap(view.layer?.animation(forKey: RecordingToolbarMotion.transitionKey) as? CAAnimationGroup)
            XCTAssertEqual(group.animations?.count, 1)
            XCTAssertEqual((group.animations?.first as? CAKeyframeAnimation)?.keyPath, "opacity")
            XCTAssertEqual(group.duration, motion.duration)
        }
    }

    @MainActor func testInterruptedHandoffRetiresOnlyTheSelectionControls() async throws {
        _ = NSApplication.shared
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 620, height: 66))
        let old = RecordingToolbarContent(size: host.bounds.size, compact: false)
        let live = RecordingToolbarContent(size: host.bounds.size, compact: false)
        host.addSubview(old)
        host.addSubview(live)
        old.retire()
        RecordingToolbarMotion(reduceMotion: false).animate(from: old, to: live)
        old.layer?.removeAllAnimations()
        live.layer?.removeAllAnimations()
        CATransaction.flush()
        try await Task.sleep(for: .milliseconds(360))
        XCTAssertNil(old.superview)
        XCTAssertTrue(live.superview === host)
        XCTAssertEqual(live.alphaValue, 1)
        XCTAssertEqual(live.frame, host.bounds)
    }

    @MainActor func testFastStartDoesNotReplayOrBlockRecordingControls() throws {
        _ = NSApplication.shared
        let key = RecordingToolbarMotion.transitionKey
        for format in RecordingFormat.allCases {
            for width: CGFloat in [360, 860] {
                let bounds = NSRect(x: 0, y: 0, width: width, height: 580)
                let state = CaptureProgress(tool: .video, video: format)
                let picker = RegionSelectionView(size: bounds.size, visible: bounds, scale: 2, state: state, labels: .init(language: "zh-Hans"))
                picker.setSelection(bounds.insetBy(dx: 40, dy: 120))
                let bar = try XCTUnwrap(picker.recordingToolbar)
                let initial = bar.content
                bar.transfer(to: .zero, pixels: .init(width: 560, height: 680))
                let panel = CaptureHUD().recordingPanel(bar, visible: bounds)
                defer { panel.close() }
                let host = try XCTUnwrap(panel.contentView)
                let glass = try XCTUnwrap(bar.subviews.first)
                let frame = panel.frame
                XCTAssertTrue(initial.superview === bar)
                XCTAssertNil(initial.hitTest(NSPoint(x: 20, y: 20)))
                var pauses = 0, stops = 0, cancels = 0
                let strip = CaptureStrip(state: state, togglePause: {
                    pauses += 1
                    state.phase = state.phase == .paused ? .running : .paused
                }, end: { stops += 1 }, discard: { cancels += 1 })
                state.phase = .starting
                bar.bind(strip, animated: true)
                let active = bar.content
                XCTAssertTrue(initial === bar.outgoingContent)
                XCTAssertFalse(active === initial)
                XCTAssertNil(glass.layer?.animation(forKey: key))
                XCTAssertNotNil(initial.layer?.animation(forKey: key))
                XCTAssertNotNil(active.layer?.animation(forKey: key))
                XCTAssertEqual(active.alphaValue, 1)
                func button(_ title: String) throws -> NSButton {
                    host.layoutSubtreeIfNeeded()
                    let buttons = active.actions.arrangedSubviews.compactMap { $0 as? NSButton }
                    let b = try XCTUnwrap(buttons.first { $0.title == title && !$0.isHiddenOrHasHiddenAncestor })
                    let point = b.convert(.init(x: b.bounds.midX, y: b.bounds.midY), to: host.superview)
                    let hit = try XCTUnwrap(host.hitTest(point))
                    XCTAssertTrue(hit === b || hit.isDescendant(of: b))
                    return b
                }
                let cancel = try button("取消")
                let cancelRect = cancel.convert(cancel.bounds, to: bar)
                XCTAssertTrue(cancel.sendAction(cancel.action, to: cancel.target))
                XCTAssertEqual(cancels, 1)
                state.phase = .running
                let stop = try button("结束录制")
                XCTAssertEqual(stop.convert(stop.bounds, to: bar), cancelRect)
                for title in ["暂停录制", "继续录制"] {
                    let pause = try button(title)
                    XCTAssertTrue(pause.sendAction(pause.action, to: pause.target))
                }
                XCTAssertEqual(pauses, 2)
                XCTAssertTrue(stop.sendAction(stop.action, to: stop.target))
                XCTAssertEqual(stops, 1)
                // Force the entrance to finish, then exercise a clock tick
                // and a second bind. Neither may re-install the transition.
                active.layer?.removeAnimation(forKey: key)
                state.elapsed = 24
                bar.bind(strip, animated: true)
                XCTAssertNil(active.layer?.animation(forKey: key))
                XCTAssertTrue(bar.content === active)
                XCTAssertTrue(glass === bar.subviews.first)
                XCTAssertEqual(panel.frame, frame)
                state.phase = .saving
                XCTAssertTrue(active.actions.arrangedSubviews.allSatisfy { $0.isHidden })
            }
        }
    }
}

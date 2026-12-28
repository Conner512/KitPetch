import AppKit
import ScreenCaptureKit
import XCTest
@testable import KitPetch

/// Opt-in WindowServer exercise. The only target is this test's opaque fixture.
/// No file, clipboard, history, permissions request or system preference changes.
@MainActor
final class AreaDelayDesktopTests: XCTestCase {
    private final class DevicePage: NSView {
        let tooltip = NSTextField(labelWithString: "DEMO-042   •   Link active")
        override init(frame: CGRect) {
            super.init(frame: frame)
            tooltip.frame = CGRect(x: frame.midX - 100, y: frame.midY - 40, width: 200, height: 80)
            tooltip.drawsBackground = true
            tooltip.backgroundColor = NSColor(srgbRed: 0.08, green: 0.95, blue: 0.17, alpha: 1)
            tooltip.alignment = .center
            tooltip.textColor = .black
            tooltip.isHidden = true
            addSubview(tooltip)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func mouseEntered(with event: NSEvent) { tooltip.isHidden = false }
    }

    func testThreeFiveTenSecondsCaptureNewTooltipAndReleasePanels() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["KITPETCH_DELAY_DESKTOP"] == "1",
                          "Set KITPETCH_DELAY_DESKTOP=1 for the desktop fixture.")
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.screens.first { $0.visibleFrame.width >= 540 && $0.visibleFrame.height >= 380 })
        let frame = CGRect(x: floor(screen.visibleFrame.midX) - 250, y: floor(screen.visibleFrame.midY) - 165,
                           width: 500, height: 330)
        let window = NSPanel(contentRect: frame, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.hasShadow = false
        window.level = .init(rawValue: NSWindow.Level.statusBar.rawValue - 3)
        window.backgroundColor = NSColor(srgbRed: 0.05, green: 0.18, blue: 0.96, alpha: 1)
        let page = DevicePage(frame: CGRect(origin: .zero, size: frame.size))
        window.contentView = page
        window.orderFrontRegardless()
        defer { window.close() }
        let selection = window.frame.insetBy(dx: 90, dy: 65)
        let local = selection.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY)
        let suite = "KitPetch.AreaDelayTest." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = CaptureService(defaults: defaults)
        let panels = ImagePanels(availableScreens: { [] })
        panels.suspendForCapture()
        defer { service.cancelSelectionForShortcut(); panels.finishCapture() }
        let keys = HotKeys(defaults: defaults)
        keys.start()
        keys.appActivationChanged(true)
        defer { keys.stop() }
        let liveArea = CGPreflightScreenCaptureAccess()
        print("AreaDelayDesktop source = " + (liveArea ? "CaptureService.area" : "currentProcess fixture only"))
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        for delay: AreaDelay in [.three, .five, .ten] {
            page.tooltip.isHidden = true
            window.displayIfNeeded()
            let timer = AreaCountdown()
            defer { timer.finish() }
            var image: CGImage?
            var errorMessage: String?
            var completions = 0
            if liveArea {
                let visibility = CaptureVisibility(panels: panels, showDesktopIcons: true)
                service.capture(.area, visibility: visibility, delayKeys: keys) { result, _, error in
                    completions += 1
                    errorMessage = error
                    image = result.flatMap { StillFormat.pixels(of: $0) }
                }
                try await waitUntil { self.picker(screen) != nil || completions > 0 }
                let picker = try XCTUnwrap(picker(screen), errorMessage ?? "Missing picker")
                XCTAssertEqual(picker.hasSelection, delay != .three)
                XCTAssertEqual(picker.captureDelay, .immediate)
                if !picker.hasSelection { picker.setSelection(local) }
                else { XCTAssertEqual(RecentCaptureRegion.load(from: defaults)?.rect, local) }
                picker.layoutSubtreeIfNeeded()
                try XCTUnwrap(picker.bar.findDelayButton).pick(delay)
                picker.pressReturn()
            }
            let start = ContinuousClock.now
            let hover = Task { @MainActor in
                try await Task.sleep(for: .milliseconds(900))
                XCTAssertNil(self.picker(screen))
                let overlays = NSApp.windows.filter { $0 is CaptureOverlayPanel && $0.isVisible }
                XCTAssertFalse(overlays.isEmpty)
                XCTAssertTrue(overlays.allSatisfy {
                    $0.ignoresMouseEvents && !$0.isKeyWindow && !$0.canBecomeKey &&
                    !$0.canBecomeMain && $0.styleMask.contains(.nonactivatingPanel)
                })
                XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, front)
                // Deliver a synthetic enter to our fixture without moving the
                // user's cursor or posting input into a different application.
                let enter = try XCTUnwrap(NSEvent.enterExitEvent(with: .mouseEntered, location: CGPoint(x: 250, y: 165),
                    modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 1, trackingNumber: 1, userData: nil))
                page.mouseEntered(with: enter)
                window.displayIfNeeded()
            }
            defer { hover.cancel() }
            if liveArea {
                try await waitUntil(seconds: delay.rawValue + 5) { completions > 0 }
                XCTAssertNil(errorMessage)
            } else if #available(macOS 14.4, *) {
                try await timer.present(delay, around: selection, visible: screen.visibleFrame, keys: keys,
                                        abort: { XCTFail("Timer cancelled") })
                try timer.beginCapture()
                let content = try await SCShareableContent.currentProcess
                let own = try XCTUnwrap(content.windows.first { $0.windowID == window.windowNumber })
                let config = SCStreamConfiguration()
                config.ignoreShadowsSingleWindow = true
                let scale = screen.backingScaleFactor
                CaptureRaster.configure(config, pixels: CaptureGeometry.pixels(window.frame.size, scale: scale),
                                        source: nil, wideGamut: false, cursor: false)
                let frame = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: own),
                                                                       configuration: config)
                image = frame.cropping(to: CGRect(x: 90 * scale, y: 65 * scale, width: 320 * scale, height: 200 * scale))
                completions += 1
                timer.finish()
            } else { throw XCTSkip("Current-process screenshots require macOS 14.4.") }
            try await hover.value
            let elapsed = ContinuousClock.now - start
            XCTAssertGreaterThanOrEqual(elapsed, .seconds(delay.rawValue))
            XCTAssertEqual(completions, 1)
            let output = try XCTUnwrap(image)
            let bitmap = NSBitmapImageRep(cgImage: output)
            let target = CaptureGeometry.pixels(selection.size, scale: screen.backingScaleFactor)
            XCTAssertEqual(CGSize(width: output.width, height: output.height), target)
            let center = try XCTUnwrap(bitmap.colorAt(x: output.width / 2, y: output.height / 2)?.usingColorSpace(.sRGB))
            let edge = try XCTUnwrap(bitmap.colorAt(x: 2, y: 2)?.usingColorSpace(.sRGB))
            XCTAssertGreaterThan(center.greenComponent, 0.8)
            XCTAssertLessThan(center.blueComponent, 0.4)
            XCTAssertGreaterThan(edge.blueComponent, 0.8)
            XCTAssertLessThan(edge.greenComponent, 0.4)
            XCTAssertFalse(NSApp.windows.contains { $0 is CaptureOverlayPanel && $0.isVisible })
            print("AreaDelayDesktop \(delay.rawValue)s elapsed=\(elapsed) pixels=\(output.width)x\(output.height)")
        }
    }

    private func picker(_ screen: NSScreen) -> RegionSelectionView? {
        NSApp.windows.first { $0 is RegionPanel && $0.isVisible && $0.frame == screen.frame }?.contentView as? RegionSelectionView
    }

    private func waitUntil(seconds: Int = 5, _ predicate: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(seconds)
        while !predicate() {
            if ContinuousClock.now >= end { throw CocoaError(.fileReadUnknown) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

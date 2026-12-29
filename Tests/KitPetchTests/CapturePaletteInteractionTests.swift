import AppKit
import XCTest
@testable import KitPetch

// Headless AppKit can dispatch a click directly to a panel, but it cannot
// decide which window receives it. CapturePaletteWindowTests covers that part.
private final class PaletteTestDisplay: NSScreen {
    var bounds = CGRect(x: 0, y: 0, width: 2560, height: 1440)
    override var visibleFrame: CGRect { bounds }
    override var frame: CGRect { bounds }
}

@MainActor
final class CapturePaletteInteractionTests: XCTestCase {
    private let palette = CapturePalette()
    private var outcomes = [CaptureTool?]()

    private func open(width: CGFloat = 2560) async throws -> NSPanel {
        _ = NSApplication.shared
        try XCTSkipUnless(NSScreen.screens.isEmpty, "仅在离屏环境中模拟点击。")
        let screen = PaletteTestDisplay()
        screen.bounds = CGRect(x: -width, y: 64, width: width, height: 900)
        palette.present(on: screen, select: { [weak self] tool in self?.outcomes.append(tool) },
                        dismiss: { [weak self] in self?.outcomes.append(nil) })
        let panel = try XCTUnwrap(NSApp.windows.first {
            $0.isVisible && $0.title == ShortcutAction.allInOne.title
        } as? NSPanel)
        panel.contentView?.layoutSubtreeIfNeeded()
        await Task.yield()
        return panel
    }

    private func click(_ panel: NSPanel, x: CGFloat, top: CGFloat) async throws {
        let point = CGPoint(x: x, y: panel.frame.height - top)
        let count = outcomes.count
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            panel.sendEvent(event)
            if type == .leftMouseDown {
                XCTAssertEqual(outcomes.count, count)
                XCTAssertTrue(palette.isVisible)
            }
        }
        try await Task.sleep(for: .milliseconds(20))
    }

    private func key(_ code: UInt16, _ characters: String, in panel: NSPanel) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: code))
        panel.sendEvent(event)
    }

    func testNonactivatingPanelHasBackingForFirstMouse() async throws {
        defer { palette.close() }
        let panel = try await open()
        XCTAssertFalse(panel.ignoresMouseEvents)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(try XCTUnwrap(panel.contentView).acceptsFirstMouse(for: nil))
        let alpha = try XCTUnwrap(panel.backgroundColor).alphaComponent
        XCTAssertGreaterThan(alpha, 0, "A clear window can pass clicks through the glass between glyphs.")
        XCTAssertLessThan(alpha, 1)
    }

    func testFirstClickAndDigitOneSelectAreaOncePerPresentation() async throws {
        defer { palette.close() }
        for (x, top): (CGFloat, CGFloat) in [(104, 49), (104, 42), (104, 68), (66, 49)] {
            let panel = try await open()
            try await click(panel, x: x, top: top)
            XCTAssertEqual(outcomes, [.area])
            XCTAssertFalse(palette.isVisible)
            outcomes.removeAll()
        }
        let panel = try await open()
        try key(18, "1", in: panel)
        XCTAssertEqual(outcomes, [.area])
        XCTAssertFalse(palette.isVisible)
    }

    func testFirstClicksOnEveryTileAndAllGapsIncludingScaledSecondRow() async throws {
        defer { palette.close() }
        for width: CGFloat in [1280, 320] {
            let compact = width < 465
            let columns = compact ? 3 : 5
            for (index, tool) in CaptureTool.allCases.enumerated() {
                let panel = try await open(width: width)
                let scale = panel.frame.width / (compact ? 305 : 465)
                let x = CGFloat(98 + index % columns * 80), y = CGFloat(43 + index / columns * 72)
                if index % columns > 0 {
                    try await click(panel, x: (x - 40) * scale, top: y * scale)
                    XCTAssertTrue(palette.isVisible)
                    XCTAssertTrue(outcomes.isEmpty)
                }
                try await click(panel, x: x * scale, top: y * scale)
                XCTAssertEqual(outcomes, [tool])
                XCTAssertFalse(palette.isVisible)
                outcomes.removeAll()
            }
        }
    }

    func testKeyFocusShowsPassiveHintAndRemovesItBeforeHandoff() async throws {
        defer { palette.close() }
        let panel = try await open()
        try key(123, "", in: panel)
        let tip = try XCTUnwrap(NSApp.windows.first { $0 !== panel && $0 is CaptureOverlayPanel && $0.isVisible })
        XCTAssertTrue(tip.ignoresMouseEvents)
        XCTAssertFalse(tip.frame.intersects(panel.frame))
        XCTAssertTrue((tip.contentView?.subviews.first as? NSTextField)?.stringValue.contains("5") == true)
        try key(36, "\r", in: panel)
        XCTAssertEqual(outcomes, [.video])
        XCTAssertFalse(palette.isVisible)
        XCTAssertFalse(tip.isVisible)
    }

    func testGapEscapeAndReopenWithScaledButtons() async throws {
        defer { palette.close() }
        let first = try await open()
        try await click(first, x: 138, top: 43)
        XCTAssertTrue(palette.isVisible)
        XCTAssertTrue(outcomes.isEmpty)
        try key(53, "\u{1b}", in: first)
        XCTAssertEqual(outcomes, [nil])
        let compact = try await open(width: 320)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: first)
        let scale = compact.frame.width / PaletteLayout.compactSize.width
        try await click(compact, x: 104 * scale, top: 49 * scale)
        XCTAssertEqual(outcomes, [nil, .area])
    }
}

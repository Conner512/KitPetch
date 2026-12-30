import AppKit
import XCTest
@testable import KitPetch

@MainActor
final class PaletteFocusTests: XCTestCase {
    private func escape(_ panel: NSPanel) throws {
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        panel.sendEvent(escape)
    }

    func testEscapeRestoresExistingWindowAndNativeCloseTarget() async throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main else { throw XCTSkip("Requires WindowServer.") }
        let owner = NSWindow(contentRect: NSRect(x: 90, y: 90, width: 360, height: 220),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
        owner.isReleasedWhenClosed = false
        let palette = CapturePalette()
        defer { palette.close(); owner.close() }
        owner.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(120))
        try XCTSkipUnless(NSApp.isActive && owner.isKeyWindow, "Run in an active desktop test host.")
        var dismissals = 0
        for _ in 0..<3 {
            palette.present(on: screen, select: { _ in XCTFail("Unexpected selection") },
                            dismiss: { dismissals += 1 })
            let panel = try XCTUnwrap(NSApp.keyWindow as? NSPanel)
            XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
            try escape(panel)
            try await Task.sleep(for: .milliseconds(60))
            XCTAssertFalse(palette.isVisible)
            XCTAssertTrue(NSApp.isActive && owner.isKeyWindow && owner.isVisible)
            XCTAssertTrue(NSApp.target(forAction: #selector(NSWindow.performClose(_:))) as? NSWindow === owner)
        }
        XCTAssertEqual(dismissals, 3)
        XCTAssertTrue(NSApp.sendAction(#selector(NSWindow.performClose(_:)), to: nil, from: nil))
        XCTAssertFalse(owner.isVisible)
    }

    // Opt in with a second, synthetic desktop fixture. Do not switch to
    // arbitrary user applications to manufacture a background transition.
    func testPreviewHandsOffToComparisonAfterPaletteCancellation() async throws {
        guard let id = ProcessInfo.processInfo.environment["KITPETCH_FOCUS_FIXTURE"],
              id.hasPrefix("local.test."), NSScreen.main != nil,
              let other = NSRunningApplication.runningApplications(withBundleIdentifier: id).first else {
            throw XCTSkip("Requires a dedicated foreground test fixture.")
        }
        let name = UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let board = NSPasteboard.withUniqueName()
        let service = ComparisonService(directory: root.appendingPathComponent("Comparison"))
        let app = AppController(defaults: defaults,
                                store: HistoryStore(directory: root.appendingPathComponent("History"), days: 1),
                                clipboard: ClipboardService(board: board, foreground: { nil }, destination: { nil }),
                                comparisons: service)
        defer {
            app.capturePalette.close()
            app.comparisonWindow?.close()
            app.panels.closeAllPreviews()
            board.releaseGlobally()
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        app.prefs.completeOnboarding(history: false)
        app.prefs.comparison.enabled = true
        app.panels.comparisonEnabled = true
        service.configure(app.prefs)
        other.activate(options: [])
        try await Task.sleep(for: .milliseconds(350))
        try XCTSkipUnless(other.isActive && !NSApp.isActive, "Fixture did not become frontmost.")
        let reference = ShotReference(id: nil)
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        app.presentShot(DesignFixture.note(), reference: reference, outcome: .init(copyStatus: .recorded),
                        on: NSScreen.main)
        try await Task.sleep(for: .milliseconds(240))
        let preview = try XCTUnwrap(NSApp.windows.first {
            !existing.contains(ObjectIdentifier($0)) && $0.isVisible && $0.canBecomeKey &&
            $0.styleMask.contains(.nonactivatingPanel)
        })
        preview.makeKey()
        XCTAssertTrue(preview.isKeyWindow)
        app.handle(.allInOne)
        let panel = try XCTUnwrap(NSApp.keyWindow as? NSPanel)
        XCTAssertFalse(panel === preview)
        try escape(panel)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(other.isActive, "Cancellation alone must not activate KitPetch")
        XCTAssertTrue(preview.isKeyWindow)
        let menu = try XCTUnwrap(app.panels.screenshotMenu(for: reference.sessionID))
        let item = try XCTUnwrap(menu.item(withTitle: "截图对照"))
        menu.performActionForItem(at: menu.index(of: item))
        try await Task.sleep(for: .milliseconds(450))
        let window = try XCTUnwrap(app.comparisonWindow)
        XCTAssertTrue(NSRunningApplication.current.isActive && NSApp.isActive)
        XCTAssertTrue(window.isKeyWindow)
        XCTAssertTrue(NSApp.target(forAction: #selector(NSWindow.performClose(_:))) as? NSWindow === window)
    }
}

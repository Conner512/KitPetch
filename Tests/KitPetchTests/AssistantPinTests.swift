import AppKit
import SwiftUI
import XCTest
@testable import KitPetch

final class AssistantPinTests: XCTestCase {
    @MainActor private func flights() -> [AssistantPinFlight] {
        NSApp.windows.compactMap { $0 as? AssistantPinFlight }.filter(\.isVisible)
    }

    func testPinRestoresExactlyOrFitsTheRemainingDisplay() {
        let external = CGRect(x: -1920, y: -180, width: 1920, height: 1030)
        let primary = CGRect(x: 0, y: 50, width: 1024, height: 768)
        let position = AssistantPinPosition(frame: CGRect(x: -340, y: 550, width: 320, height: 225),
                                            display: 2, visible: external)
        XCTAssertEqual(position.restored(in: external), position.frame)
        XCTAssertEqual(position.restored(in: primary), CGRect(x: 704, y: 593, width: 320, height: 225))
        let large = AssistantPinPosition(frame: CGRect(x: -1780, y: -160, width: 1600, height: 900),
                                         display: 2, visible: external)
        let fitted = large.restored(in: primary)
        XCTAssertTrue(primary.contains(fitted))
        XCTAssertEqual(fitted.size, CGSize(width: 1024, height: 576))
        let narrow = AssistantPinPosition(frame: CGRect(x: -250, y: -180, width: 120, height: 1024),
                                          display: 2, visible: external)
        XCTAssertEqual(narrow.restored(in: primary).size, CGSize(width: 120, height: 768))
    }

    @MainActor func testSameRecordPinsRestoreIndependentlyFromStripAndMenu() throws {
        _ = NSApplication.shared
        let panels = ImagePanels(availableScreens: { [] })
        defer { panels.closePins() }
        XCTAssertEqual(panels.pinStrip(onRestore: {}).frame.size, .zero)
        let record = UUID()
        let existing = Set(NSApp.windows)
        let first = panels.pin(DesignFixture.note(), id: record)
        let window = try XCTUnwrap(NSApp.windows.first { !existing.contains($0) && $0.isVisible && $0 is NSPanel })
        let original = window.frame
        let second = panels.pin(DesignFixture.note(), id: record)
        XCTAssertNotEqual(first, second)
        var changes = 0
        panels.onCollapsedPinsChanged = { changes += 1 }
        panels.collapsePin(first)
        panels.collapsePin(first)
        XCTAssertFalse(window.isVisible)
        XCTAssertTrue(panels.hasPins)
        XCTAssertEqual(panels.collapsedPinMenu().items.count, 1)
        panels.collapsePin(second)
        XCTAssertEqual(changes, 2)

        var dismissals = 0
        let strip = try XCTUnwrap(panels.pinStrip { dismissals += 1 } as? NSHostingView<AssistantPinStrip>)
        XCTAssertEqual(strip.rootView.pins.map(\.id), [second, first])
        XCTAssertGreaterThan(strip.frame.width, 0)
        // Simulate AppKit moving an ordered-out window as display geometry changes.
        window.setFrameOrigin(.zero)
        strip.rootView.restore(first)
        XCTAssertEqual(dismissals, 1)
        XCTAssertEqual(window.frame, original)
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(panels.hasCollapsedPins)

        // The assistant can be off throughout this operation.
        let menu = panels.collapsedPinMenu()
        XCTAssertEqual(menu.items.count, 1)
        XCTAssertNotNil(menu.items[0].image)
        XCTAssertEqual(menu.items[0].representedObject as? UUID, second)
        menu.performActionForItem(at: 0)
        XCTAssertFalse(panels.hasCollapsedPins)
        XCTAssertTrue(panels.hasPins)
        XCTAssertEqual(changes, 4)
        XCTAssertEqual(panels.pinStrip(onRestore: {}).frame.size, .zero)
    }

    @MainActor func testStripScalesWithAssistantWithoutResizingRestoredPins() throws {
        _ = NSApplication.shared
        let panels = ImagePanels(availableScreens: { [] })
        defer { panels.closePins() }
        let existing = Set(NSApp.windows)
        let first = panels.pin(DesignFixture.note(), id: nil)
        let window = try XCTUnwrap(NSApp.windows.first { !existing.contains($0) && $0.isVisible && $0 is NSPanel })
        let original = window.frame
        panels.collapsePin(first)
        for width: CGFloat in [88, 166, 244, 322, 308] {
            if width != 88 { panels.collapsePin(panels.pin(DesignFixture.note(), id: nil)) }
            for scale: CGFloat in [2.0 / 3, 1, 1.5] {
                let strip = try XCTUnwrap(panels.pinStrip(scale: scale) {} as? NSHostingView<AssistantPinStrip>)
                XCTAssertEqual(strip.frame.width, width * scale, accuracy: 0.001)
                XCTAssertEqual(strip.frame.height, 82 * scale, accuracy: 0.001)
                XCTAssertEqual(strip.frame.size, strip.rootView.size)
            }
        }
        let enlarged = try XCTUnwrap(panels.pinStrip(scale: 1.5) {} as? NSHostingView<AssistantPinStrip>)
        enlarged.rootView.restore(first)
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(window.frame, original)
    }

    @MainActor func testImageUpdateAndCloseAllInvalidateHiddenPins() throws {
        _ = NSApplication.shared
        let panels = ImagePanels(availableScreens: { [] })
        defer { panels.closePins() }
        let id = UUID()
        let token = panels.pin(DesignFixture.note(), id: id)
        panels.collapsePin(token)
        let oldMenu = panels.collapsedPinMenu()
        panels.updatePins(id: id, image: DesignFixture.schedule())
        let strip = try XCTUnwrap(panels.pinStrip {} as? NSHostingView<AssistantPinStrip>)
        XCTAssertEqual(strip.rootView.pins.first?.size, CGSize(width: 324, height: 180))
        XCTAssertNotEqual(oldMenu.items.first?.title, panels.collapsedPinMenu().items.first?.title)
        panels.closePins()
        oldMenu.performActionForItem(at: 0)
        XCTAssertFalse(panels.hasPins)
        XCTAssertFalse(panels.hasCollapsedPins)
        XCTAssertTrue(panels.collapsedPinMenu().items.isEmpty)
    }

    @MainActor func testBatchCollapsePreservesPreviouslyHiddenPinsAndRestoresOriginalFrames() throws {
        _ = NSApplication.shared
        let panels = ImagePanels(availableScreens: { [] })
        defer { panels.closePins() }
        var changes = 0
        panels.onCollapsedPinsChanged = { changes += 1 }
        let record = UUID()
        let existing = Set(NSApp.windows)
        let first = panels.pin(DesignFixture.note(), id: record)
        let second = panels.pin(DesignFixture.note(), id: record)
        let third = panels.pin(DesignFixture.note(), id: nil)
        let originals = NSApp.windows.filter { !existing.contains($0) && $0.isVisible && $0 is NSPanel }
        XCTAssertEqual(originals.count, 3)
        let frames = originals.map(\.frame)
        XCTAssertEqual(changes, 3)
        XCTAssertTrue(panels.hasVisiblePins)
        XCTAssertFalse(panels.hasCollapsedPins)
        panels.collapsePin(second)
        XCTAssertTrue(panels.hasVisiblePins && panels.hasCollapsedPins)
        panels.collapseAllPins()
        panels.collapseAllPins()
        XCTAssertFalse(panels.hasVisiblePins)
        XCTAssertTrue(originals.allSatisfy { !$0.isVisible })
        let menu = panels.collapsedPinMenu()
        let tokens = menu.items.compactMap { $0.representedObject as? UUID }
        XCTAssertEqual(Set(tokens), Set([first, second, third]))
        XCTAssertEqual(tokens.last, second)
        XCTAssertEqual(changes, 5)
        panels.suspendForCapture()
        panels.restoreAllPins()
        XCTAssertFalse(panels.hasVisiblePins)
        XCTAssertNoThrow(try panels.hiddenPreviews())
        panels.finishCapture()
        panels.restoreAllPins()
        panels.restoreAllPins()
        XCTAssertEqual(changes, 6)
        XCTAssertTrue(panels.hasVisiblePins)
        XCTAssertFalse(panels.hasCollapsedPins)
        XCTAssertTrue(originals.allSatisfy(\.isVisible))
        XCTAssertEqual(originals.map(\.frame), frames)
        panels.closePins()
        XCTAssertEqual(changes, 7)
        XCTAssertFalse(panels.hasPins || panels.hasVisiblePins || panels.hasCollapsedPins)
    }

    @MainActor func testCollapseUsesVisibleAssistantOrStatusItemAndQuickRestoreCancelsFlights() {
        _ = NSApplication.shared
        let panels = ImagePanels(availableScreens: { [] })
        defer { panels.closePins() }
        let assistant = CGPoint(x: 70, y: 190)
        let status = CGPoint(x: 450, y: 760)
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        var visible = true
        var statusLookups = 0
        panels.assistantAnchor = { visible ? assistant : nil }
        panels.statusItemAnchor = { statusLookups += 1; return status }
        let first = panels.pin(DesignFixture.note(), id: nil)
        panels.pin(DesignFixture.note(), id: nil)
        panels.collapsePin(first)
        XCTAssertEqual(statusLookups, 0)
        if !reduced {
            XCTAssertEqual(flights().map(\.destination), [assistant])
        }
        panels.restoreAllPins()
        XCTAssertTrue(flights().isEmpty)
        visible = false
        panels.collapseAllPins()
        XCTAssertEqual(statusLookups, reduced ? 0 : 1)
        if !reduced {
            XCTAssertEqual(flights().map(\.destination), [status, status])
        }
        panels.restoreAllPins()
        XCTAssertTrue(flights().isEmpty)
        XCTAssertTrue(panels.hasVisiblePins && !panels.hasCollapsedPins)
        panels.suspendForCapture()
        panels.collapseAllPins()
        XCTAssertEqual(statusLookups, reduced ? 0 : 1)
        XCTAssertFalse(panels.hasCollapsedPins)
        panels.finishCapture()
    }

    @MainActor func testCaptureInterruptsCollapseAndDoesNotRestorePin() {
        _ = NSApplication.shared
        let panels = ImagePanels(availableScreens: { [] })
        defer { panels.closePins() }
        panels.assistantAnchor = { CGPoint(x: 90, y: 90) }
        panels.collapsePin(panels.pin(DesignFixture.note(), id: nil))
        panels.suspendForCapture()
        XCTAssertFalse(NSApp.windows.contains { $0 is AssistantPinFlight && $0.isVisible })
        XCTAssertNoThrow(try panels.hiddenPreviews())
        panels.finishCapture()
        XCTAssertTrue(panels.hasCollapsedPins)
        panels.collapsedPinMenu().performActionForItem(at: 0)
        XCTAssertFalse(panels.hasCollapsedPins)
    }

    @MainActor func testReversingEitherFlightKeepsProgressAndOriginalPin() throws {
        _ = NSApplication.shared
        let panels = ImagePanels(availableScreens: { [] })
        defer { panels.closePins() }
        let existing = Set(NSApp.windows)
        let token = panels.pin(DesignFixture.note(), id: nil)
        let original = try XCTUnwrap(NSApp.windows.first { !existing.contains($0) && $0.isVisible && $0 is NSPanel })
        let frame = original.frame
        let assistant = CGPoint(x: 80, y: 290)
        panels.assistantAnchor = { assistant }
        panels.collapsePin(token)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panels.restoreAllPins()
            XCTAssertTrue(flights().isEmpty)
            XCTAssertTrue(original.isVisible)
            XCTAssertEqual(original.alphaValue, 1)
            XCTAssertFalse(original.ignoresMouseEvents)
            return
        }
        let outbound = try XCTUnwrap(flights().first)
        outbound.advance(to: 0.5)
        let progress = outbound.progress
        XCTAssertTrue((0.01...0.99).contains(progress))
        panels.assistantAnchor = { CGPoint(x: 730, y: 500) }
        panels.restoreAllPins()
        let inbound = try XCTUnwrap(flights().first)
        XCTAssertTrue(inbound.restoring)
        XCTAssertEqual(inbound.destination, assistant)
        XCTAssertEqual(inbound.progress, progress, accuracy: 0.001)
        XCTAssertFalse(outbound.isVisible)
        XCTAssertEqual(original.alphaValue, 0)
        XCTAssertTrue(original.ignoresMouseEvents)

        panels.collapseAllPins()
        let reversed = try XCTUnwrap(flights().first)
        XCTAssertFalse(inbound.isVisible)
        XCTAssertFalse(reversed.restoring)
        XCTAssertEqual(reversed.progress, progress, accuracy: 0.001)
        XCTAssertEqual(panels.collapsedPinMenu().numberOfItems, 1)
        XCTAssertFalse(original.isVisible)
        reversed.advance(to: 1)
        XCTAssertTrue(flights().isEmpty)
        panels.restoreAllPins()
        let final = try XCTUnwrap(flights().first)
        XCTAssertEqual(final.destination, CGPoint(x: 730, y: 500))
        final.advance(to: 1)
        XCTAssertTrue(flights().isEmpty)
        XCTAssertTrue(original.isVisible)
        XCTAssertEqual(original.alphaValue, 1)
        XCTAssertFalse(original.ignoresMouseEvents)
        XCTAssertEqual(original.frame, frame)
    }

    @MainActor func testCaptureDuringBatchRestoreShowsOriginalsAndExcludesFlights() throws {
        _ = NSApplication.shared
        let panels = ImagePanels(availableScreens: { [] })
        defer { panels.closePins() }
        let existing = Set(NSApp.windows)
        panels.pin(DesignFixture.note(), id: nil)
        panels.pin(DesignFixture.schedule(), id: nil)
        let originals = NSApp.windows.filter { !existing.contains($0) && $0.isVisible && $0 is NSPanel }
        let frames = originals.map(\.frame)
        XCTAssertEqual(originals.count, 2)
        panels.collapseAllPins()
        let status = CGPoint(x: 700, y: 740)
        var lookups = 0
        panels.statusItemAnchor = { lookups += 1; return status }
        panels.restoreAllPins()
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        XCTAssertEqual(lookups, reduced ? 0 : 1)
        let restoring = flights()
        if !reduced {
            XCTAssertEqual(restoring.count, 2)
            XCTAssertTrue(restoring.allSatisfy { $0.restoring && $0.targetsMenu && $0.destination == status })
        }
        let interrupted = CaptureWindowID.collect(restoring) { _ in true }
        panels.suspendForCapture()
        XCTAssertTrue(flights().isEmpty)
        XCTAssertTrue(try panels.hiddenPreviews().isSuperset(of: interrupted))
        XCTAssertTrue(originals.allSatisfy { $0.isVisible && $0.alphaValue == 1 && !$0.ignoresMouseEvents })
        XCTAssertEqual(originals.map(\.frame), frames)
        panels.finishCapture()
        XCTAssertTrue(panels.hasVisiblePins && !panels.hasCollapsedPins)
        panels.collapseAllPins()
        panels.closePins()
        XCTAssertTrue(flights().isEmpty)
        XCTAssertFalse(originals.contains(where: \.isVisible))
    }
}

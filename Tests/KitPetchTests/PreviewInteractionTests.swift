import AppKit
import SwiftUI
import XCTest
@testable import KitPetch

@MainActor
final class PreviewInteractionTests: XCTestCase {
    func testNativeDragDoesNotSwallowToolbarQRCodeCloseOrClick() async throws {
        _ = NSApplication.shared
        try XCTSkipUnless(NSScreen.screens.isEmpty, "只在离屏会话投递测试窗口事件。")
        var actions: [PreviewAction] = []
        var codes = 0, closed = 0, drags = 0
        let card = CaptureCard(image: DesignFixture.note(), copyStatus: .recorded, hovered: true,
                               canCompare: true, showCodes: { codes += 1 }, drag: { drags += 1; return nil },
                               action: { actions.append($0) }, dismiss: { closed += 1 })
        let host = NSHostingView(rootView: card)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: CapturePreviewLayout.size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        host.sizingOptions = []
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(160))
        func gesture(_ x: CGFloat, _ y: CGFloat, drag: Bool = false) async throws {
            let steps: [NSEvent.EventType] = drag ? [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
                : [.leftMouseDown, .leftMouseUp]
            for type in steps {
                let point = CGPoint(x: drag && type != .leftMouseDown ? x + 24 : x, y: y)
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point,
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(45))
        }
        try await gesture(85, 75, drag: true)
        XCTAssertEqual(drags, 1)
        XCTAssertEqual(actions, [])
        try await gesture(85, 75)
        try await gesture(24, 126)
        try await gesture(71, 28)
        try await gesture(105, 28)
        try await gesture(186, 126)
        XCTAssertEqual(actions, [.edit, .compare, .copy])
        XCTAssertEqual(codes, 1)
        XCTAssertEqual(closed, 1)
        XCTAssertEqual(drags, 1)
    }
}

import AppKit
import XCTest
@testable import KitPetch

/// Replace only the handoff to WindowServer. An uninitialized native session
/// would try to dispose a system drag that never ran in an offscreen test.
private final class SimulatedSession: PreviewDragSession {
    var animatesToStartingPositionsOnCancelOrFail = true
}

@MainActor
private final class SimulatedDropSurface: PreviewDragSurface.Surface {
    var sources: [PreviewDragSource] = []
    var items: [NSPasteboardItem] = []
    var sessions: [SimulatedSession] = []
    var refusesStart = false
    private var press: NSEvent?

    override func makeSession(with item: NSDraggingItem, press event: NSEvent,
                              source: PreviewDragSource) -> (any PreviewDragSession)? {
        XCTAssertEqual(event.type, .leftMouseDown)
        XCTAssertTrue(event === press, "The system needs the exact press that started this gesture")
        if refusesStart { return nil }
        let session = SimulatedSession()
        guard let payload = item.item as? NSPasteboardItem else {
            XCTFail("Missing drag payload")
            return nil
        }
        XCTAssertGreaterThan(item.draggingFrame.width, 0)
        XCTAssertGreaterThan(item.draggingFrame.height, 0)
        sources.append(source)
        items.append(payload)
        sessions.append(session)
        return session
    }

    func endSession(_ operation: NSDragOperation) throws {
        let source = try XCTUnwrap(sources.last)
        source.sessionEnded(operation)
        XCTAssertNil(source.attachment)
    }

    func gesture(click: Bool = false, deliverMouseUp: Bool = true) throws {
        func event(_ type: NSEvent.EventType, _ x: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: 42), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window?.windowNumber ?? 0, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1))
        }
        let currentPress = try event(.leftMouseDown, 20)
        press = currentPress
        func route(_ e: NSEvent) {
            if let window { window.sendEvent(e); return }
            switch e.type {
            case .leftMouseDown: mouseDown(with: e)
            case .leftMouseDragged: mouseDragged(with: e)
            case .leftMouseUp: mouseUp(with: e)
            default: XCTFail("Unexpected mouse event")
            }
        }
        route(currentPress)
        if !click {
            route(try event(.leftMouseDragged, 60))
            route(try event(.leftMouseDragged, 72))
        }
        if deliverMouseUp { route(try event(.leftMouseUp, click ? 20 : 72)) }
        if !click, let session = sessions.last { XCTAssertFalse(session.animatesToStartingPositionsOnCancelOrFail) }
        press = nil
    }
}

@MainActor
final class PreviewRepeatDragTests: XCTestCase, SilentRecordingFixtures, PreviewFixtures {
    private func surface(_ panels: ImagePanels, _ id: UUID, click: @escaping () -> Void = { XCTFail("Unintended click") })
        -> SimulatedDropSurface {
        let view = SimulatedDropSurface(.init(image: DesignFixture.note(), click: click, begin: {
            panels.beginDrag(for: id, newGesture: true)
        }))
        view.frame = CGRect(origin: .zero, size: CapturePreviewLayout.size)
        return view
    }

    private func add(_ panels: ImagePanels, _ shot: ShotReference) throws -> Data {
        let directory = try sandbox()
        let image = DesignFixture.note()
        let bytes = try XCTUnwrap(image.outputPNG())
        panels.preview(image, on: nil, outcome: .init(copyStatus: .disabled), seconds: 60,
                       reference: shot, record: nil, drag: { PreviewAttachment(png: bytes, base: directory) },
                       action: { _ in XCTFail("Unexpected preview action"); return false })
        return bytes
    }

    func testOffscreenPanelRoutesRepeatedDragsAndClickAfterRejection() async throws {
        _ = NSApplication.shared
        try XCTSkipUnless(NSScreen.screens.isEmpty, "只在离屏会话投递测试窗口事件。")
        let panels = ImagePanels(availableScreens: { [] })
        let shot = ShotReference(id: nil)
        _ = try add(panels, shot)
        var clicks = 0
        let view = surface(panels, shot.sessionID) { clicks += 1 }
        let panel = NSPanel(contentRect: view.frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close(); panels.closeAllPreviews() }
        panel.contentView = view
        panel.orderFrontRegardless()
        for index in 1...12 {
            try view.gesture(deliverMouseUp: false)
            XCTAssertEqual(view.sessions.count, index)
            try view.endSession(index.isMultiple(of: 4) ? .copy : [])
            await Task.yield()
        }
        XCTAssertEqual(clicks, 0)
        try view.gesture(click: true)
        XCTAssertEqual(clicks, 1)
        XCTAssertEqual(view.sessions.count, 12)
    }

    func testRefusedSessionStartDoesNotBlockTheNextPress() throws {
        let panels = ImagePanels(availableScreens: { [] })
        defer { panels.closeAllPreviews() }
        let shot = ShotReference(id: nil)
        _ = try add(panels, shot)
        let view = surface(panels, shot.sessionID)
        view.refusesStart = true
        try view.gesture(deliverMouseUp: false)
        XCTAssertTrue(view.sessions.isEmpty)
        view.refusesStart = false
        try view.gesture()
        XCTAssertEqual(view.sessions.count, 1)
        try view.endSession(.copy)
    }

    func testFirstDropRejectedThenImmediateRetryWithoutMouseUp() async throws {
        let panels = ImagePanels(availableScreens: { [] })
        defer { panels.closeAllPreviews() }
        let shot = ShotReference(id: nil)
        let bytes = try add(panels, shot)
        let view = surface(panels, shot.sessionID)
        var rejected: [URL] = []
        for i in 1...3 {
            try view.gesture(deliverMouseUp: false)
            XCTAssertEqual(view.sessions.count, i)
            let url = try XCTUnwrap(view.sources.last?.attachment?.url)
            try view.endSession([])
            // The system may still consult the file before the callback returns.
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.deletingLastPathComponent()
                .appendingPathComponent(".kitpetch-drop").path))
            rejected.append(url)
        }
        try view.gesture(deliverMouseUp: false)
        XCTAssertEqual(view.sessions.count, 4)
        let accepted = try XCTUnwrap(view.sources.last?.attachment?.url)
        try view.endSession(.copy)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while rejected.contains(where: { FileManager.default.fileExists(atPath: $0.path) }),
              ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        for url in rejected { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path)) }
        XCTAssertEqual(try Data(contentsOf: accepted), bytes)
    }

    func testSuccessThenRejectionThenRetryOnThisAndAnotherPreview() throws {
        let panels = ImagePanels(availableScreens: { [] })
        defer { panels.closeAllPreviews() }
        for _ in 0..<2 {
            let shot = ShotReference(id: nil)
            _ = try add(panels, shot)
            let view = surface(panels, shot.sessionID)
            for op in [NSDragOperation.copy, .copy, [], .copy, []] {
                try view.gesture(deliverMouseUp: false)
                try view.endSession(op)
            }
            XCTAssertEqual(view.sessions.count, 5)
        }
    }

    func testNewSurfaceCanTakeOverBeforePreviousOneIsDismantled() throws {
        let panels = ImagePanels(availableScreens: { [] })
        defer { panels.closeAllPreviews() }
        let shot = ShotReference(id: nil)
        _ = try add(panels, shot)
        let first = surface(panels, shot.sessionID)
        try first.gesture(deliverMouseUp: false)
        let next = surface(panels, shot.sessionID)
        try next.gesture(deliverMouseUp: false)
        XCTAssertEqual(next.sessions.count, 1)
        try first.endSession([])
        XCTAssertNotNil(next.sources.last?.attachment)
        try next.endSession(.copy)
    }

    func testFivePressesWithoutNativeEndAndOutOfOrderCallbacks() throws {
        let panels = ImagePanels(availableScreens: { [] })
        defer { panels.closeAllPreviews() }
        let shot = ShotReference(id: nil)
        let bytes = try add(panels, shot)
        var clicks = 0
        let view = surface(panels, shot.sessionID) { clicks += 1 }
        for i in 1...5 {
            try view.gesture()
            XCTAssertEqual(view.sources.count, i)
            XCTAssertEqual(clicks, 0)
            XCTAssertNil(panels.beginDrag(for: shot.sessionID))
        }
        XCTAssertEqual(Set(view.sources.map(ObjectIdentifier.init)).count, 5)
        // A receiver can still fetch the earlier files on a later run loop.
        let urls = try view.items.map { try XCTUnwrap($0.string(forType: .fileURL).flatMap(URL.init(string:))) }
        XCTAssertEqual(Set(urls).count, 5)
        for url in urls { XCTAssertEqual(try Data(contentsOf: url), bytes) }
        for old in view.sources.dropLast().reversed() {
            XCTAssertNil(old.attachment)
            old.finish([])
        }
        XCTAssertNil(panels.beginDrag(for: shot.sessionID), "Late callbacks must not unlock the current drag")
        let final = try XCTUnwrap(view.sources.last)
        final.finish([])
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(urls.last).path))
        try view.gesture(click: true)
        XCTAssertEqual(clicks, 1)
        try view.gesture()
        XCTAssertEqual(view.sources.count, 6)
        view.sources.last?.finish([])
    }

    func testReplacementDetachCaptureAndEditingDoNotLeaveBlockedCards() throws {
        let panels = ImagePanels(availableScreens: { [] })
        defer { panels.closeAllPreviews() }
        let shot = ShotReference(id: nil)
        _ = try add(panels, shot)
        let old = surface(panels, shot.sessionID)
        try old.gesture()
        PreviewDragSurface.dismantleNSView(old, coordinator: ())
        XCTAssertNil(old.sources.first?.attachment)
        let current = surface(panels, shot.sessionID)
        try current.gesture()
        XCTAssertEqual(current.sources.count, 1)
        panels.suspendForCapture()
        XCTAssertNil(current.sources.last?.attachment)
        XCTAssertNil(panels.beginDrag(for: shot.sessionID))
        panels.finishCapture()
        try current.gesture()
        XCTAssertTrue(panels.beginEditing(shot))
        XCTAssertNil(current.sources.last?.attachment)
        XCTAssertNil(panels.beginDrag(for: shot.sessionID))
        panels.endEditing(shot)
        try current.gesture()
        XCTAssertEqual(current.sources.count, 3)
        _ = try add(panels, shot)
        let next = surface(panels, shot.sessionID)
        try next.gesture()
        XCTAssertEqual(next.sources.count, 1)
        current.sources.last?.finish(.copy)
        XCTAssertNil(panels.beginDrag(for: shot.sessionID))
        next.sources.last?.finish([])
        try next.gesture()
        XCTAssertEqual(next.sources.count, 2)
        next.sources.last?.finish([])
    }

    func testMissedCallbackRecoveryWaitsForMouseRelease() async throws {
        let panels = ImagePanels(availableScreens: { [] })
        let shot = ShotReference(id: nil)
        _ = try add(panels, shot)
        defer { panels.closeAllPreviews() }
        let first = try XCTUnwrap(panels.beginDrag(for: shot.sessionID))
        var pressed = true
        first.recoverAfterMouseUp(interval: .milliseconds(12)) { pressed }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNotNil(first.attachment)
        pressed = false
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while first.attachment != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(first.attachment)
        let second = try XCTUnwrap(panels.beginDrag(for: shot.sessionID))
        second.finish([])
    }

    func testRepeatedDropAfterSuccessOrCancellationForStillsAndRecordings() async throws {
        let (app, board) = try owner(history: true)
        defer { app.panels.closeAllPreviews() }
        let image = DesignFixture.schedule()
        app.receive(image, on: nil, restriction: nil)
        let stillID = try XCTUnwrap(app.panels.previewIDs.first)
        var payloads = [(stillID, try XCTUnwrap(image.outputPNG()))]
        for format in [RecordingFormat.gif, .mov, .mp4] {
            let clip = try await (format == .mp4 ? mp4Fixture() : fixture(sandbox(), format: format))
            let file = try RecordingScratch(format: format, base: sandbox())
            try FileManager.default.copyItem(at: clip.url, to: file.url)
            let draft = app.presentRecording(file, on: nil, elapsed: 2, excluded: true)
            await draft.waitForPreparation()
            payloads.append((draft.reference.sessionID, try Data(contentsOf: file.url)))
        }
        let generation = board.changeCount
        for (id, data) in payloads {
            let view = surface(app.panels, id)
            for op: NSDragOperation in [[], [], .copy, [], .copy] {
                try view.gesture()
                let item = try XCTUnwrap(view.items.last)
                let url = try XCTUnwrap(item.string(forType: .fileURL).flatMap(URL.init(string:)))
                let source = try XCTUnwrap(view.sources.last)
                XCTAssertNotNil(source.attachment)
                XCTAssertEqual(try Data(contentsOf: url), data)
                try view.endSession(op)
                if op == .copy { XCTAssertEqual(try Data(contentsOf: url), data) }
            }
            XCTAssertEqual(view.sources.count, 5)
        }
        XCTAssertEqual(board.changeCount, generation)
        XCTAssertEqual(app.panels.previewIDs.count, 4)
    }
}

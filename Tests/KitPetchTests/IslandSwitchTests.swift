import AppKit
import SwiftUI
import XCTest
@testable import KitPetch

final class IslandSwitchTests: XCTestCase {
    // Deliver local events directly to the panel. No playback controller,
    // app delegate, pasteboard or system input injection is involved.
    @MainActor private func tap(_ state: ShelfState, trailing: CGFloat = 54, top: CGFloat = 18,
                                onCommand: @escaping (AppleMusicCommand) -> Void = { _ in XCTFail("Unexpected command") },
                                onOutput: @escaping () -> Void = { XCTFail("Unexpected output menu") },
                                interactive: Bool = true,
                                interceptPress: Bool = true) async throws -> [ShelfPage] {
        _ = NSApplication.shared
        try XCTSkipUnless(NSScreen.screens.isEmpty, "仅验证离屏窗口。")
        var requests: [ShelfPage] = []
        let view = TopShelfView(state: state, tray: state.tray,
                                show: { requests.append($0) },
                                command: onCommand,
                                copy: { _ in XCTFail("Page selection copied file names") },
                                chooseOutput: onOutput, interactive: interactive)
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        let panel = ShelfPanel(contentRect: NSRect(origin: .zero, size: state.size),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.contentView = host
        if state.page == .folded && interceptPress {
            panel.openIfFolded = {
                requests.append(state.preferredPage)
                return true
            }
        }
        panel.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        host.layoutSubtreeIfNeeded()
        let y = state.page == .folded ? host.bounds.midY : host.bounds.height - top
        let location = CGPoint(x: host.bounds.width - trailing, y: y)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            panel.sendEvent(event)
        }
        try await Task.sleep(for: .milliseconds(40))
        return requests
    }

    @MainActor func testTransportAndDeviceButtonsNeverChangeThePage() async throws {
        let state = ShelfState()
        state.geometry = ShelfGeometry(screen: CGRect(x: 0, y: 0, width: 1728, height: 1117),
                                       cutout: 226, inset: 38, menuHeight: 38)
        state.track = IslandSample.track
        state.page = .music
        let size = state.size
        XCTAssertEqual(size.width - 2 * ShelfGeometry.expandedShoulder, 380)
        XCTAssertEqual(size.height, 179)
        var commands = [AppleMusicCommand]()
        var outputRequests = 0
        for trailing: CGFloat in [358, 284, 210, 136, 62] {
            let pages = try await tap(state, trailing: trailing, top: 136,
                                      onCommand: { commands.append($0) }, onOutput: { outputRequests += 1 })
            XCTAssertTrue(pages.isEmpty)
        }
        XCTAssertEqual(commands, [.previous, .playPause, .next])
        XCTAssertEqual(outputRequests, 1)
    }

    @MainActor func testHeaderChangesPagesWithoutSendingTransportCommands() async throws {
        let state = ShelfState()
        state.track = .init(title: "Example", artist: "Test", isPlaying: true)
        for notch in [false, true] {
            state.geometry = ShelfGeometry(screen: CGRect(x: 0, y: 0, width: 1440, height: 900),
                                           cutout: notch ? 180 : 0, inset: notch ? 32 : 0)
            state.page = .music
            let openTray = try await tap(state)
            XCTAssertEqual(openTray, [.files])
            state.page = .files
            let openMusic = try await tap(state)
            XCTAssertEqual(openMusic, [.music])
        }
    }

    @MainActor func testFoldedEdgesOpenTheSameLastPageExactlyOnceWithMusicAndFiles() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: file, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: file) }
        let state = ShelfState()
        state.track = .init(title: "Example", artist: "Test", isPlaying: true)
        XCTAssertTrue(state.tray.add([file]))
        for page in [ShelfPage.files, .music] {
            state.remember(page)
            let left = try await tap(state, trailing: state.size.width - 16)
            let right = try await tap(state, trailing: 16)
            XCTAssertEqual(left, [page])
            XCTAssertEqual(right, [page])
        }
        XCTAssertEqual(state.tray.files, [file])
    }

    @MainActor func testSwiftUIRestoresLastPageEvenWithoutThePanelPressHandler() async throws {
        let state = ShelfState()
        for notch in [false, true] {
            state.geometry = ShelfGeometry(screen: CGRect(x: 0, y: 0, width: 1512, height: 982),
                                           cutout: notch ? 180 : 0, inset: notch ? 32 : 0)
            let cases: [(AppleMusicTrack?, ShelfPage)] = [(nil, .music), (IslandSample.track, .files)]
            for (track, page) in cases {
                state.track = track
                state.remember(page)
                let mid = state.size.width / 2
                let left = try await tap(state, trailing: mid + 2, interceptPress: false)
                let right = try await tap(state, trailing: mid - 2, interceptPress: false)
                XCTAssertEqual(left, [page])
                XCTAssertEqual(right, [page])
            }
        }
        state.remember(.music)
        state.musicEnabled = false
        let fallback = try await tap(state, trailing: state.size.width - 12, interceptPress: false)
        XCTAssertEqual(fallback, [.files])
    }

    @MainActor func testRestoredPageRespectsTogglesRegardlessOfActivity() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: file, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: file) }
        for last in [ShelfPage.music, .files] {
            let state = ShelfState()
            state.remember(last)
            let settings: [(Bool, Bool, ShelfPage)] = [
                (true, true, last), (true, false, .files), (false, true, .music), (false, false, .folded)
            ]
            for hasFiles in [false, true] {
                if hasFiles { XCTAssertTrue(state.tray.add([file])) }
                for playing in [nil, false, true] as [Bool?] {
                    state.track = playing.map { AppleMusicTrack(title: "Example", artist: "Test", isPlaying: $0) }
                    for (files, music, expected) in settings {
                        state.filesEnabled = files
                        state.musicEnabled = music
                        XCTAssertEqual(state.preferredPage, expected)
                        if files {
                            state.dropping = true
                            XCTAssertEqual(state.preferredPage, .files)
                            state.dropping = false
                            XCTAssertEqual(state.preferredPage, expected)
                        }
                    }
                }
            }
        }
    }

    @MainActor func testRememberedPageSurvivesRelaunchAndOnlyACompletedDropChangesIt() throws {
        let suite = "IslandSwitchTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let initial = ShelfState(defaults: defaults)
        XCTAssertEqual(initial.preferredPage, .music)
        initial.remember(.files)
        let restored = ShelfState(defaults: defaults)
        XCTAssertEqual(restored.preferredPage, .files)
        restored.filesEnabled = false
        XCTAssertEqual(restored.preferredPage, .music)
        restored.filesEnabled = true
        XCTAssertEqual(restored.preferredPage, .files)
        restored.remember(.music)
        restored.dropping = true
        XCTAssertEqual(restored.preferredPage, .files)
        restored.dropping = false
        XCTAssertEqual(ShelfState(defaults: defaults).preferredPage, .music)

        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: file, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: file) }
        restored.dropping = true
        XCTAssertTrue(restored.tray.add([file]))
        restored.remember(.files)
        restored.dropping = false
        let reopened = ShelfState(defaults: defaults)
        XCTAssertEqual(reopened.preferredPage, .files)
        XCTAssertTrue(reopened.tray.files.isEmpty)
    }

    @MainActor func testFoldedPressKeepsTheSameDestinationAcrossMidpointEvenWhileClosing() throws {
        _ = NSApplication.shared
        let state = ShelfState()
        let panel = ShelfPanel(contentRect: NSRect(origin: .zero, size: state.size),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        var requests: [ShelfPage] = []
        state.remember(.files)
        panel.openIfFolded = {
            guard state.page == .folded else { return false }
            state.page = state.preferredPage
            requests.append(state.page)
            return true
        }
        for cutout: CGFloat in [0, 180] {
            let geometry = ShelfGeometry(screen: CGRect(x: -1512, y: 100, width: 1512, height: 982),
                                         cutout: cutout, inset: cutout > 0 ? 32 : 0)
            state.geometry = geometry
            let idle = state.target(.folded)
            let closing = ShelfMotion(from: state.target(.files), to: idle, geometry: geometry)
            for pose in [idle, state.target(.folded, hovering: true), closing.sample(0.08)] {
                state.presentation = pose
                panel.setFrame(geometry.frame(pose.size), display: false)
                let mid = panel.frame.width / 2
                for delta: CGFloat in [-1, 0, 1] {
                    requests.removeAll()
                    state.page = .folded
                    // The drag and release must never reach the newly opened page.
                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseDragged, .leftMouseUp] {
                        let x = type == .leftMouseDown ? mid + delta : mid - delta
                        let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: 1),
                            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                            windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                        panel.sendEvent(event)
                    }
                    XCTAssertEqual(requests, [.files])
                }
            }
        }
        XCTAssertFalse(panel.isVisible)
    }

    @MainActor func testDisabledPagesAreNotReachableFromSwitchLocation() async throws {
        let state = ShelfState()
        state.filesEnabled = false
        state.page = .music
        let musicOnly = try await tap(state)
        // A full-width track header may still request an explicit sync.
        XCTAssertTrue(musicOnly.isEmpty || musicOnly == [.music])
        state.filesEnabled = true
        state.musicEnabled = false
        state.page = .files
        let filesOnly = try await tap(state)
        XCTAssertTrue(filesOnly.isEmpty)
    }

    @MainActor func testSwitchDoesNotRequestMusicSyncAndCoverStillDoes() async throws {
        let state = ShelfState()
        state.page = .music
        let switchPage = try await tap(state)
        XCTAssertEqual(switchPage, [.files])
        let cover = try await tap(state, trailing: state.size.width - 66, top: 46)
        XCTAssertEqual(cover, [.music])
    }

    @MainActor func testFileDropKeepsTheTrayInFront() async throws {
        let state = ShelfState()
        state.page = .files
        state.dropping = true
        let duringDrop = try await tap(state)
        XCTAssertTrue(duringDrop.isEmpty)
    }

    @MainActor func testSettingsIllustrationDoesNotAcceptSwitchClicks() async throws {
        let state = ShelfState()
        state.page = .music
        let preview = try await tap(state, interactive: false)
        XCTAssertTrue(preview.isEmpty)
    }
}

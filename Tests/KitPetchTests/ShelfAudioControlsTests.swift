import Combine
import CoreAudio
import XCTest
@testable import KitPetch

private struct MockOutputRouting: ShelfOutputRouting {
    var snapshot: [ShelfAudioOutput] = []
    var selectDevice: @Sendable (ShelfAudioOutput) -> Bool = { _ in
        XCTFail("Unexpected output change")
        return false
    }
    func outputs() -> [ShelfAudioOutput] { snapshot }
    func select(_ device: ShelfAudioOutput) -> Bool { selectDevice(device) }
    func observe(_ changed: @escaping @MainActor @Sendable () -> Void) -> AnyCancellable { AnyCancellable {} }
}

final class ShelfAudioControlsTests: XCTestCase {
    private let music = OutputApp(pid: 42, bundleID: "com.apple.Music", name: "音乐")
    private let browser = OutputApp(pid: 43, bundleID: "com.apple.Safari", name: "Safari")
    private let track = AppleMusicTrack(title: "A", artist: "B", isPlaying: true)

    @MainActor private func waitUntil(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while !predicate() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for simulated controls", file: file, line: line)
                return
            }
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    func testShuffleRequiresMatchingControllableMusicProcess() {
        XCTAssertEqual(PlaybackItem.music(track, app: music).shufflePID, music.pid)
        XCTAssertEqual(PlaybackItem(track: track, app: music, route: .system(music)).shufflePID, music.pid)
        XCTAssertNil(PlaybackItem(track: track, app: music, route: .system(browser)).shufflePID)
        XCTAssertNil(PlaybackItem(track: track, app: browser, route: .system(browser)).shufflePID)
        XCTAssertNil(PlaybackItem(track: track, app: music, route: .unavailable).shufflePID)
        XCTAssertNil(PlaybackItem(track: track, app: music, route: .appleMusic, allowsSkip: false).shufflePID)
        XCTAssertNil(PlaybackItem.music(nil, app: music).shufflePID)
    }

    @MainActor func testShuffleReadsFirstAndCoalescesRapidClicks() async {
        var requests: [Bool?] = []
        var current = false
        let controls = ShelfAudioControls(devices: MockOutputRouting(), confirmationDelays: [.zero]) { pid, setting in
            XCTAssertEqual(pid, self.music.pid)
            requests.append(setting)
            if let setting { current = setting; return nil }
            return current
        }
        let item = PlaybackItem.music(track, app: music)
        controls.update(item)
        await waitUntil { controls.shuffleEnabled == false }
        controls.toggleShuffle()
        controls.toggleShuffle()
        controls.update(item)
        await waitUntil { !controls.shuffleBusy }
        XCTAssertEqual(requests, [nil, true, nil])
        XCTAssertEqual(controls.shuffleEnabled, true)
        controls.update(nil)
        XCTAssertNil(controls.shuffleEnabled)
    }

    @MainActor func testShuffleWaitsForDelayedChangesInBothDirections() async {
        for initial in [true, false] {
            var calls: [Bool?] = []
            let controls = ShelfAudioControls(devices: MockOutputRouting(),
                                              confirmationDelays: [.zero, .zero, .zero, .zero]) { _, setting in
                calls.append(setting)
                if setting != nil { return nil }
                if calls.count == 4 { throw MusicEvents.Issue.failed }
                return calls.count < 5 ? initial : !initial
            }
            controls.onError = { XCTFail($0) }
            controls.update(.music(track, app: music))
            await waitUntil { controls.shuffleEnabled == initial }
            controls.toggleShuffle()
            await waitUntil { !controls.shuffleBusy }
            XCTAssertEqual(controls.shuffleEnabled, !initial)
            XCTAssertEqual(calls, [nil, !initial, nil, nil, nil])
        }
    }

    @MainActor func testLostShuffleWriteReplyDoesNotResendOrReportConfirmedSuccessAsFailure() async {
        var calls: [Bool?] = []
        let controls = ShelfAudioControls(devices: MockOutputRouting(), confirmationDelays: [.zero, .zero]) { _, setting in
            calls.append(setting)
            if setting != nil { throw MusicEvents.Issue.failed }
            return calls.count >= 4
        }
        controls.onError = { XCTFail($0) }
        controls.update(.music(track, app: music))
        await waitUntil { controls.shuffleEnabled == false }
        controls.toggleShuffle()
        await waitUntil { !controls.shuffleBusy }
        XCTAssertEqual(calls, [nil, true, nil, nil])
        XCTAssertEqual(controls.shuffleEnabled, true)
    }

    @MainActor func testShuffleDistinguishesUnverifiedReadsFromFailedWriteAndDeniedAccess() async {
        enum Situation { case noReply, unchanged, failedWrite, denied }
        for situation in [Situation.noReply, .unchanged, .failedWrite, .denied] {
            var calls: [Bool?] = []
            var errors = [String]()
            let controls = ShelfAudioControls(devices: MockOutputRouting(), confirmationDelays: [.zero, .zero]) { _, setting in
                calls.append(setting)
                if setting != nil {
                    if situation == .denied { throw MusicEvents.Issue.permission }
                    if situation == .failedWrite { throw MusicEvents.Issue.failed }
                    return nil
                }
                if calls.count > 1 && situation == .noReply { throw MusicEvents.Issue.failed }
                return true
            }
            controls.onError = { errors.append($0) }
            controls.update(.music(track, app: music))
            await waitUntil { controls.shuffleEnabled == true }
            controls.toggleShuffle()
            await waitUntil { !controls.shuffleBusy }
            XCTAssertEqual(errors.count, 1)
            let message = errors.first ?? ""
            XCTAssertFalse(message.contains("播放队列"))
            switch situation {
            case .denied:
                XCTAssertTrue(message.contains("自动化"))
                XCTAssertEqual(calls, [nil, false])
                XCTAssertNil(controls.shuffleEnabled)
            case .failedWrite:
                XCTAssertTrue(message.contains("未能应用"))
                XCTAssertEqual(calls, [nil, false, nil, nil])
                XCTAssertEqual(controls.shuffleEnabled, true)
            case .noReply, .unchanged:
                XCTAssertTrue(message.contains("无法确认"))
                XCTAssertEqual(calls, [nil, false, nil, nil])
                XCTAssertEqual(controls.shuffleEnabled, situation == .noReply ? nil : true)
            }
        }
    }

    @MainActor func testOldConfirmationCannotUpdateReopenedCardForTheSamePlayer() async {
        var held: CheckedContinuation<Bool?, Error>?
        var calls: [Bool?] = []
        var released = false
        let controls = ShelfAudioControls(devices: MockOutputRouting(), confirmationDelays: [.zero, .zero]) { _, setting in
            calls.append(setting)
            if setting != nil { return nil }
            if calls.count == 3 {
                defer { released = true }
                return try await withCheckedThrowingContinuation { held = $0 }
            }
            return false
        }
        controls.onError = { XCTFail($0) }
        let item = PlaybackItem.music(track, app: music)
        controls.update(item)
        await waitUntil { controls.shuffleEnabled == false }
        controls.toggleShuffle()
        await waitUntil { held != nil }
        controls.update(nil)
        controls.update(item)
        await waitUntil { controls.shuffleEnabled == false }
        held?.resume(returning: true)
        await waitUntil { released }
        XCTAssertEqual(calls, [nil, true, nil, nil])
        XCTAssertEqual(controls.shuffleEnabled, false)
        XCTAssertFalse(controls.shuffleBusy)
    }

    @MainActor func testChangingPlayerDiscardsOldShuffleReadAndDeniedAccessStaysDisabled() async {
        var held: CheckedContinuation<Bool?, Error>?
        var attempts = 0
        let controls = ShelfAudioControls(devices: MockOutputRouting()) { _, _ in
            attempts += 1
            if attempts > 1 { throw MusicEvents.Issue.permission }
            return try await withCheckedThrowingContinuation { held = $0 }
        }
        controls.onError = { _ in XCTFail("Passive queries must stay silent") }
        controls.update(.music(track, app: music))
        await waitUntil { held != nil }
        controls.update(.init(track: track, app: browser, route: .system(browser)))
        held?.resume(returning: true)
        controls.update(.music(track, app: music))
        await waitUntil { attempts == 2 }
        XCTAssertNil(controls.shuffleEnabled)
        controls.toggleShuffle()
        XCTAssertFalse(controls.shuffleBusy)
        controls.update(nil)
    }

    @MainActor func testIdleCardShowsActiveDeviceAndOnlyWritesAnExplicitCurrentChoice() async {
        let screen = ShelfAudioOutput(id: 102, uid: "screen", name: "Monitor",
                                      transport: kAudioDeviceTransportTypeDisplayPort, isDefault: false)
        let buds = ShelfAudioOutput(id: 103, uid: "buds", name: "AirPods Pro",
                                    transport: kAudioDeviceTransportTypeBluetooth, isDefault: true)
        let stale = ShelfAudioOutput(id: screen.id, uid: "earlier", name: "Monitor",
                                     transport: screen.transport, isDefault: false)
        var error: String?
        let devices = MockOutputRouting(snapshot: [screen, buds]) { output in
            XCTAssertEqual(output, screen)
            return false
        }
        let controls = ShelfAudioControls(devices: devices) { _, _ in XCTFail("Unexpected query"); return false }
        controls.onError = { error = $0 }
        controls.update(.idle)
        controls.refreshOutputs()
        XCTAssertEqual(controls.outputs, [screen, buds])
        XCTAssertEqual(controls.outputSymbol, "airpodspro")
        XCTAssertEqual(screen.symbol, "display")
        controls.select(stale)
        controls.select(screen)
        await waitUntil { error != nil }
        XCTAssertEqual(controls.outputSymbol, "airpodspro")
        controls.update(nil)
    }
}

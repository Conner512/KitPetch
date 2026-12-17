import AppKit
import Combine
import XCTest
@testable import KitPetch

@MainActor private final class SimulatedSystem: NowPlayingService {
    var events: [@MainActor (SystemSession?) -> Void] = []
    var stops = 0
    var syncs = 0
    var target: OutputApp?
    var commands: [AppleMusicCommand] = []
    var accepted = true
    func start(_ receive: @escaping @MainActor (SystemSession?) -> Void) { events.append(receive) }
    func refresh() { syncs += 1 }
    func stop() { stops += 1 }
    func send(_ command: AppleMusicCommand, to target: OutputApp, completion: @escaping @MainActor (Bool) -> Void) {
        commands.append(command)
        self.target = target
        completion(accepted)
    }
}

@MainActor private final class SimulatedSpotify: SpotifyPlaybackSource {
    var events: [@MainActor (OutputApp, AppleMusicTrack?) -> Void] = []
    var stops = 0
    func start(_ receive: @escaping @MainActor (OutputApp, AppleMusicTrack?) -> Void) { events.append(receive) }
    func stop() { stops += 1 }
}

@MainActor private final class SimulatedMusicApp: AppleMusicSource {
    var pid: pid_t? = 303
    var requests: [(AppleMusicCommand?, Bool)] = []
    var snapshot: AppleMusicTrack?
    var receive: (@MainActor (AppleMusicUpdate) -> Void)?
    func observe(_ receive: @escaping @MainActor (AppleMusicUpdate) -> Void) -> AnyCancellable {
        self.receive = receive
        return AnyCancellable { [weak self] in self?.receive = nil }
    }
    func artwork(pid: pid_t, for track: AppleMusicTrack, preferCurrent: Bool,
                 excluding: [MusicArtwork.Fingerprint]) async throws -> Data? { nil }
    func embeddedArtwork(pid: pid_t, for track: AppleMusicTrack) async throws -> Data? { nil }
    func request(pid: pid_t, command: AppleMusicCommand?, prompt: Bool) async throws -> AppleMusicTrack? {
        requests.append((command, prompt))
        return snapshot
    }
}

final class SystemPlaybackTests: XCTestCase {
    private let browser = OutputApp(pid: 101, bundleID: "test.browser", name: "Browser")
    private let spotify = OutputApp(pid: 202, bundleID: "com.spotify.client", name: "Spotify")
    private let apple = OutputApp(pid: 303, bundleID: "com.apple.Music", name: "Apple Music")
    private let mirror = OutputApp(pid: 407, bundleID: "com.apple.ScreenContinuity", name: "iPhone 镜像")
    private let song = AppleMusicTrack(title: "Example", artist: "Artist", isPlaying: true, artwork: Data([1]))
    private let episode = AppleMusicTrack(title: "Episode", artist: "Podcast", isPlaying: false, duration: 130, position: 34)

    @MainActor func testGrantEnrichesTheCurrentSystemSongWithoutTakingOverAnotherApp() async {
        let system = SimulatedSystem(), local = SimulatedMusicApp()
        let output = AudioOutputMonitor(subscribe: { _ in {} })
        let player = ShelfPlayback(music: AppleMusicController(source: local), system: system,
                                   outputs: output, spotify: SimulatedSpotify())
        player.start(.system)
        defer { player.stop() }
        let bare = AppleMusicTrack(title: song.title, artist: song.artist, isPlaying: true)
        system.events[0](.init(app: apple, isPlaying: true, track: bare))
        XCTAssertNil(player.item.track?.artwork)
        local.snapshot = song
        let syncs = system.syncs
        player.refreshAfterMusicAuthorization()
        let deadline = ContinuousClock.now + .seconds(1)
        while player.item.track?.artwork == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertEqual(player.item.track?.artwork, song.artwork)
        XCTAssertGreaterThan(system.syncs, syncs)
        system.events[0](.init(app: browser, isPlaying: false, track: episode))
        player.refreshAfterMusicAuthorization()
        await Task.yield()
        XCTAssertEqual(player.item.track, episode)
        XCTAssertTrue(system.commands.isEmpty)
        XCTAssertTrue(local.requests.allSatisfy { $0.0 == nil && !$0.1 })
    }

    @MainActor func testMirroringCannotCreateAPlayerOrDisplacePlayback() {
        let system = SimulatedSystem(), local = SimulatedMusicApp(), secondary = SimulatedSpotify()
        var change: AudioOutputMonitor.Receiver?
        let output = AudioOutputMonitor(subscribe: { receive in change = receive; return {} })
        let player = ShelfPlayback(music: AppleMusicController(source: local), system: system,
                                   outputs: output, spotify: secondary)
        defer { player.stop() }
        player.start(.system)
        let initialSyncs = system.syncs
        change?([mirror])
        XCTAssertEqual(system.syncs, initialSyncs + 1)
        XCTAssertNil(player.item.track, "Mirroring alone must leave the island idle")
        player.send(.playPause)
        XCTAssertTrue(system.commands.isEmpty)
        local.receive?(.changed(song))
        change?([mirror, browser])
        XCTAssertEqual(player.item.track, song)
        XCTAssertEqual(player.item.route, .appleMusic)
        local.receive?(.changed(episode))
        change?([mirror])
        XCTAssertEqual(player.item.track, episode)
        local.receive?(.changed(nil))
        XCTAssertEqual(player.item, .idle)
        secondary.events[0](spotify, song)
        change?([mirror])
        XCTAssertEqual(player.item.app, spotify)
        secondary.events[0](spotify, nil)
        XCTAssertEqual(player.item, .idle)
    }

    func testMirroringWithoutMediaDetailsIsNotAPlayer() {
        let empty = SystemMediaInfo(nil)
        XCTAssertNil(empty.session(app: mirror, playing: true, canControl: true))
        let helper = OutputApp(pid: 408, bundleID: "com.apple.ScreenContinuity.helper", name: "iPhone Mirroring")
        XCTAssertNil(empty.session(app: helper, playing: true, canControl: true))
        for title in [mirror.name, " iPHONE Mirroring ", "iPhone鏡像輸出", "iPhone镜像", mirror.bundleID] {
            let generic = SystemMediaInfo(["kMRMediaRemoteNowPlayingInfoTitle": title])
            XCTAssertNil(generic.session(app: mirror, playing: true, canControl: true))
            XCTAssertNil(generic.session(app: mirror, playing: false, canControl: true))
        }
        let localized = SystemMediaInfo(["kMRMediaRemoteNowPlayingInfoTitle": mirror.name,
                                         "kMRMediaRemoteNowPlayingInfoPlaybackRate": 1])
        XCTAssertNil(localized.session(app: helper, playing: nil, canControl: true))
        XCTAssertEqual(localized.session(app: browser, playing: true, canControl: true)?.track?.title, mirror.name)
        let media = SystemMediaInfo(["kMRMediaRemoteNowPlayingInfoTitle": "Episode"])
        XCTAssertEqual(media.session(app: mirror, playing: true, canControl: false)?.track?.title, "Episode")
        XCTAssertEqual(empty.session(app: browser, playing: true, canControl: true)?.app, browser)
    }

    func testSystemChoiceOverridesActiveOutputAndAppleEvenWhenPaused() {
        var state = PlaybackSelection()
        state.updateMusic(song, pid: apple.pid)
        state.updateOutputs([apple, spotify])
        state.updateSystem(.init(app: browser, isPlaying: false, track: episode))
        let item = state.resolve(.system)
        XCTAssertEqual(item.track, episode)
        XCTAssertEqual(item.route, .system(browser))
        XCTAssertEqual(item.sourceName, "Browser")
        XCTAssertFalse(item.track?.isPlaying ?? true)
        XCTAssertEqual(state.resolve(.appleMusic).track, song)
        XCTAssertEqual(state.resolve(.appleMusic).route, .appleMusic)
    }

    func testSystemMetadataNeverBorrowsSameTitleImageFromAnotherAppOrPID() {
        var state = PlaybackSelection()
        state.updateMusic(song, pid: apple.pid)
        let withoutImage = AppleMusicTrack(title: song.title, artist: song.artist, isPlaying: true)
        for other in [browser, OutputApp(pid: 404, bundleID: apple.bundleID, name: apple.name)] {
            state.updateSystem(.init(app: other, isPlaying: true, track: withoutImage))
            XCTAssertNil(state.resolve(.system).track?.artwork)
        }
        state.updateSystem(.init(app: apple, isPlaying: true, track: withoutImage))
        XCTAssertEqual(state.resolve(.system).track?.artwork, song.artwork)
        state.updateSystem(.init(app: apple, isPlaying: false, track: episode))
        XCTAssertNil(state.resolve(.system).track?.artwork)
    }

    func testAudioOutputAloneCannotCreateAPlayerOrUnpauseMusic() {
        var state = PlaybackSelection()
        state.updateOutputs([browser])
        XCTAssertEqual(state.resolve(.system), .idle)
        state.updateMusic(song, pid: apple.pid)
        state.updateMusic(episode, pid: apple.pid)
        state.updateOutputs([browser, mirror])
        XCTAssertEqual(state.resolve(.system).track, episode)
        state.updateOutputs([])
        XCTAssertEqual(state.resolve(.system).track, episode)
        state.updateMusic(nil, pid: nil)
        XCTAssertEqual(state.resolve(.system), .idle)
    }

    @MainActor func testSessionSwitchClearsCoverImmediatelyAndDoesNotReusePausedMetadata() {
        var state = PlaybackSelection()
        let shelf = ShelfState()
        state.updateSystem(.init(app: apple, isPlaying: true, track: IslandSample.track))
        shelf.display(state.resolve(.system))
        XCTAssertNotNil(shelf.cover)
        let other = OutputApp(pid: -1, bundleID: "test.noOwner", name: "Video")
        state.updateSystem(.init(app: other, isPlaying: true, track: nil))
        shelf.display(state.resolve(.system))
        XCTAssertNil(shelf.cover)
        XCTAssertNil(shelf.track?.position)
        XCTAssertEqual(shelf.track?.title, other.name)
        state.updateMusic(episode, pid: apple.pid)
        state.updateSystem(.init(app: apple, isPlaying: true, track: nil))
        XCTAssertEqual(state.resolve(.system).track?.title, "Apple Music")
        XCTAssertFalse(state.resolve(.system).hasMetadata)
    }

    func testSeveralUnattributedOutputsDoNotPickAnArbitraryPlayer() {
        var state = PlaybackSelection()
        state.updateOutputs([browser, spotify])
        XCTAssertEqual(state.resolve(.system), .idle)
        state.updateSpotify(song, app: spotify)
        XCTAssertEqual(state.resolve(.system).app, spotify)
        state.updateSpotify(nil, app: spotify)
        state.updateOutputs([browser])
        XCTAssertEqual(state.resolve(.system), .idle)
    }

    func testOnlyConfirmedPlayersParticipateInAudioTieBreak() {
        var state = PlaybackSelection()
        state.updateMusic(song, pid: apple.pid)
        state.updateSpotify(song, app: spotify)
        let localized = OutputApp(pid: apple.pid, bundleID: apple.bundleID, name: "音乐")
        state.updateOutputs([localized, mirror])
        XCTAssertEqual(state.resolve(.system).app, apple)
        state.updateOutputs([mirror])
        XCTAssertEqual(state.resolve(.system).app, spotify)
        state.updateSystem(.init(app: browser, isPlaying: false, track: episode))
        state.updateOutputs([mirror, localized, spotify])
        XCTAssertEqual(state.resolve(.system).track, episode)
        XCTAssertEqual(state.resolve(.appleMusic).track, song)
    }

    func testSpotifyPauseThenMusicStartsAndOldSpotifyProcessQuits() {
        var state = PlaybackSelection()
        state.updateSpotify(song, app: spotify)
        state.updateSpotify(episode, app: spotify)
        XCTAssertEqual(state.resolve(.system).track, episode)
        state.updateMusic(song, pid: apple.pid)
        XCTAssertEqual(state.resolve(.system).track, song)
        let new = OutputApp(pid: 501, bundleID: spotify.bundleID, name: spotify.name)
        state.updateSpotify(song, app: new)
        state.updateSpotify(nil, app: spotify)
        XCTAssertEqual(state.resolve(.system).app, new)
        state.updateSpotify(nil, app: new)
        XCTAssertEqual(state.resolve(.system).app, apple)
    }

    @MainActor func testMediaFieldsProgressArtworkAndDisabledSkip() throws {
        let now = Date(timeIntervalSince1970: 100)
        let picture = try XCTUnwrap(IslandSample.thumbnail)
        let info = SystemMediaInfo([
            "kMRMediaRemoteNowPlayingInfoTitle": " Episode ",
            "kMRMediaRemoteNowPlayingInfoArtist": "Podcast",
            "kMRMediaRemoteNowPlayingInfoElapsedTime": 4.0,
            "kMRMediaRemoteNowPlayingInfoPlaybackRate": 1.5,
            "kMRMediaRemoteNowPlayingInfoDuration": 80.0,
            "kMRMediaRemoteNowPlayingInfoTimestamp": now.addingTimeInterval(-2),
            "kMRMediaRemoteNowPlayingInfoArtworkData": picture,
            "kMRMediaRemoteNowPlayingInfoProhibitsSkip": true
        ])
        let media = try XCTUnwrap(info.session(app: browser, playing: nil, canControl: true, now: now))
        XCTAssertEqual(media.track?.title, episode.title)
        XCTAssertEqual(media.track?.position(at: now), 7)
        XCTAssertEqual(media.track?.position(at: now.addingTimeInterval(2)), 10)
        XCTAssertEqual(media.track?.position(at: .distantFuture), 80)
        XCTAssertFalse(media.allowsSkip)
        XCTAssertNotNil(media.track?.artwork)
        let paused = info.session(app: browser, playing: false, canControl: true, now: now)
        XCTAssertEqual(paused?.track?.position(at: .distantFuture), 4)
        XCTAssertFalse(paused?.track?.isPlaying ?? true)
    }

    func testNoMetadataOrInvalidValuesNeverCreateAnInventedTrack() {
        XCTAssertNil(SystemMediaInfo(nil).session(app: browser, playing: nil, canControl: false))
        let partial = SystemMediaInfo(["kMRMediaRemoteNowPlayingInfoTitle": "   ",
                                     "kMRMediaRemoteNowPlayingInfoPlaybackRate": 0])
        XCTAssertNil(partial.session(app: browser, playing: nil, canControl: true))
        XCTAssertNil(partial.session(app: browser, playing: true, canControl: true)?.track)
        let info = SystemMediaInfo(["kMRMediaRemoteNowPlayingInfoTitle": "Talk",
                                    "kMRMediaRemoteNowPlayingInfoDuration": Double.nan,
                                    "kMRMediaRemoteNowPlayingInfoElapsedTime": -2,
                                    "kMRMediaRemoteNowPlayingInfoArtworkData": Data([2])])
        let item = info.session(app: browser, playing: true, canControl: false)
        XCTAssertNil(item?.track?.duration)
        XCTAssertNil(item?.track?.position)
        XCTAssertNil(item?.track?.artwork)
    }

    @MainActor func testSourceSwitchCancelsOldSubscribersAndNeverReplaysCommands() async {
        let system = SimulatedSystem(), local = SimulatedMusicApp(), secondary = SimulatedSpotify()
        var callbacks: [AudioOutputMonitor.Receiver] = []
        var stopped = 0
        let output = AudioOutputMonitor(subscribe: { cb in callbacks.append(cb); return { stopped += 1 } })
        let player = ShelfPlayback(music: AppleMusicController(source: local), system: system, outputs: output, spotify: secondary)
        var errors = 0
        player.onError = { _ in errors += 1 }
        player.start(.appleMusic)
        XCTAssertTrue(system.events.isEmpty && callbacks.isEmpty && secondary.events.isEmpty)
        local.receive?(.changed(song))
        XCTAssertEqual(player.item.track, song)
        player.start(.system)
        player.start(.system)
        XCTAssertEqual(system.events.count, 1)
        system.events[0](.init(app: browser, isPlaying: false, track: episode, allowsSkip: false))
        local.receive?(.changed(song))
        player.refresh(userInitiated: true)
        player.send(.next)
        XCTAssertTrue(system.commands.isEmpty)
        system.accepted = false
        player.send(.playPause)
        XCTAssertEqual(errors, 1)
        XCTAssertEqual(system.commands, [.playPause])
        XCTAssertEqual(system.target, browser)
        XCTAssertEqual(player.item.track, episode)
        player.start(.appleMusic)
        XCTAssertEqual(stopped, 1)
        XCTAssertEqual(secondary.stops, 1)
        XCTAssertEqual(system.stops, 1)
        local.receive?(.changed(song))
        callbacks[0]([browser])
        system.events[0](.init(app: browser, isPlaying: false, track: episode))
        secondary.events[0](spotify, episode)
        XCTAssertEqual(player.item.track, song)
        player.stop()
        XCTAssertEqual(player.item, .idle)
        player.send(.playPause)
        await Task.yield()
        XCTAssertTrue(local.requests.allSatisfy { $0.0 == nil && !$0.1 })
        XCTAssertEqual(system.commands, [.playPause])
    }
}

import AppKit
import Combine

/// Display data and command ownership change in a single publication.
struct PlaybackItem: Equatable {
    enum Route: Equatable { case appleMusic, system(OutputApp), unavailable }
    let track: AppleMusicTrack?
    let app: OutputApp?
    let route: Route
    var allowsSkip = true
    var hasMetadata = true

    static let idle = PlaybackItem(track: nil, app: nil, route: .unavailable)
    static func music(_ track: AppleMusicTrack?, app: OutputApp? = nil) -> Self {
        .init(track: track, app: app, route: .appleMusic)
    }

    var sourceName: String {
        if let app { return app.name }
        return route == .appleMusic ? "Apple Music" : "系统播放"
    }
}

/// The system-selected session wins even when it is paused. Output I/O
/// can break a tie between confirmed players, never create a player.
struct PlaybackSelection {
    private(set) var music: SystemSession?
    private(set) var spotify: SystemSession?
    private(set) var system: SystemSession?
    private(set) var outputs: [OutputApp] = []
    private var lastPlayer: OutputApp?

    mutating func updateMusic(_ track: AppleMusicTrack?, pid: pid_t?) {
        let previous = music
        if let track, let pid {
            music = .init(app: OutputApp(pid: pid, bundleID: "com.apple.Music", name: "Apple Music"),
                          isPlaying: track.isPlaying, track: track)
        } else { music = nil }
        if let music, music.isPlaying && (previous?.isPlaying != true || previous?.app != music.app) {
            lastPlayer = music.app
        }
    }

    mutating func updateSpotify(_ track: AppleMusicTrack?, app: OutputApp) {
        guard track != nil || app == spotify?.app else { return }
        spotify = track.map { .init(app: app, isPlaying: $0.isPlaying, track: $0, canControl: false) }
        if track?.isPlaying == true { lastPlayer = app }
    }

    mutating func updateSystem(_ session: SystemSession?) {
        system = session
        if let session { lastPlayer = session.app }
    }

    mutating func updateOutputs(_ apps: [OutputApp]) {
        outputs = apps
    }

    private func detail(for app: OutputApp) -> AppleMusicTrack? {
        [music, spotify].compactMap { $0 }.first {
            $0.app.pid == app.pid && $0.app.bundleID == app.bundleID
        }?.track
    }

    private func item(for session: SystemSession, authoritative: Bool) -> PlaybackItem {
        let app = session.app
        let local = detail(for: app).flatMap { candidate in
            // A paused notification from a previous track must not supply
            // the title for a new, metadata-free playing session.
            session.track != nil || candidate.isPlaying == session.isPlaying ? candidate : nil
        }
        let isMusic = app.bundleID == "com.apple.Music"
        let route: PlaybackItem.Route = authoritative && session.canControl ? .system(app)
            : (isMusic ? .appleMusic : .unavailable)
        let track: AppleMusicTrack
        if let current = session.track ?? local {
            // Only enrich a matching session. The same title in a browser
            // must never pick up artwork from Music or a previous process.
            let matching = local.flatMap { current.matches($0) ? $0 : nil }
            let needsDetail = (current.artwork == nil && matching?.artwork != nil) ||
                (current.position == nil && matching?.position != nil) ||
                (current.duration == nil && matching?.duration != nil)
            if current.isPlaying == session.isPlaying && !needsDetail {
                track = current
            } else {
                let now = Date()
                let position = current.position(at: now) ?? matching?.position(at: now)
                track = AppleMusicTrack(title: current.title, artist: current.artist,
                    isPlaying: session.isPlaying, duration: current.duration ?? matching?.duration,
                    position: position, sampledAt: now, artwork: current.artwork ?? matching?.artwork,
                    album: current.album, persistentID: current.persistentID, playbackRate: current.playbackRate)
            }
        } else {
            let status = session.isPlaying ? "正在播放" : "已暂停"
            track = AppleMusicTrack(title: app.name, artist: status, isPlaying: session.isPlaying)
        }
        return .init(track: track, app: app, route: route, allowsSkip: session.allowsSkip,
                     hasMetadata: session.track != nil || local != nil)
    }

    func resolve(_ mode: PlaybackSource) -> PlaybackItem {
        if mode == .appleMusic { return .music(music?.track, app: music?.app) }
        if let system { return item(for: system, authoritative: true) }
        let known = [music, spotify].compactMap { $0 }
        let active = known.filter(\.isPlaying)
        if active.count > 1 {
            let audible = active.filter { player in
                outputs.contains { $0.pid == player.app.pid && $0.bundleID == player.app.bundleID }
            }
            if audible.count == 1 { return item(for: audible[0], authoritative: false) }
        }
        if active.isEmpty, let lastPlayer,
           !known.contains(where: { $0.app.pid == lastPlayer.pid && $0.app.bundleID == lastPlayer.bundleID }) {
            return .idle
        }
        let fallback = active.isEmpty ? known : active
        let recent = fallback.first { $0.app.pid == lastPlayer?.pid && $0.app.bundleID == lastPlayer?.bundleID }
        if let selected = recent ?? (fallback.count == 1 ? fallback[0] : nil) {
            return item(for: selected, authoritative: false)
        }
        return .idle
    }
}

@MainActor
final class ShelfPlayback: ObservableObject {
    @Published private(set) var item = PlaybackItem.idle
    var onError: ((String) -> Void)?
    private let music: AppleMusicController
    private let system: NowPlayingService
    private let outputs: AudioOutputMonitor
    private let spotify: SpotifyPlaybackSource
    private var subscription: AnyCancellable?
    private var source: PlaybackSource?
    private var selection = PlaybackSelection()
    private var generation = 0

    init(music: AppleMusicController? = nil, system: NowPlayingService? = nil, outputs: AudioOutputMonitor? = nil,
         spotify: SpotifyPlaybackSource? = nil) {
        self.music = music ?? AppleMusicController()
        self.system = system ?? SystemNowPlaying()
        self.outputs = outputs ?? AudioOutputMonitor()
        self.spotify = spotify ?? SpotifyPlaybackMonitor()
    }

    func start(_ source: PlaybackSource) {
        guard self.source != source else { return }
        stop()
        self.source = source
        let token = generation
        music.onError = { [weak self] message in
            guard let self, self.generation == token, self.isMusic else { return }
            self.onError?(message)
        }
        subscription = music.$track.removeDuplicates().sink { [weak self] track in
            guard let self, self.generation == token else { return }
            let old = self.selection.music?.track
            self.selection.updateMusic(track, pid: self.music.player)
            self.publish()
            if source == .system, old?.isPlaying != track?.isPlaying || old?.title != track?.title {
                self.system.refresh()
            }
        }
        if source == .system {
            system.start { [weak self] selected in
                guard let self, self.generation == token else { return }
                self.selection.updateSystem(selected)
                self.publish()
            }
            outputs.start { [weak self] apps in
                guard let self, self.generation == token else { return }
                self.selection.updateOutputs(apps)
                self.publish()
                self.system.refresh()
            }
            spotify.start { [weak self] app, track in
                guard let self, self.generation == token else { return }
                self.selection.updateSpotify(track, app: app)
                self.publish()
                self.system.refresh()
            }
        }
        music.start()
    }

    private var isMusic: Bool { source == .appleMusic || item.app?.bundleID == "com.apple.Music" }

    private func publish() {
        guard let source else { return }
        let next = selection.resolve(source)
        if next != item { item = next }
        if !isMusic { music.endProgressUpdates() }
    }

    func stop() {
        generation &+= 1
        subscription = nil
        if source == .system {
            system.stop()
            outputs.stop()
            spotify.stop()
        }
        music.stop()
        source = nil
        selection = PlaybackSelection()
        item = .idle
    }

    func refreshAfterMusicAuthorization() {
        guard let source else { return }
        music.refreshAfterAuthorization()
        if source == .system { system.refresh() }
    }

    func refresh(userInitiated: Bool) {
        guard let source else { return }
        if source == .system { system.refresh() }
        if isMusic {
            if userInitiated { music.refreshFromUser() }
            else { music.refreshIfAllowed() }
        }
    }
    func endProgressUpdates() { music.endProgressUpdates() }

    func send(_ command: AppleMusicCommand) {
        guard source != nil, item.track != nil, command == .playPause || item.allowsSkip else { return }
        switch item.route {
        case .appleMusic: music.send(command)
        case .system(let app):
            let token = generation
            system.send(command, to: app) { [weak self] success in
                guard let self, self.generation == token, !success else { return }
                self.onError?("当前播放器暂时无法响应，请在播放应用中操作。")
            }
        case .unavailable: break
        }
    }
}

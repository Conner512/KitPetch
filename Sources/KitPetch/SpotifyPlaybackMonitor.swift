import AppKit
import Combine

@MainActor
protocol SpotifyPlaybackSource: AnyObject {
    func start(_ receive: @escaping @MainActor (OutputApp, AppleMusicTrack?) -> Void)
    func stop()
}

/// Supplement a local Spotify output with its desktop client's notifications.
/// No automation, launch, remote artwork request or library access.
@MainActor
final class SpotifyPlaybackMonitor: SpotifyPlaybackSource {
    private static let bundleID = "com.spotify.client"
    private var subscriptions = Set<AnyCancellable>()
    private var owner: OutputApp?
    private var state = SpotifyPlaybackState()

    func start(_ receive: @escaping @MainActor (OutputApp, AppleMusicTrack?) -> Void) {
        stop()
        DistributedNotificationCenter.default().publisher(for: .init("com.spotify.client.PlaybackStateChanged"))
            .receive(on: RunLoop.main)
            .sink { [weak self] note in
                guard let self, note.object == nil || note.object as? String == Self.bundleID,
                      let app = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID)
                        .first(where: { !$0.isTerminated && $0.isFinishedLaunching }) else { return }
                let source = OutputApp(pid: app.processIdentifier, bundleID: Self.bundleID,
                                       name: app.localizedName ?? "Spotify")
                if let owner = self.owner, owner.pid != source.pid {
                    self.state = SpotifyPlaybackState()
                    self.owner = nil
                    receive(owner, nil)
                }
                guard self.state.update(note.userInfo) else { return }
                self.owner = self.state.track == nil ? nil : source
                receive(source, self.state.track)
            }.store(in: &subscriptions)

        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] note in
                guard let self, let owner = self.owner,
                      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == Self.bundleID, app.processIdentifier == owner.pid else { return }
                self.owner = nil
                self.state = SpotifyPlaybackState()
                receive(owner, nil)
            }.store(in: &subscriptions)
    }

    func stop() {
        subscriptions.removeAll()
        owner = nil
        state = SpotifyPlaybackState()
    }
}

struct SpotifyPlaybackState {
    private(set) var track: AppleMusicTrack?
    // Spotify URIs are opaque. Never convert them into Music's local pPIS.
    private var trackID: String?

    /// Return false for unrelated or malformed notifications. A true result
    /// with no track explicitly clears the previous metadata.
    mutating func update(_ info: [AnyHashable: Any]?, at now: Date = Date()) -> Bool {
        guard let info else { return false }
        let playing: Bool
        switch info["Player State"] as? String {
        case "Playing": playing = true
        case "Paused": playing = false
        case "Stopped": self = Self(); return true
        default: return false
        }
        func text(_ key: String) -> String? {
            guard let value = info[key] as? String else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : String(trimmed.prefix(512))
        }
        func number(_ key: String) -> Double? {
            let value: Double?
            if let n = info[key] as? NSNumber {
                guard CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
                value = n.doubleValue
            } else { value = text(key).flatMap(Double.init) }
            guard let value, value.isFinite, value >= 0 else { return nil }
            return value
        }

        let id = text("Track ID")
        let title = text("Name"), artist = text("Artist"), album = text("Album")
        // The macOS desktop payload mixes milliseconds for duration with
        // fractional seconds for playback position.
        let duration = number("Duration").map { $0 / 1000 }
        let position = number("Playback Position")
        let prior = track.flatMap { old -> AppleMusicTrack? in
            guard id == nil || id == trackID,
                  title == nil || title == old.title, artist == nil || artist == old.artist,
                  album == nil || old.album == nil || album == old.album else { return nil }
            // A pause may provide just the state. Never attach an unnamed
            // playing event to the last song without a matching identity.
            guard !playing || id != nil || (!old.isPlaying && title != nil && artist != nil) else { return nil }
            return old
        }
        guard let name = title ?? prior?.title else {
            self = Self()
            return true
        }
        trackID = id ?? (prior == nil ? nil : trackID)
        track = AppleMusicTrack(title: name, artist: artist ?? prior?.artist ?? text("Album Artist") ?? "",
                                isPlaying: playing, duration: duration ?? prior?.duration,
                                position: position ?? prior?.position(at: now), sampledAt: now,
                                album: album ?? prior?.album)
        return true
    }
}

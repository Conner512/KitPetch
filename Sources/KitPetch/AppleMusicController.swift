import AppKit
import Combine

struct AppleMusicTrack: Equatable, Sendable {
    let title: String
    let artist: String
    let isPlaying: Bool
    let duration: TimeInterval?
    let position: TimeInterval?
    private let sampledAt: Date?
    let playbackRate: Double
    fileprivate(set) var artwork: Data?
    fileprivate(set) var album: String?
    fileprivate(set) var persistentID: String?

    // Keep unknown values distinct from the beginning of a track. The upper
    // bound also makes conversion to integer minutes safe for UI formatting.
    private static let limit = TimeInterval(Int32.max)

    init(title: String, artist: String, isPlaying: Bool, duration: TimeInterval? = nil,
         position: TimeInterval? = nil, sampledAt: Date = Date(), artwork: Data? = nil,
         album: String? = nil, persistentID: String? = nil, playbackRate: Double = 1) {
        self.title = title
        self.artist = artist
        self.isPlaying = isPlaying
        self.playbackRate = (0.1...16).contains(playbackRate) ? playbackRate : 1
        self.artwork = artwork
        let albumName = album?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.album = albumName.isEmpty ? nil : String(albumName.prefix(512))
        self.persistentID = persistentID.flatMap(Self.musicID)
        let validDuration = duration.flatMap { $0 > 0 && $0 <= Self.limit ? $0 : nil }
        self.duration = validDuration
        self.position = position.flatMap { (0...Self.limit).contains($0) ? min($0, validDuration ?? Self.limit) : nil }
        self.sampledAt = isPlaying && self.position != nil && sampledAt.timeIntervalSince1970.isFinite ? sampledAt : nil
    }

    /// Advance locally between player notifications. No per-frame Apple Events.
    func position(at date: Date) -> TimeInterval? {
        guard let position, let sampledAt else { return position }
        let elapsed = date.timeIntervalSince(sampledAt)
        guard elapsed.isFinite, elapsed > 0 else { return position }
        return min(position + elapsed * playbackRate, duration ?? Self.limit)
    }

    // Music's pPIS is hexadecimal. Streams can report zero or "missing value"
    // for every item. Neither can identify a recording across a skip.
    private static func musicID(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let digits = text.hasPrefix("0X") ? text.dropFirst(2) : text[...]
        guard (1...16).contains(digits.count), digits.allSatisfy(\.isHexDigit),
              let number = UInt64(digits, radix: 16), number != 0, number != UInt64.max else { return nil }
        return String(number, radix: 16, uppercase: true)
    }

    // A localized display artist can differ across Music's two interfaces.
    // Accept that only when a stable ID corroborates the track and the title,
    // edition and known duration agree.
    func matches(_ other: Self) -> Bool {
        guard title == other.title else { return false }
        if let album, let name = other.album, album != name { return false }
        if let duration, let previous = other.duration, abs(duration - previous) > 1 { return false }
        if let persistentID, let id = other.persistentID { return id == persistentID }
        return artist == other.artist
    }

    /// Preserve the last position across a play/pause notification while the
    /// player is replying. A new title must never inherit another song's time.
    fileprivate func continuing(_ prior: Self?, at date: Date) -> Self {
        guard position == nil, let prior, matches(prior),
              prior.isPlaying != isPlaying, let elapsed = prior.position(at: date) else { return self }
        return .init(title: title, artist: artist, isPlaying: isPlaying,
                     duration: duration ?? prior.duration, position: elapsed, sampledAt: date,
                     artwork: artwork, album: album, persistentID: persistentID)
    }

    static func current(title: String?, artist: String?, playing: Bool,
                        duration: TimeInterval? = nil, position: TimeInterval? = nil,
                        album: String? = nil, persistentID: String? = nil) -> Self? {
        guard let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return nil }
        return .init(title: String(title.prefix(512)), artist: String((artist ?? "").prefix(512)),
                     isPlaying: playing, duration: duration, position: position,
                     album: album, persistentID: persistentID)
    }
}

enum AppleMusicCommand: Sendable { case previous, playPause, next }

/// Process and event transport are replaceable so tests never reach a real player.
@MainActor
protocol AppleMusicSource {
    var pid: pid_t? { get }
    func observe(_ receive: @escaping @MainActor (AppleMusicUpdate) -> Void) -> AnyCancellable
    func artwork(pid: pid_t, for track: AppleMusicTrack, preferCurrent: Bool,
                 excluding: [MusicArtwork.Fingerprint]) async throws -> Data?
    func embeddedArtwork(pid: pid_t, for track: AppleMusicTrack) async throws -> Data?
    func request(pid: pid_t, command: AppleMusicCommand?, prompt: Bool) async throws -> AppleMusicTrack?
}

enum AppleMusicUpdate: Equatable {
    case refresh
    case quit(pid_t)
    case changed(AppleMusicTrack?)

    static func parse(_ info: [AnyHashable: Any]?) -> Self {
        let playing: Bool
        switch info?["Player State"] as? String {
        case "Playing", "Fast Forwarding", "Rewinding": playing = true
        case "Paused": playing = false
        case "Stopped": return .changed(nil)
        default: return .refresh
        }
        // The distributed notification reports milliseconds. The scripting
        // dictionary returns seconds for both duration and player position.
        let duration = (info?["Total Time"] as? NSNumber).map { $0.doubleValue / 1000 }
        let id = info?["PersistentID"] ?? info?["Persistent ID"]
        let persistentID = id as? String ?? (id as? NSNumber).map { String($0.uint64Value, radix: 16) }
        guard let track = AppleMusicTrack.current(title: info?["Name"] as? String,
                                                  artist: info?["Artist"] as? String,
                                                  playing: playing, duration: duration,
                                                  album: info?["Album"] as? String,
                                                  persistentID: persistentID) else {
            return .refresh
        }
        return .changed(track)
    }
}

@MainActor
final class AppleMusicController: ObservableObject {
    @Published private(set) var track: AppleMusicTrack?
    var onError: ((String) -> Void)?
    private let source: AppleMusicSource
    private var observer: AnyCancellable?
    private(set) var player: pid_t?
    private var revision = 0
    private var requests = [UUID: Task<Void, Never>]()
    private var authorizationRefreshPending = false
    private var progressVisible = false
    private var pendingTiming: AppleMusicTrack?
    private enum ArtworkPhase { case idle, reading, refreshPending, waiting, finished }
    private var artworkPhase = ArtworkPhase.idle
    private var artworkTask: Task<Void, Never>?
    private let artworkRetryDelays: [Duration]
    private var covers = MusicCoverSession()

    init(source: AppleMusicSource? = nil,
         artworkRetryDelays: [Duration] = [.milliseconds(200), .milliseconds(500),
                                           .seconds(1), .seconds(2), .seconds(3)]) {
        self.source = source ?? InstalledMusic()
        self.artworkRetryDelays = artworkRetryDelays
    }

    func start() {
        guard observer == nil else { return }
        observer = source.observe { [weak self] update in self?.receive(update) }
        refresh()
    }

    func stop() {
        endProgressUpdates()
        observer = nil
        reset()
    }

    private func reset() {
        revision &+= 1
        requests.values.forEach { $0.cancel() }
        requests.removeAll()
        authorizationRefreshPending = false
        pendingTiming = nil
        player = nil
        publish(nil)
        covers = MusicCoverSession()
    }

    private func publish(_ value: AppleMusicTrack?, retryArtwork: Bool = false, forceArtwork: Bool = false) {
        var update = value
        if let prior = track, var current = value, current.matches(prior) {
            current.artwork = current.artwork ?? prior.artwork
            current.album = current.album ?? prior.album
            current.persistentID = current.persistentID ?? prior.persistentID
            update = current
        } else {
            artworkTask?.cancel()
            artworkTask = nil
            artworkPhase = .idle
            covers.begin(previous: track)
        }
        if update != track { track = update }
        loadArtwork(retry: retryArtwork, force: forceArtwork)
    }

    // Music can publish the next title before artwork 1 is readable. Keep
    // one retry budget per song, independent of the position and panel state.
    private func loadArtwork(retry: Bool, force: Bool = false) {
        guard let track, track.artwork == nil || force, let pid = player, artworkPhase == .idle || retry else { return }
        if artworkPhase == .reading || artworkPhase == .refreshPending {
            // Coalesce an opening or authorization during a read. Only
            // follow it with a new read if the outstanding one misses.
            artworkPhase = .refreshPending
            return
        }
        artworkTask?.cancel()
        requestArtwork(pid: pid, attempt: 0, force: force)
    }

    private func requestArtwork(pid: pid_t, attempt: Int, force: Bool = false, finalCheck: Bool = false) {
        let delay = finalCheck ? .milliseconds(250) : (attempt == 0 ? Duration.zero : artworkRetryDelays[attempt - 1])
        artworkPhase = delay == .zero ? .reading : .waiting
        artworkTask = Task { [weak self, source] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, self?.player == pid, source.pid == pid,
                  let requested = self?.track, requested.artwork == nil || force,
                  let exclusions = self?.covers.exclusions(for: requested) else { return }
            if self?.artworkPhase == .waiting { self?.artworkPhase = .reading }
            var image: Data?
            var denied = false
            var embedded = false
            do {
                image = try await source.artwork(pid: pid, for: requested,
                                                 preferCurrent: !attempt.isMultiple(of: 2), excluding: exclusions)
            } catch {
                denied = (error as? MusicEvents.Issue) == .permission
            }
            // An invalid playlist object can throw instead of returning nil.
            // It must not suppress the independent local-file lookup.
            if image == nil, !denied, !finalCheck, attempt == 1, !Task.isCancelled, source.pid == pid {
                do {
                    image = try await source.embeddedArtwork(pid: pid, for: requested)
                    embedded = image != nil
                } catch {
                    denied = (error as? MusicEvents.Issue) == .permission
                }
            }
            // A cancelled request can return after a skip, even A → B → A.
            // It must neither release the new task nor write its old image.
            guard !Task.isCancelled, let self, player == pid, source.pid == pid,
                  var latest = track, latest.matches(requested) else { return }
            let refreshPending = artworkPhase == .refreshPending
            artworkTask = nil
            artworkPhase = .finished
            if let image, covers.accept(image, for: latest, attempt: finalCheck ? attempt + 1 : attempt, embedded: embedded) {
                latest.artwork = image
                track = latest
            } else if refreshPending {
                requestArtwork(pid: pid, attempt: 0, force: force)
            } else if !denied, !force, attempt >= 1, image == nil, !covers.hasCandidate,
                      let cached = covers.cached(for: latest) {
                latest.artwork = cached
                track = latest
            } else if !denied && attempt < artworkRetryDelays.count {
                requestArtwork(pid: pid, attempt: attempt + 1, force: force)
            } else if !denied, !finalCheck, image != nil, covers.hasCandidate {
                // A late first hit deserves a single confirmation on the very
                // path that finally returned an image, not another retry loop.
                requestArtwork(pid: pid, attempt: attempt, force: force, finalCheck: true)
            }
        }
    }

    private func receive(_ update: AppleMusicUpdate) {
        guard observer != nil else { return }
        if case .quit(let pid) = update {
            if player == pid { reset() }
            return
        }
        guard let pid = source.pid else { reset(); return }
        if player != pid {
            reset()
            player = pid
        }
        switch update {
        case .changed(let value):
            // Only a concrete update supersedes an in-flight snapshot.
            revision &+= 1
            let update = value?.continuing(track, at: Date())
            publish(update)
            // A notification can arrive during a transport command. Wait for
            // that command, coalesce any newer notifications, then read once.
            pendingTiming = progressVisible && value?.position == nil ? value : nil
            fetchUpdatesIfIdle()
        case .refresh:
            refresh()
        case .quit:
            break
        }
    }

    func refreshIfAllowed() {
        guard observer != nil else { return }
        progressVisible = true
        // An explicit opening may also recover artwork after the retry window.
        refresh(opening: true)
    }

    func refreshFromUser() {
        guard observer != nil else { return }
        progressVisible = true
        refresh(prompt: true)
    }

    // Settings has already obtained consent. Take a fresh snapshot even if
    // the previous silent read failed. Keep progress polling off when folded.
    func refreshAfterAuthorization() {
        guard observer != nil else { return }
        authorizationRefreshPending = true
        fetchUpdatesIfIdle()
    }

    func endProgressUpdates() {
        progressVisible = false
        pendingTiming = nil
    }

    private func fetchUpdatesIfIdle() {
        guard requests.isEmpty else { return }
        if authorizationRefreshPending {
            authorizationRefreshPending = false
            pendingTiming = nil
            refresh(opening: true)
            return
        }
        guard let notified = pendingTiming else { return }
        pendingTiming = nil
        refresh(timingFor: notified)
    }

    func send(_ command: AppleMusicCommand) {
        guard observer != nil else { return }
        guard let pid = source.pid, pid == player else {
            reset()
            onError?("请先打开“音乐”并选择要播放的曲目。")
            return
        }
        refresh(command: command, prompt: true)
    }

    private func refresh(command: AppleMusicCommand? = nil, prompt: Bool = false,
                         timingFor notified: AppleMusicTrack? = nil, opening: Bool = false) {
        guard observer != nil else { return }
        guard let pid = source.pid else { reset(); return }
        if player != pid {
            reset()
            player = pid
        }
        if !prompt && !requests.isEmpty { return }
        revision &+= 1
        let expected = revision
        let id = UUID()
        requests[id] = Task { [weak self, source] in
            defer {
                self?.requests[id] = nil
                self?.fetchUpdatesIfIdle()
            }
            guard !Task.isCancelled, source.pid == pid else { return }
            do {
                let value = try await source.request(pid: pid, command: command, prompt: prompt)
                guard let self, !Task.isCancelled, player == pid else { return }
                // A command and its notification often report the same song.
                // Don't reset a live retry sequence when the command completes.
                // An explicit sync can still recover a missed permission grant.
                let retry = opening || (prompt && (command == nil || artworkPhase == .finished))
                let force = prompt && command == nil
                guard revision == expected else {
                    if retry, let value, let track, value.matches(track) { loadArtwork(retry: true, force: force) }
                    return
                }
                guard source.pid == pid else { reset(); return }
                if let notified {
                    guard let value, value.matches(notified),
                          value.isPlaying == notified.isPlaying, value.position != nil else { return }
                }
                publish(value, retryArtwork: retry, forceArtwork: force)
            } catch {
                guard let self, !Task.isCancelled, revision == expected, player == pid, prompt else { return }
                guard source.pid == pid else { reset(); return }
                onError?(error.localizedDescription)
            }
        }
    }
}

@MainActor
private final class InstalledMusic: AppleMusicSource {
    private let identifier = MusicAuthorization.identifier
    private let events = MusicEvents()
    // A slow picture reply must not delay pause/skip or progress snapshots.
    private let artworkEvents = MusicEvents()

    var pid: pid_t? { MusicAuthorization.runningPID }

    func observe(_ receive: @escaping @MainActor (AppleMusicUpdate) -> Void) -> AnyCancellable {
        let center = NSWorkspace.shared.notificationCenter
        var subscriptions = Set<AnyCancellable>()
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            center.publisher(for: name).receive(on: RunLoop.main).sink { [identifier] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == identifier else { return }
                receive(name == NSWorkspace.didTerminateApplicationNotification ? .quit(app.processIdentifier) : .refresh)
            }.store(in: &subscriptions)
        }
        center.publisher(for: NSWorkspace.didWakeNotification).receive(on: RunLoop.main)
            .sink { _ in receive(.refresh) }.store(in: &subscriptions)
        DistributedNotificationCenter.default().publisher(for: .init("com.apple.Music.playerInfo"))
            .receive(on: RunLoop.main)
            .sink { note in receive(.parse(note.userInfo)) }.store(in: &subscriptions)
        return AnyCancellable { subscriptions.removeAll() }
    }

    func artwork(pid: pid_t, for track: AppleMusicTrack, preferCurrent: Bool,
                 excluding: [MusicArtwork.Fingerprint]) async throws -> Data? {
        try await artworkEvents.artwork(pid: pid, for: track, preferCurrent: preferCurrent, excluding: excluding)
    }

    func embeddedArtwork(pid: pid_t, for track: AppleMusicTrack) async throws -> Data? {
        guard !Task.isCancelled, self.pid == pid,
              let url = try await artworkEvents.localFile(pid: pid, for: track) else { return nil }
        return await EmbeddedMusicArtwork.read(from: url, for: track)
    }

    func request(pid: pid_t, command: AppleMusicCommand?, prompt: Bool) async throws -> AppleMusicTrack? {
        try await events.request(pid: pid, command: command, prompt: prompt)
    }
}

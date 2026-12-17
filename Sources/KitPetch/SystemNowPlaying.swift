import AppKit
import Combine
import Darwin

/// Information supplied by the Mac's selected media session. Audio output
/// alone is deliberately not enough to manufacture a session or a target.
struct SystemSession: Equatable, Sendable {
    let app: OutputApp
    let isPlaying: Bool
    let track: AppleMusicTrack?
    var allowsSkip = true
    var canControl = true
}

struct SystemMediaInfo: Sendable {
    private let title: String?
    private let artist: String
    private let album: String?
    private let duration: Double?
    private let elapsed: Double?
    private let rate: Double?
    private let date: Date?
    private let cover: Data?
    let allowsSkip: Bool

    init(_ values: NSDictionary?) {
        func field(_ name: String) -> Any? { values?["kMRMediaRemoteNowPlayingInfo" + name] }
        func text(_ key: String) -> String? {
            guard let value = field(key) as? String else { return nil }
            let clean = value.prefix(512).trimmingCharacters(in: .whitespacesAndNewlines)
            return clean.isEmpty ? nil : clean
        }
        func number(_ key: String) -> Double? {
            guard let n = field(key) as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  n.doubleValue.isFinite, n.doubleValue >= 0 else { return nil }
            return n.doubleValue
        }
        title = text("Title")
        artist = text("Artist") ?? text("AlbumArtist") ?? ""
        album = text("Album")
        duration = number("Duration")
        elapsed = number("ElapsedTime")
        date = field("Timestamp") as? Date
        rate = number("PlaybackRate")
        allowsSkip = (field("ProhibitsSkip") as? NSNumber)?.boolValue != true
        if title != nil, let data = field("ArtworkData") as? Data, data.count <= MusicArtwork.inputLimit {
            cover = data
        } else { cover = nil }
    }

    func session(app: OutputApp, playing: Bool?, canControl: Bool, now: Date = Date()) -> SystemSession? {
        guard let active = playing ?? rate.map({ $0 > 0 }) else { return nil }
        // The mirroring transport can keep an audio route open without
        // any phone media. Accept only a distinct media title in that case.
        let id = app.bundleID.lowercased()
        if id == "com.apple.screencontinuity" || id.hasPrefix("com.apple.screencontinuity.") {
            // A helper or the phone can report a different locale from the Mac.
            func key(_ value: String) -> String { value.lowercased().filter { !$0.isWhitespace } }
            guard let title else { return nil }
            let candidate = key(title)
            let placeholders = [app.name, app.bundleID, "iPhone Mirroring", "iPhone 镜像", "iPhone 鏡像", "iPhone 鏡像輸出"]
            guard !placeholders.contains(where: { key($0) == candidate }) else { return nil }
        }
        // A zero rate often accompanies a pause. A current system playing
        // flag takes precedence over a cached metadata dictionary.
        let speed = rate.flatMap { (0.1...16).contains($0) ? $0 : nil } ?? 1
        let start = date.flatMap { (0...86400).contains(now.timeIntervalSince($0)) ? $0 : nil } ?? now
        let item = title.map {
            AppleMusicTrack(title: $0, artist: artist, isPlaying: active, duration: duration,
                            position: elapsed, sampledAt: start, artwork: cover.flatMap(MusicArtwork.thumbnail),
                            album: album, playbackRate: speed)
        }
        guard active || item != nil else { return nil }
        return .init(app: app, isPlaying: active, track: item, allowsSkip: allowsSkip, canControl: canControl)
    }
}

@MainActor
protocol NowPlayingService: AnyObject {
    func start(_ receive: @escaping @MainActor (SystemSession?) -> Void)
    func refresh()
    func stop()
    func send(_ command: AppleMusicCommand, to target: OutputApp, completion: @escaping @MainActor (Bool) -> Void)
}

/// Optional, in-process macOS integration. MediaRemote is not public API.
/// Only use results the OS returns to KitPetch itself. When unavailable,
/// playback must be confirmed by a supported player's own notifications.
@MainActor
final class SystemNowPlaying: NowPlayingService {
    private typealias ReadPID = @convention(c) (DispatchQueue, @escaping @convention(block) (Int32) -> Void) -> Void
    private typealias ReadFlag = @convention(c) (DispatchQueue, @escaping @convention(block) (Bool) -> Void) -> Void
    private typealias ReadInfo = @convention(c) (DispatchQueue, @escaping @convention(block) (NSDictionary?) -> Void) -> Void
    private typealias Register = @convention(c) (DispatchQueue) -> Void
    private typealias Unregister = @convention(c) () -> Void
    private typealias Send = @convention(c) (UInt32, CFDictionary?) -> Bool

    // Keep callbacks mapped for the process lifetime. Never load a user path
    // or a helper executable. Missing symbols simply disable that capability.
    private struct API {
        let pid: ReadPID
        let flag: ReadFlag?
        let info: ReadInfo
        let register: Register?
        let unregister: Unregister?
        let send: Send?
        static let shared = API()
        private init?() {
            guard let handle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote",
                                      RTLD_LAZY | RTLD_LOCAL) else { return nil }
            func symbol<T>(_ name: String, _ type: T.Type) -> T? {
                guard let function = dlsym(handle, name) else { return nil }
                return unsafeBitCast(function, to: type)
            }
            guard let owner = symbol("MRMediaRemoteGetNowPlayingApplicationPID", ReadPID.self),
                  let metadata = symbol("MRMediaRemoteGetNowPlayingInfo", ReadInfo.self) else { return nil }
            pid = owner
            info = metadata
            flag = symbol("MRMediaRemoteGetNowPlayingApplicationIsPlaying", ReadFlag.self)
            register = symbol("MRMediaRemoteRegisterForNowPlayingNotifications", Register.self)
            unregister = symbol("MRMediaRemoteUnregisterForNowPlayingNotifications", Unregister.self)
            send = symbol("MRMediaRemoteSendCommand", Send.self)
        }
    }

    private var receive: (@MainActor (SystemSession?) -> Void)?
    private var observers = Set<AnyCancellable>()
    private var registered = false
    private var pending: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var sequence = 0
    private var lifecycle = 0
    private var current: SystemSession?

    func start(_ receive: @escaping @MainActor (SystemSession?) -> Void) {
        stop()
        self.receive = receive
        guard let api = API.shared else { receive(nil); return }
        let generation = lifecycle
        if let register = api.register, api.unregister != nil {
            for event in ["Info", "Application", "ApplicationIsPlaying", "PlaybackQueue"] {
                let name = Notification.Name("kMRMediaRemoteNowPlaying" + event + "DidChangeNotification")
                NotificationCenter.default.publisher(for: name).receive(on: DispatchQueue.main)
                    .sink { [weak self] _ in
                        guard let self, self.lifecycle == generation else { return }
                        self.refresh()
                    }.store(in: &observers)
            }
            register(.main)
            registered = true
        }
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.publisher(for: NSWorkspace.didTerminateApplicationNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] note in
                guard let self, self.lifecycle == generation,
                      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      self.current?.app.pid == app.processIdentifier else { return }
                self.current = nil
                self.receive?(nil)
                self.refresh()
            }.store(in: &observers)
        workspace.publisher(for: NSWorkspace.didWakeNotification).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }.store(in: &observers)
        refresh()
    }

    func stop() {
        sequence &+= 1
        lifecycle &+= 1
        pending?.cancel()
        deadline?.cancel()
        pending = nil
        deadline = nil
        observers.removeAll()
        if registered { API.shared?.unregister?() }
        registered = false
        current = nil
        receive = nil
    }

    func refresh() {
        guard receive != nil, let api = API.shared else { return }
        sequence &+= 1
        let token = sequence
        pending?.cancel()
        deadline?.cancel()
        pending = Task { [weak self] in
            // A skip usually produces several notifications in one burst.
            do { try await Task.sleep(for: .milliseconds(65)) } catch { return }
            guard let self, self.sequence == token else { return }
            self.deadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                self?.finish(nil, token: token)
            }
            api.pid(.main) { [weak self] pid in
                guard let self, self.sequence == token else { return }
                guard let owner = Self.application(pid) else { self.finish(nil, token: token); return }
                api.info(.main) { [weak self] raw in
                    guard let self, self.sequence == token else { return }
                    let info = SystemMediaInfo(raw)
                    if let read = api.flag {
                        read(.main) { [weak self] active in
                            self?.verify(owner, info: info, playing: active, token: token)
                        }
                    } else { self.verify(owner, info: info, playing: nil, token: token) }
                }
            }
        }
    }

    private static func application(_ pid: pid_t) -> OutputApp? {
        guard pid > 0, pid != getpid(), let app = NSRunningApplication(processIdentifier: pid),
              !app.isTerminated, let id = app.bundleIdentifier, !id.isEmpty else { return nil }
        return .init(pid: pid, bundleID: id, name: app.localizedName ?? id)
    }

    private func verify(_ owner: OutputApp, info: SystemMediaInfo, playing: Bool?, token: Int) {
        guard let api = API.shared, sequence == token else { return }
        api.pid(.main) { [weak self] pid in
            guard let self, self.sequence == token else { return }
            guard owner == Self.application(pid) else { self.refresh(); return }
            let control = api.send != nil
            self.pending = Task { [weak self] in
                let result = await Task.detached(priority: .utility) {
                    info.session(app: owner, playing: playing, canControl: control)
                }.value
                guard !Task.isCancelled else { return }
                self?.finish(Self.application(pid) == owner ? result : nil, token: token)
            }
        }
    }

    private func finish(_ item: SystemSession?, token: Int) {
        guard token == sequence else { return }
        sequence &+= 1
        deadline?.cancel()
        deadline = nil
        current = item
        receive?(item)
        // Progress advances locally. A slow recheck repairs missed seek,
        // stop or player changes without continuously polling an idle Mac.
        guard receive != nil, item != nil || !registered else { return }
        let expected = sequence
        pending = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            guard let self, self.sequence == expected else { return }
            self.refresh()
        }
    }

    func send(_ command: AppleMusicCommand, to target: OutputApp, completion: @escaping @MainActor (Bool) -> Void) {
        guard current?.app == target, let api = API.shared, let send = api.send else { completion(false); return }
        let generation = lifecycle
        let started = ProcessInfo.processInfo.systemUptime
        api.pid(.main) { [weak self] pid in
            guard let self, self.lifecycle == generation else { return }
            // Don't replay, target a different player or inject a media key
            // when access is unavailable or the system changed sessions.
            guard self.current?.app == target, Self.application(pid) == target,
                  ProcessInfo.processInfo.systemUptime - started < 1,
                  command == .playPause || self.current?.allowsSkip == true else {
                completion(false)
                self.refresh()
                return
            }
            let code: UInt32
            switch command {
            case .playPause: code = 2
            case .next: code = 4
            case .previous: code = 5
            }
            completion(send(code, nil))
            self.refresh()
        }
    }
}

import AppKit
import Combine
import OSLog

extension MusicEvents {
    private static let shuffleLog = Logger(subsystem: "com.conner.kitpetch", category: "Shuffle")

    /// The reply to a write does not describe Music's current state.
    /// Read-only calls return the actual state of "shuffle enabled" (pShE).
    func shuffle(pid: pid_t, setting: Bool?) throws -> Bool? {
        guard pid > 0, let app = NSRunningApplication(processIdentifier: pid),
              !app.isTerminated, app.bundleIdentifier == "com.apple.Music" else { throw Issue.failed }
        let connection = try Connection(pid: pid, prompt: false) { code in
            // Never log metadata, device names or the requested setting.
            if setting != nil { Self.shuffleLog.debug("Shuffle write error \(code, privacy: .public)") }
            else { Self.shuffleLog.debug("Shuffle read error \(code, privacy: .public)") }
        }
        let enabled = try Self.property("pShE")
        if let setting {
            _ = try connection.send(AEEventClass(kAECoreSuite), AEEventID(kAESetData),
                                    enabled, value: Descriptor(boolean: setting))
            return nil
        }
        guard let result = try connection.get(enabled)?.coerce(toDescriptorType: DescType(typeBoolean))
        else { throw Issue.failed }
        return result.booleanValue
    }
}

extension PlaybackItem {
    var shufflePID: pid_t? {
        guard track != nil, allowsSkip, let app, app.pid > 0, app.bundleID == "com.apple.Music" else { return nil }
        switch route {
        case .appleMusic: return app.pid
        case .system(let target) where target == app: return app.pid
        default: return nil
        }
    }
}

@MainActor
final class ShelfAudioControls: ObservableObject {
    typealias Shuffle = @MainActor (pid_t, Bool?) async throws -> Bool?
    @Published private(set) var shuffleEnabled: Bool?
    @Published private(set) var shuffleBusy = false
    @Published private(set) var outputs: [ShelfAudioOutput] = []
    var outputSymbol: String { outputs.first(where: \.isDefault)?.symbol ?? "airplayaudio" }
    var onError: ((String) -> Void)?

    private let devices: any ShelfOutputRouting
    private let shuffle: Shuffle
    private let confirmationDelays: [Duration]
    private var player: pid_t?
    private var pending: Task<Void, Never>?
    private var watching: AnyCancellable?
    private var scan: Task<Void, Never>?
    private var switching = false

    init(devices: any ShelfOutputRouting = ShelfSystemOutputs(),
         confirmationDelays: [Duration] = [.milliseconds(100), .milliseconds(200), .milliseconds(400), .milliseconds(800)],
         shuffle: Shuffle? = nil) {
        self.devices = devices
        self.confirmationDelays = confirmationDelays
        let events = MusicEvents()
        self.shuffle = shuffle ?? { try await events.shuffle(pid: $0, setting: $1) }
    }

    /// A nil item ends the visible card's lifetime. A visible idle card
    /// still offers system output selection even without a media session.
    func update(_ item: PlaybackItem?) {
        if item == nil {
            watching = nil
            scan?.cancel()
            scan = nil
        } else if watching == nil {
            watching = devices.observe { [weak self] in self?.scanOutputs() }
            scanOutputs()
        }
        let next = item?.shufflePID
        if player != next {
            pending?.cancel()
            pending = nil
            shuffleBusy = false
            shuffleEnabled = nil
            player = next
        }
        if let player, pending == nil { requestShuffle(player, setting: nil) }
    }

    func toggleShuffle() {
        guard let player, let enabled = shuffleEnabled, !shuffleBusy else { return }
        requestShuffle(player, setting: !enabled)
    }

    private func requestShuffle(_ pid: pid_t, setting: Bool?) {
        pending?.cancel()
        if setting != nil { shuffleBusy = true }
        pending = Task { [weak self, shuffle, confirmationDelays] in
            guard !Task.isCancelled else { return }
            let enabled: Bool?
            let message: String?
            if let setting {
                (enabled, message) = await Self.changeShuffle(pid, to: setting, delays: confirmationDelays, using: shuffle)
            } else {
                enabled = try? await shuffle(pid, nil)
                message = nil
            }
            guard !Task.isCancelled, let self, self.player == pid else { return }
            self.pending = nil
            self.shuffleEnabled = enabled
            self.shuffleBusy = false
            if let message { self.onError?(message) }
        }
    }

    /// Music can acknowledge the command before publishing its new value.
    /// A lost reply may also mask a successful write. Never repeat the write.
    private static func changeShuffle(_ pid: pid_t, to target: Bool, delays: [Duration],
                                      using shuffle: Shuffle) async -> (Bool?, String?) {
        var writeFailed = false
        do { _ = try await shuffle(pid, target) }
        catch MusicEvents.Issue.permission { return (nil, MusicEvents.Issue.permission.localizedDescription) }
        catch { writeFailed = true }

        var observed: Bool?
        for delay in delays {
            guard !Task.isCancelled else { return (nil, nil) }
            do {
                try await Task.sleep(for: delay)
                try Task.checkCancellation()
                if let current = try await shuffle(pid, nil) {
                    if current == target { return (current, nil) }
                    observed = current
                }
            } catch MusicEvents.Issue.permission {
                return (nil, MusicEvents.Issue.permission.localizedDescription)
            } catch {
                // A temporary read failure is safe to retry.
                continue
            }
        }
        if writeFailed, let observed {
            return (observed, "未能应用随机播放设置，请稍后重试。")
        }
        return (observed, "暂时无法确认随机播放状态，请稍后重新打开播放面板。")
    }

    /// Animation and hot-plug events never wait for the device drivers.
    private func scanOutputs() {
        guard watching != nil else { return }
        scan?.cancel()
        scan = Task { [weak self, devices] in
            guard !Task.isCancelled else { return }
            let result = await Task.detached(priority: .userInitiated) { devices.outputs() }.value
            guard !Task.isCancelled, let self else { return }
            self.scan = nil
            if self.outputs != result { self.outputs = result }
        }
    }

    /// Take a fresh snapshot immediately before presenting the native menu.
    func refreshOutputs() {
        scan?.cancel()
        scan = nil
        let result = devices.outputs()
        if outputs != result { outputs = result }
    }

    func select(_ output: ShelfAudioOutput) {
        guard !switching, watching != nil,
              outputs.contains(where: { $0.id == output.id && $0.uid == output.uid }) else { return }
        switching = true
        Task { [weak self, devices] in
            let ok = await Task.detached(priority: .userInitiated) { devices.select(output) }.value
            guard let self else { return }
            self.switching = false
            self.scanOutputs()
            if !ok { self.onError?("无法切换音频输出，请检查设备是否已连接。") }
        }
    }
}

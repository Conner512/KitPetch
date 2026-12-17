import AppKit
import Combine

/// Limited to Music.app. System playback and the file tray need no Apple Events.
@MainActor
final class MusicAuthorization: ObservableObject {
    static let identifier = "com.apple.Music"
    static var runningPID: pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            .first { !$0.isTerminated && $0.isFinishedLaunching }?.processIdentifier
    }

    enum Status { case notRunning, requesting, granted, denied, failed }
    @Published private(set) var status: Status?
    private let currentPID: () -> pid_t?
    private let determine: @MainActor (pid_t, Bool) async -> OSStatus
    private var request: Task<Void, Never>?
    private var target: pid_t?

    init(currentPID: (() -> pid_t?)? = nil,
         determine: (@MainActor (pid_t, Bool) async -> OSStatus)? = nil) {
        self.currentPID = currentPID ?? { MusicAuthorization.runningPID }
        let events = MusicEvents()
        self.determine = determine ?? { await events.authorization(pid: $0, prompt: $1) }
    }

    // App activation and window focus changes may arrive while the same
    // consent dialog is still open. Keep a single request for that process.
    func update(enabled: Bool, canPrompt: @escaping () -> Bool, onGrant: @escaping () -> Void) {
        let pid = enabled ? currentPID() : nil
        if pid != target {
            request?.cancel()
            request = nil
            target = pid
            status = nil
        }
        guard let pid else {
            status = enabled ? .notRunning : nil
            return
        }
        guard request == nil else { return }
        request = Task { [weak self, determine] in
            guard !Task.isCancelled else { return }
            var result = await determine(pid, false)
            guard let self, !Task.isCancelled else { return }
            defer { if !Task.isCancelled { self.request = nil } }
            if result == errAEEventWouldRequireUserConsent {
                guard currentPID() == pid, canPrompt() else { return }
                status = .requesting
                result = await determine(pid, true)
            }
            guard !Task.isCancelled else { return }
            guard currentPID() == pid else { status = .notRunning; return }
            switch result {
            case OSStatus(noErr):
                guard status != .granted else { return }
                status = .granted
                onGrant()
            case OSStatus(errAEEventNotPermitted): status = .denied
            case OSStatus(procNotFound): status = .notRunning
            default: status = .failed
            }
        }
    }
}

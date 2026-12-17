import AppKit
import CoreAudio

/// A process with sustained output I/O, not necessarily the system's selected
/// media session. HAL does not supply titles, playback commands or artwork.
struct OutputApp: Equatable, Sendable {
    let pid: pid_t
    let bundleID: String
    let name: String

    static func owner(pid: pid_t, bundleID: String, processName: String?, apps: [OutputApp],
                      excluding ownPID: pid_t) -> OutputApp? {
        guard pid > 0, pid != ownPID else { return nil }
        let id = bundleID.lowercased()
        let ignored = ["com.conner.kitpetch", "com.apple.finder", "com.apple.dock",
                       "com.apple.controlcenter", "com.apple.systemuiserver",
                       "com.apple.notificationcenterui", "com.apple.systemsoundserver"]
        guard !ignored.contains(id) else { return nil }
        let clients = apps.filter {
            $0.pid > 0 && $0.pid != ownPID && !$0.bundleID.isEmpty && !ignored.contains($0.bundleID.lowercased())
        }
        if let direct = clients.first(where: { $0.pid == pid }) { return direct }
        guard !id.isEmpty else { return nil }
        let owners = clients.filter {
            let app = $0.bundleID.lowercased()
            if id == app || id == app + ".helper" || id.hasPrefix(app + ".helper.") { return true }
            guard app == "com.apple.safari" || app == "com.apple.safaritechnologypreview" else { return false }
            if id.hasPrefix(app + ".") { return true }
            // WebKit is shared by many apps. Its presence alone doesn't
            // establish which browser (or other application) owns the sound.
            return id.hasPrefix("com.apple.webkit.") &&
                processName?.hasPrefix($0.name + " ") == true
        }
        return owners.count == 1 ? owners.first : nil
    }
}

/// Keep the dwell time independent for each app. Notifications, helper
/// duplication and changes in HAL enumeration order must not steal the card.
struct OutputActivity {
    private var since: [pid_t: (app: OutputApp, time: TimeInterval)] = [:]
    private var published: [OutputApp]?

    mutating func sample(_ apps: [OutputApp], at now: TimeInterval) -> (changed: [OutputApp]?, recheck: TimeInterval?) {
        var current: [pid_t: (app: OutputApp, time: TimeInterval)] = [:]
        var confirmed: [OutputApp] = []
        var next: TimeInterval?
        for app in apps where current[app.pid] == nil {
            let old = since[app.pid]
            let start = old?.app == app ? old?.time ?? now : now
            current[app.pid] = (app, start)
            let wait = start + 0.55 - now
            if wait > 0 { next = min(next ?? wait, wait) }
            else { confirmed.append(app) }
        }
        since = current
        confirmed.sort { $0.pid < $1.pid }
        if published == nil && next != nil && confirmed.isEmpty { return (nil, next) }
        guard published != confirmed else { return (nil, next) }
        published = confirmed
        return (confirmed, next)
    }
}

@MainActor
final class AudioOutputMonitor {
    typealias Receiver = @MainActor ([OutputApp]) -> Void
    private let subscribe: @MainActor (@escaping Receiver) -> () -> Void
    private var cancel: (() -> Void)?
    private var generation = 0

    init(subscribe: @escaping @MainActor (@escaping Receiver) -> () -> Void = { receive in
        guard #available(macOS 14.2, *) else { receive([]); return {} }
        let monitor = OutputHAL(receive)
        monitor.start()
        return { monitor.stop() }
    }) {
        self.subscribe = subscribe
    }

    func start(_ receive: @escaping Receiver) {
        stop()
        let expected = generation
        let unsubscribe = subscribe { [weak self] apps in
            guard self?.generation == expected else { return }
            receive(apps)
        }
        if generation == expected { cancel = unsubscribe } else { unsubscribe() }
    }

    func stop() {
        generation &+= 1
        cancel?()
        cancel = nil
    }

    deinit { cancel?() }
}

/// All HAL calls, listener blocks and mutable state live on this serial queue.
/// Only reads process properties. No tap, IOProc or sample buffers are created.
@available(macOS 14.2, *)
private final class OutputHAL: @unchecked Sendable {
    private let queue = DispatchQueue(label: "KitPetch.AudioOutput", qos: .utility)
    private let receive: AudioOutputMonitor.Receiver
    private let system = AudioObjectID(kAudioObjectSystemObject)
    private var listeners: [Key: AudioObjectPropertyListenerBlock] = [:]
    private var activity = OutputActivity()
    private var pending: DispatchWorkItem?
    private var stopped = false

    init(_ receive: @escaping AudioOutputMonitor.Receiver) { self.receive = receive }
    func start() { queue.async { self.scan() } }
    func stop() {
        queue.async {
            self.stopped = true
            self.pending?.cancel()
            self.unlisten(except: [])
        }
    }

    private struct Key: Hashable {
        let object: AudioObjectID
        let selector: AudioObjectPropertySelector
        var address: AudioObjectPropertyAddress {
            .init(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        }
    }

    private func unlisten(except keep: Set<Key>) {
        for key in Set(listeners.keys).subtracting(keep) {
            guard let block = listeners.removeValue(forKey: key) else { continue }
            var address = key.address
            AudioObjectRemovePropertyListenerBlock(key.object, &address, queue, block)
        }
    }

    private func listen(_ key: Key) -> Bool {
        if listeners[key] != nil { return true }
        var address = key.address
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, !self.stopped else { return }
            if key.selector == kAudioHardwarePropertyServiceRestarted {
                self.unlisten(except: [])
            }
            self.schedule(0.035)
        }
        guard AudioObjectHasProperty(key.object, &address),
              AudioObjectAddPropertyListenerBlock(key.object, &address, queue, block) == noErr else { return false }
        listeners[key] = block
        return true
    }

    private func schedule(_ delay: TimeInterval) {
        pending?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.scan() }
        pending = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func scan() {
        guard !stopped else { return }
        let list = Key(object: system, selector: kAudioHardwarePropertyProcessObjectList)
        let restart = Key(object: system, selector: kAudioHardwarePropertyServiceRestarted)
        _ = listen(restart)
        var needsRetry = !listen(list)
        let objects = processes(list)
        var desired: Set<Key> = [list, restart]
        var active: [AudioObjectID] = []
        for object in objects ?? [] {
            let output = Key(object: object, selector: kAudioProcessPropertyIsRunningOutput)
            desired.insert(output)
            if !listen(output) { needsRetry = true }
            if number(output) == 1 { active.append(object) }
        }
        unlisten(except: desired)
        let apps = active.isEmpty ? [] : NSWorkspace.shared.runningApplications.compactMap { app -> OutputApp? in
            guard app.activationPolicy == .regular, !app.isTerminated,
                  let id = app.bundleIdentifier, let name = app.localizedName else { return nil }
            return .init(pid: app.processIdentifier, bundleID: id, name: name)
        }
        let outputs = active.compactMap { object -> OutputApp? in
            guard let raw = number(.init(object: object, selector: kAudioProcessPropertyPID)) else { return nil }
            let pid = pid_t(bitPattern: raw)
            let bundle = bundleID(object)
            let name = bundle.hasPrefix("com.apple.WebKit.") ? NSRunningApplication(processIdentifier: pid)?.localizedName : nil
            return OutputApp.owner(pid: pid, bundleID: bundle, processName: name, apps: apps, excluding: getpid())
        }
        let result = activity.sample(outputs, at: ProcessInfo.processInfo.systemUptime)
        if let change = result.changed {
            DispatchQueue.main.async { [receive] in receive(change) }
        }
        if let delay = result.recheck { schedule(delay) }
        else if needsRetry || objects == nil { schedule(2) }
    }

    private func processes(_ key: Key) -> [AudioObjectID]? {
        var address = key.address
        var size: UInt32 = 0
        let stride = UInt32(MemoryLayout<AudioObjectID>.stride)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr,
              size.isMultiple(of: stride) else { return nil }
        guard size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size / stride))
        let status = ids.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(system, &address, 0, nil, &size, $0.baseAddress!)
        }
        guard status == noErr else { return nil }
        return Array(ids.prefix(Int(size / stride)))
    }

    private func number(_ key: Key) -> UInt32? {
        var address = key.address
        var result: UInt32 = 0
        var size = UInt32(MemoryLayout.size(ofValue: result))
        guard AudioObjectGetPropertyData(key.object, &address, 0, nil, &size, &result) == noErr else { return nil }
        return result
    }

    private func bundleID(_ object: AudioObjectID) -> String {
        var address = Key(object: object, selector: kAudioProcessPropertyBundleID).address
        var string: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: string))
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &string) == noErr,
              let value = string?.takeRetainedValue() else { return "" }
        return value as String
    }
}

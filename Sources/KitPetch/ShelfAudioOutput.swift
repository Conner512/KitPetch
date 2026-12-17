import Combine
import CoreAudio
import Foundation

struct ShelfAudioOutput: Identifiable, Equatable, Sendable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let transport: UInt32
    let isDefault: Bool

    var symbol: String {
        let model = name.lowercased()
        if model.contains("airpods max") { return "airpodsmax" }
        if model.contains("airpods pro") { return "airpodspro" }
        if model.contains("airpods") { return "airpods" }
        if model.contains("homepod") { return "homepod.fill" }
        if ["headphone", "headset", "耳机", "耳機"].contains(where: model.contains) { return "headphones" }
        switch transport {
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: return "display"
        case kAudioDeviceTransportTypeAirPlay: return "airplayaudio"
        default: return "speaker.wave.2.fill"
        }
    }
}

protocol ShelfOutputRouting: Sendable {
    func outputs() -> [ShelfAudioOutput]
    func select(_ device: ShelfAudioOutput) -> Bool
    @MainActor func observe(_ changed: @escaping @MainActor @Sendable () -> Void) -> AnyCancellable
}

/// Only the default media output is selectable. Never change the input,
/// alert device, volume or player-specific AirPlay settings.
struct ShelfSystemOutputs: ShelfOutputRouting {
    private let system = AudioObjectID(kAudioObjectSystemObject)

    private func property(_ selector: AudioObjectPropertySelector,
                          scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        .init(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private func number(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var address = property(selector, scope: scope)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = property(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr,
              let string = value?.takeRetainedValue() as String?, !string.isEmpty else { return nil }
        return string
    }

    private func available(_ id: AudioDeviceID) -> Bool {
        id != kAudioObjectUnknown && number(id, kAudioDevicePropertyDeviceIsAlive) == 1 &&
            number(id, kAudioDevicePropertyDeviceCanBeDefaultDevice, scope: kAudioObjectPropertyScopeOutput) == 1
    }

    func outputs() -> [ShelfAudioOutput] {
        var address = property(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        let stride = UInt32(MemoryLayout<AudioDeviceID>.stride)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr,
              size > 0, size.isMultiple(of: stride) else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size / stride))
        let status = ids.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(system, &address, 0, nil, &size, $0.baseAddress!)
        }
        guard status == noErr else { return [] }
        let current = number(system, kAudioHardwarePropertyDefaultOutputDevice)
        return ids.prefix(Int(size / stride)).compactMap { id in
            guard available(id), let uid = string(id, kAudioDevicePropertyDeviceUID),
                  let name = string(id, kAudioObjectPropertyName) else { return nil }
            return ShelfAudioOutput(id: id, uid: uid, name: name,
                transport: number(id, kAudioDevicePropertyTransportType) ?? 0, isDefault: id == current)
        }
    }

    func select(_ device: ShelfAudioOutput) -> Bool {
        // A device can disappear while the menu is tracking. Its numeric
        // object ID could already have been reassigned to another output.
        guard available(device.id), string(device.id, kAudioDevicePropertyDeviceUID) == device.uid else { return false }
        if number(system, kAudioHardwarePropertyDefaultOutputDevice) == device.id { return true }
        var address = property(kAudioHardwarePropertyDefaultOutputDevice)
        var id = device.id
        return AudioObjectSetPropertyData(system, &address, 0, nil, UInt32(MemoryLayout.size(ofValue: id)), &id) == noErr
    }

    // One stable C function pointer for registration and removal. The serial
    // queue preserves that order even when the card is reopened immediately.
    private static let queue = DispatchQueue(label: "KitPetch.ShelfOutputDevices", qos: .userInitiated)
    private static let changed = Notification.Name("KitPetch.ShelfOutputDevices.changed")
    private static let listener: AudioObjectPropertyListenerProc = { _, _, _, _ in
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.changed, object: nil) }
        return noErr
    }

    private func listen(_ active: Bool) {
        Self.queue.async {
            for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
                var address = property(selector)
                if active { AudioObjectAddPropertyListener(system, &address, Self.listener, nil) }
                else { AudioObjectRemovePropertyListener(system, &address, Self.listener, nil) }
            }
        }
    }

    @MainActor private static let events = NotificationCenter.default.publisher(for: changed)
        .handleEvents(receiveSubscription: { _ in Self().listen(true) }, receiveCancel: { Self().listen(false) })
        .share()

    @MainActor func observe(_ changed: @escaping @MainActor @Sendable () -> Void) -> AnyCancellable {
        Self.events.sink { _ in changed() }
    }
}

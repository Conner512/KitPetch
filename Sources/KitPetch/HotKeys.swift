import AppKit
import Carbon.HIToolbox
import Combine

enum ShortcutAction: String, CaseIterable, Codable {
    case area, window, screen, history, plainText, allInOne, screenText, scroll, video, restorePreview
    case collapsePins, restorePins, presentation

    static let captureCommands: [Self] = [.allInOne, .area, .window, .screen, .scroll, .screenText, .video, .presentation, .restorePreview]

    static let pinCommands: [Self] = [.collapsePins, .restorePins]

    var title: String {
        switch self {
        case .allInOne: return "截图工具栏"
        case .area: return "区域截图"
        case .window: return "窗口截图"
        case .screen: return "全屏截图"
        case .scroll: return CaptureTool.scroll.title
        case .video: return CaptureTool.video.title
        case .presentation: return RecordingStrings.text("presentation")
        case .screenText: return "屏幕取字"
        case .history: return "打开剪贴板"
        case .restorePreview: return "恢复预览"
        case .collapsePins: return "收起全部贴图"
        case .restorePins: return "恢复全部贴图"
        case .plainText: return "纯文本粘贴"
        }
    }

    var standard: KeyChord? {
        let key: Int
        switch self {
        case .restorePreview, .collapsePins, .restorePins, .presentation: return nil
        case .allInOne: key = kVK_ANSI_S
        case .area: key = kVK_ANSI_A
        case .window: key = kVK_ANSI_W
        case .screen: key = kVK_ANSI_F
        case .scroll: key = kVK_ANSI_L
        case .video: key = kVK_ANSI_R
        case .screenText: key = kVK_ANSI_T
        case .history: key = kVK_ANSI_V
        case .plainText: return KeyChord(keyCode: UInt16(kVK_ANSI_V), flags: [.command, .shift])
        }
        return KeyChord(code: UInt32(key), modifiers: UInt32(optionKey | shiftKey))
    }
}

/// Keep the physical ANSI key stable across switches between Chinese and English input methods.
struct KeyChord: Codable, Hashable {
    var code: UInt32
    var modifiers: UInt32

    private static let letters: [UInt32: String] = [
        0:"A", 1:"S", 2:"D", 3:"F", 4:"H", 5:"G", 6:"Z", 7:"X", 8:"C", 9:"V",
        11:"B", 12:"Q", 13:"W", 14:"E", 15:"R", 16:"Y", 17:"T", 18:"1", 19:"2",
        20:"3", 21:"4", 22:"6", 23:"5", 25:"9", 26:"7", 28:"8", 29:"0", 31:"O",
        32:"U", 34:"I", 35:"P", 37:"L", 38:"J", 40:"K", 45:"N", 46:"M"
    ]
    private static let flags: [(NSEvent.ModifierFlags, Int, String)] = [
        (.control, controlKey, "⌃"), (.option, optionKey, "⌥"),
        (.command, cmdKey, "⌘"), (.shift, shiftKey, "⇧")
    ]

    init(code: UInt32, modifiers: UInt32) {
        self.code = code
        self.modifiers = modifiers
    }

    init(keyCode: UInt16, flags: NSEvent.ModifierFlags) {
        code = UInt32(keyCode)
        modifiers = Self.flags.reduce(0) { flags.contains($1.0) ? $0 | UInt32($1.1) : $0 }
    }

    var valid: Bool {
        let mask = UInt32(controlKey | optionKey | shiftKey | cmdKey)
        return Self.letters[code] != nil && modifiers & ~mask == 0 && modifiers.nonzeroBitCount >= 2
    }

    var label: String {
        Self.flags.filter { modifiers & UInt32($0.1) != 0 }.map { $0.2 }.joined() + (Self.letters[code] ?? "?")
    }

    var menuKey: String { Self.letters[code]?.lowercased() ?? "" }
    var menuModifiers: NSEvent.ModifierFlags {
        Self.flags.reduce(into: []) { flags, entry in
            if modifiers & UInt32(entry.1) != 0 { flags.insert(entry.0) }
        }
    }
}

@MainActor protocol HotKeyRegistry: AnyObject {
    /// Replace all registrations and return only the actions that could not be registered.
    func install(_ chords: [ShortcutAction: KeyChord],
                 action: @escaping (ShortcutAction) -> Void) -> Set<ShortcutAction>
    func suspendBindings()
    func stop()
    @discardableResult func setEscape(_ action: (() -> Void)?) -> Bool
}

@MainActor private final class CarbonHotKeyRegistry: HotKeyRegistry {
    private var handler: EventHandlerRef?
    private var refs: [EventHotKeyRef] = []
    private var escapeRef: EventHotKeyRef?
    private var escape: (() -> Void)?
    private var fire: ((ShortcutAction) -> Void)?
    private static let signature: OSType = 0x4B505443 // KPTC

    private func enabledSystemShortcuts() -> Set<KeyChord> {
        var result: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&result) == noErr,
              let items = result?.takeRetainedValue() as? [[String: Any]] else { return [] }
        return Set(items.compactMap { item in
            guard item[kHISymbolicHotKeyEnabled as String] as? Bool == true,
                  let code = item[kHISymbolicHotKeyCode as String] as? NSNumber,
                  let modifiers = item[kHISymbolicHotKeyModifiers as String] as? NSNumber else { return nil }
            return KeyChord(code: code.uint32Value, modifiers: modifiers.uint32Value)
        })
    }

    func install(_ chords: [ShortcutAction: KeyChord],
                 action: @escaping (ShortcutAction) -> Void) -> Set<ShortcutAction> {
        stop()
        let target = GetApplicationEventTarget()
        // Carbon reports presses separately from raw auto-repeat. A matching
        // release may have gone to a menu or another key window.
        var press = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let result = InstallEventHandler(target, { _, event, context in
            guard let context, let event else { return OSStatus(eventNotHandledErr) }
            return MainActor.assumeIsolated {
                let registry = Unmanaged<CarbonHotKeyRegistry>.fromOpaque(context).takeUnretainedValue()
                return registry.receive(event) ? noErr : OSStatus(eventNotHandledErr)
            }
        }, 1, &press, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard result == noErr else { return Set(chords.keys) }
        fire = action
        let reserved = enabledSystemShortcuts()
        var failed = Set<ShortcutAction>()
        for (index, command) in ShortcutAction.allCases.enumerated() {
            guard let chord = chords[command] else { continue }
            let id = EventHotKeyID(signature: Self.signature, id: UInt32(index))
            var ref: EventHotKeyRef?
            guard !reserved.contains(chord),
                  RegisterEventHotKey(chord.code, chord.modifiers, id, target,
                                      UInt32(kEventHotKeyExclusive), &ref) == noErr, let ref else {
                failed.insert(command)
                continue
            }
            refs.append(ref)
        }
        return failed
    }

    // Restrict the extra global shortcut to Esc and to the explicit foreground
    // operation. No keyboard monitor is needed for other apps.
    @discardableResult func setEscape(_ action: (() -> Void)?) -> Bool {
        if let escapeRef { UnregisterEventHotKey(escapeRef) }
        escapeRef = nil
        escape = nil
        guard let action, handler != nil else { return false }
        let key = EventHotKeyID(signature: Self.signature, id: UInt32.max)
        guard RegisterEventHotKey(UInt32(kVK_Escape), 0, key, GetApplicationEventTarget(), 0, &escapeRef) == noErr
        else { return false }
        escape = action
        return true
    }

    func receive(_ event: EventRef) -> Bool {
        guard GetEventClass(event) == kEventClassKeyboard,
              GetEventKind(event) == kEventHotKeyPressed else { return false }
        var key = EventHotKeyID()
        guard GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                EventParamType(typeEventHotKeyID), nil,
                                MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr,
              key.signature == Self.signature else { return false }
        if key.id == UInt32.max, let escape { escape(); return true }
        guard let fire, Int(key.id) < ShortcutAction.allCases.count else { return false }
        fire(ShortcutAction.allCases[Int(key.id)])
        return true
    }

    func suspendBindings() {
        refs.forEach { UnregisterEventHotKey($0) }
        refs.removeAll()
    }

    func stop() {
        setEscape(nil)
        suspendBindings()
        if let handler { RemoveEventHandler(handler) }
        handler = nil
        fire = nil
    }

    deinit {
        if let escapeRef { UnregisterEventHotKey(escapeRef) }
        refs.forEach { UnregisterEventHotKey($0) }
        if let handler { RemoveEventHandler(handler) }
    }
}

@MainActor final class HotKeys: ObservableObject {
    var onAction: ((ShortcutAction) -> Void)?
    @Published private(set) var failures = Set<ShortcutAction>()
    @Published private(set) var recording: ShortcutAction?
    @Published private(set) var feedback: String?
    @Published private var chords: [ShortcutAction: KeyChord]
    private let defaults: UserDefaults
    private let registry: HotKeyRegistry
    private var running = false
    private var wakeObservation: AnyCancellable?
    private var foreground: ForegroundShortcuts?
    private var escape: (() -> Void)?
    private var trackingMenu = false
    private var appActive = false
    private var useLocalKeys: Bool { appActive || trackingMenu }
    private var monitor: Any?
    private weak var recordingWindow: NSWindow?
    private static let storageKey = "KitPetch.shortcuts.v1"
    private static let standard = Dictionary(uniqueKeysWithValues: ShortcutAction.allCases.compactMap { action in
        action.standard.map { (action, $0) }
    })

    init(defaults: UserDefaults = .standard, registry: HotKeyRegistry? = nil) {
        self.defaults = defaults
        self.registry = registry ?? CarbonHotKeyRegistry()
        if let data = defaults.data(forKey: Self.storageKey),
           let saved = try? JSONDecoder().decode([ShortcutAction: KeyChord].self, from: data),
           [ShortcutAction.area, .window, .screen, .history].allSatisfy({ saved[$0] != nil }),
           Set(saved.values).count == saved.count,
           saved.values.allSatisfy({ $0.valid }) {
            chords = Self.upgraded(saved)
        } else {
            chords = Self.standard
        }
    }

    // Preserve user-assigned bindings when upgrading older profiles.
    private static func upgraded(_ saved: [ShortcutAction: KeyChord]) -> [ShortcutAction: KeyChord] {
        var result = saved
        for action in ShortcutAction.allCases where result[action] == nil {
            if let chord = action.standard, !result.values.contains(chord) { result[action] = chord }
        }
        return result
    }

    var issue: String? {
        guard !failures.isEmpty else { return nil }
        if failures.count == 1, let action = failures.first, chords[action] == nil, let proposed = action.standard,
           let owner = chords.first(where: { $0.value == proposed })?.key {
            return "\(proposed.label) 已用于“\(owner.title)”。请为“\(action.title)”设置其他快捷键。"
        }
        let names = ShortcutAction.allCases.filter { failures.contains($0) }.map { $0.title }.joined(separator: "、")
        return "无法启用\(names)的快捷键，请检查是否被占用或更换组合。"
    }

    func isAssigned(_ action: ShortcutAction) -> Bool { chords[action] != nil }

    func label(_ action: ShortcutAction) -> String { chords[action]?.label ?? "未设置" }

    /// AppKit lays out the menu's shortcut column. Carbon remains the only
    /// global registration, and an unavailable chord stays unbound here too.
    func configureMenuShortcut(_ item: NSMenuItem, for action: ShortcutAction) {
        item.keyEquivalent = ""
        item.keyEquivalentModifierMask = []
        item.allowsAutomaticKeyEquivalentLocalization = false
        item.toolTip = nil
        if #available(macOS 14.4, *) { item.subtitle = nil }
        guard recording == nil, action.standard != nil || chords[action] != nil else { return }
        guard let chord = chords[action], !failures.contains(action) else {
            item.toolTip = "快捷键未启用，可在“设置”中的“快捷键”重新指定。"
            if #available(macOS 14.4, *) { item.subtitle = "快捷键未启用" }
            return
        }
        item.keyEquivalent = chord.menuKey
        item.keyEquivalentModifierMask = chord.menuModifiers
    }

    func start() {
        guard !running else { return }
        running = true
        foreground = ForegroundShortcuts(keys: self)
        register()
    }

    func stop() {
        running = false
        wakeObservation = nil
        foreground = nil
        trackingMenu = false
        appActive = false
        escape = nil
        endRecording()
        registry.stop()
    }

    private func register() {
        guard running, recording == nil else { return }
        let rejected = registry.install(chords) { [weak self] action in
            guard let self, self.running, !self.useLocalKeys, self.recording == nil,
                  self.chords[action] != nil, !self.failures.contains(action) else { return }
            self.invoke(action)
        }
        // Check conflicts even when assigning shortcuts in the frontmost window.
        if useLocalKeys { registry.suspendBindings() }
        if let escape { registry.setEscape(escape) }
        let issues = rejected.union(Set(Self.standard.keys).subtracting(chords.keys))
        if issues != failures { failures = issues }
    }

    @discardableResult func setScreenTextCancel(_ action: (() -> Void)?) -> Bool {
        escape = action
        return registry.setEscape(action)
    }

    func statusMenu(_ menu: NSMenu, tracking: Bool) {
        foreground?.track(menu, active: tracking)
    }

    func appActivationChanged(_ active: Bool) {
        guard running else { return }
        let wasLocal = useLocalKeys
        appActive = active
        updateDelivery(wasLocal: wasLocal)
    }

    func menuTrackingChanged(_ tracking: Bool) {
        let wasLocal = useLocalKeys
        trackingMenu = tracking
        updateDelivery(wasLocal: wasLocal)
    }

    private func updateDelivery(wasLocal: Bool) {
        guard running, wasLocal != useLocalKeys else { return }
        // Let the frontmost app receive physical key events; transfer back to
        // Carbon only after both the application and its menu have lost focus.
        if useLocalKeys { registry.suspendBindings() } else { register() }
    }

    func localAction(for event: NSEvent) -> ShortcutAction? {
        guard running, recording == nil, event.type == .keyDown else { return nil }
        let chord = KeyChord(keyCode: event.keyCode, flags: event.modifierFlags)
        return chords.first { $0.value == chord && !failures.contains($0.key) }?.key
    }

    @discardableResult
    func consumeLocal(_ event: NSEvent) -> Bool {
        guard running, recording == nil else { return false }
        // Events delivered directly to a frontmost KitPetch control can
        // bypass Carbon. Reserve only plain Escape for the active operation.
        if let escape, event.type == .keyDown, event.keyCode == kVK_Escape,
           event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
            if !event.isARepeat { escape() }
            return true
        }
        if event.type == .systemDefined, let ref = event.eventRef,
           let carbon = registry as? CarbonHotKeyRegistry {
            return carbon.receive(EventRef(ref))
        }
        guard let action = localAction(for: event) else { return false }
        if !event.isARepeat { invoke(action) }
        return true
    }

    private func invoke(_ action: ShortcutAction) {
        foreground?.dismissMenu()
        onAction?(action)
    }

    func record(_ command: ShortcutAction) {
        guard let window = NSApp.keyWindow else { return }
        let previous = recording
        endRecording()
        feedback = nil
        guard previous != command else { register(); return }
        // Suspend our own global combinations so the recorder can detect duplicates locally.
        registry.stop()
        recording = command
        recordingWindow = window
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let command = self.recording,
                  let window = self.recordingWindow, window.isKeyWindow, window === event.window
            else { return event }
            if event.isARepeat { return nil }
            if event.keyCode == kVK_Escape || event.keyCode == kVK_Tab {
                self.cancelRecording()
                return event.keyCode == kVK_Tab ? event : nil
            }
            let chord = KeyChord(keyCode: event.keyCode, flags: event.modifierFlags)
            self.endRecording()
            self.assign(chord, to: command)
            return nil
        }
        if monitor == nil {
            cancelRecording()
            feedback = "暂时无法录入快捷键，请重试。"
        }
    }

    func assign(_ chord: KeyChord, to action: ShortcutAction) {
        if !chord.valid {
            feedback = "请按住至少两个修饰键，再按一个字母或数字键。"
            register()
            return
        }
        if let duplicate = chords.first(where: { $0.key != action && $0.value == chord }) {
            feedback = "\(chord.label) 已用于\(duplicate.key.title)，请选择其他组合。"
            register()
            return
        }
        var candidate = chords
        candidate[action] = chord
        apply(candidate)
    }

    func clearOptionalShortcut(_ action: ShortcutAction) {
        guard action.standard == nil, chords[action] != nil else { return }
        endRecording()
        var candidate = chords
        candidate[action] = nil
        apply(candidate)
    }

    func canReset(_ action: ShortcutAction) -> Bool {
        chords[action] != action.standard
    }

    func reset(_ action: ShortcutAction) {
        guard canReset(action) else { return }
        endRecording()
        // Check both user-defined duplicates and system reservations as usual.
        if let chord = action.standard { assign(chord, to: action) }
        else { clearOptionalShortcut(action) }
    }

    func observeWake(in center: NotificationCenter, active: @escaping () -> Bool,
                     didRefresh: @escaping () -> Void) {
        let wake = [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
                    NSWorkspace.sessionDidBecomeActiveNotification]
        // One unlock may emit all three notifications. Sample activation only
        // after the burst, when the destination application has settled.
        wakeObservation = Publishers.MergeMany(wake.map { center.publisher(for: $0) })
            .debounce(for: .milliseconds(350), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.running else { return }
                self.refreshAfterWake(active: active())
                didRefresh()
            }
    }

    func refreshAfterWake(active: Bool) {
        guard running else { return }
        appActive = active
        register()
    }

    func reset() {
        endRecording()
        apply(Self.standard)
    }

    private func apply(_ candidate: [ShortcutAction: KeyChord]) {
        let previous = chords
        chords = Self.upgraded(candidate)
        register()
        if let failed = ShortcutAction.allCases.first(where: { failures.contains($0) && candidate[$0] != previous[$0] }) {
            feedback = "\(label(failed)) 已被占用或无法注册，已保留原来的快捷键。"
            chords = previous
            register()
            return
        }
        feedback = nil
        if let data = try? JSONEncoder().encode(chords) { defaults.set(data, forKey: Self.storageKey) }
    }

    func lostFocus(_ window: NSWindow) {
        if recordingWindow === window { cancelRecording() }
    }

    func cancelRecording() {
        guard recording != nil else { return }
        endRecording()
        register()
    }

    private func endRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recordingWindow = nil
        recording = nil
    }
}

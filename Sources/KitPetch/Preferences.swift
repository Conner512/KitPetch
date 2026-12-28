import SwiftUI
import AppKit

enum KP {
    static func color(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let c = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(c >> 16) / 255, green: CGFloat((c >> 8) & 255) / 255,
                           blue: CGFloat(c & 255) / 255, alpha: 1)
        })
    }
    static let accent = color(0x006DEB, 0x469EFF)
    static let background = color(0xF7F8FA, 0x1B202B)
    static let sidebar = color(0xE9EDF5, 0x22252C)
    static let card = color(0xFFFFFF, 0x282F3C)
    static let canvas = color(0xE1E7EE, 0x10141C)
    static let line = color(0xDDE1E7, 0x475060)
    static let muted = color(0x535F71, 0xC3CDDC)
    static let highlight = color(0xE6F0FF, 0x1D395C)
    static let selection = color(0x0075F6, 0x0069DB)
    static let keyFace = color(0xF0F1F4, 0x373F4C)
    static let glass = color(0xF5F7FE, 0x242832)
}

enum Appearance: String, CaseIterable, Codable {
    case system = "跟随系统", light = "浅色", dark = "深色"
    var value: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

enum ImageAction { case copy, save, pin }

enum PreviewTiming {
    static let defaultSeconds = 60
    static let presets = [3, 5, 8, 10, 15, 30, defaultSeconds, 120, 300, 0]
    static let allowed = 1...3600

    static func label(_ seconds: Int) -> String {
        if seconds == 0 { return "手动关闭" }
        let m = seconds / 60, s = seconds % 60
        if m == 0 { return "\(s) 秒" }
        return s == 0 ? "\(m) 分钟" : "\(m) 分 \(s) 秒"
    }

    static func parse(_ text: String) -> Int? {
        guard let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)), allowed.contains(value) else { return nil }
        return value
    }
}

enum PasteDestination: String, Codable {
    case activeApp, clipboard
}

enum PlaybackSource: String, Codable, CaseIterable {
    case system, appleMusic

    var title: String {
        switch self {
        case .system: "跟随系统"
        case .appleMusic: "仅 Apple Music"
        }
    }
}

enum RecordingFormat: String, CaseIterable, Codable {
    case gif, mp4, mov
    var title: String { rawValue.uppercased() }
    var durationLimit: Int { self == .gif ? 30 : 600 }
}

struct Preferences: Codable, Equatable {
    var onboarded = false
    var history = true {
        didSet { if !history { paused = false } }
    }
    // Keep the legacy pause bit so older installs also fail closed on downgrade.
    var paused = false {
        didSet { resumeDate = nil }
    }
    private var resumeDate: Date?
    var historyPause: HistoryPause {
        get { paused ? resumeDate.map(HistoryPause.until) ?? .indefinitely : .recording }
        set {
            paused = newValue != .recording
            if case .until(let date) = newValue { resumeDate = date }
        }
    }
    var autoCopy = true
    private var storedMenu: MenuPreferences?
    var menu: MenuPreferences {
        get { storedMenu ?? MenuPreferences() }
        set { storedMenu = newValue }
    }
    private var storedAssistant: AssistantPreferences?
    var assistant: AssistantPreferences {
        get { storedAssistant ?? AssistantPreferences() }
        set { storedAssistant = newValue }
    }
    private var storedComparison: ComparisonPolicy?
    var comparison: ComparisonPolicy {
        get { storedComparison ?? ComparisonPolicy() }
        set { storedComparison = newValue }
    }
    var showPreview = true
    private var storedDesktopIconsDuringCapture: Bool?
    var showDesktopIconsDuringCapture: Bool {
        get { storedDesktopIconsDuringCapture ?? true }
        set { storedDesktopIconsDuringCapture = newValue }
    }
    var previewSeconds = PreviewTiming.defaultSeconds
    // Optional so V0.1.0 payloads still decode without losing unrelated settings.
    var previewTimingVersion: Int? = 1
    var previewOnLeft = false
    var autoSave = false
    var folder: String?
    private var storedStillFormat: StillFormat?
    private var storedVideoFormat: RecordingFormat?
    private var storedRecordingPlacement: String?
    var recordingPlacement: RecordingPlacement {
        get { storedRecordingPlacement.flatMap(RecordingPlacement.init(rawValue:)) ?? .automatic }
        set { storedRecordingPlacement = newValue.rawValue }
    }
    // Earlier preferences have no window styling. Keep the new group optional
    // so upgrades preserve capture, clipboard and exclusion preferences.
    private var storedWindowCaptureStyle: WindowCaptureStyle?
    var windowCaptureStyle: WindowCaptureStyle {
        get { storedWindowCaptureStyle ?? WindowCaptureStyle() }
        set { storedWindowCaptureStyle = newValue }
    }
    var stillFormat: StillFormat {
        get { storedStillFormat ?? .png }
        set { storedStillFormat = newValue }
    }
    var videoFormat: RecordingFormat {
        get { storedVideoFormat == .mov ? .mov : .mp4 }
        set { if newValue != .gif { storedVideoFormat = newValue } }
    }
    // Zero means no age limit. Older preferences stored two retention
    // periods and a mode flag. Only their active value is migrated.
    private var retentionDays: Int?
    private var savedDestination: PasteDestination?
    // Optional backing keeps all 0.1.x settings intact on upgrade.
    private var savedStorageLimitMB: Int?

    var storageLimitMB: Int {
        get {
            guard let value = savedStorageLimitMB, HistoryStore.validLimitMB.contains(value)
            else { return HistoryStore.defaultLimitMB }
            return value
        }
        set {
            guard HistoryStore.validLimitMB.contains(newValue) else { return }
            savedStorageLimitMB = newValue
        }
    }

    // Optional backing keeps upgrade paths from earlier preferences intact.
    private var imageTextEnabled: Bool?
    private var trayEnabled: Bool?
    private var musicEnabled: Bool?
    private var hideIslandWhenCapturing: Bool?
    // Keep the on/off state independent. Older preferences omit this key,
    // and an unknown mode must not invalidate the rest of the settings.
    private var storedPlaybackSource: String?
    var recognizeImages: Bool {
        get { imageTextEnabled ?? true }
        set { imageTextEnabled = newValue }
    }
    var fileTray: Bool {
        get { trayEnabled ?? true }
        set { trayEnabled = newValue }
    }
    var musicControls: Bool {
        get { musicEnabled ?? true }
        set { musicEnabled = newValue }
    }
    var hideIslandDuringCapture: Bool {
        get { hideIslandWhenCapturing ?? false }
        set { hideIslandWhenCapturing = newValue }
    }
    var playbackSource: PlaybackSource {
        get { storedPlaybackSource.flatMap(PlaybackSource.init(rawValue:)) ?? .system }
        set { storedPlaybackSource = newValue.rawValue }
    }
    var appearance = Appearance.system
    var pasteExplained = false
    var excluded: Set<String> = [
        "com.apple.Passwords", "com.1password.1password", "com.agilebits.onepassword7",
        "com.bitwarden.desktop", "org.keepassxc.keepassxc"
    ]

    var recording: Bool { onboarded && history && !paused }
    mutating func completeOnboarding(history: Bool) {
        self.history = history
        paused = false
        onboarded = true
    }

    var pasteDestination: PasteDestination {
        get { savedDestination ?? .activeApp }
        set { savedDestination = newValue }
    }

    static let defaultRetentionDays = 30

    var days: Int {
        guard let value = retentionDays else { return Self.defaultRetentionDays }
        return value == 0 ? 0 : min(365, max(1, value))
    }

    mutating func setRetention(days: Int) {
        retentionDays = days == 0 ? 0 : min(365, max(1, days))
    }

    // Decode legacy keys once, without emitting them in new preference files.
    private struct LegacyRetention: Decodable {
        let pro: Bool
        let freeDays: Int?
        let proDays: Int?
        let keepIndefinitely: Bool?

        var days: Int {
            guard pro else { return min(7, max(1, freeDays ?? 7)) }
            return keepIndefinitely == true ? 0 : min(365, max(1, proDays ?? 30))
        }
    }

    var directory: URL {
        if let folder { return URL(fileURLWithPath: folder, isDirectory: true) }
        let base = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
        return (base ?? FileManager.default.homeDirectoryForCurrentUser).appendingPathComponent("KitPetch", isDirectory: true)
    }

    static func load(_ defaults: UserDefaults) -> Self {
        if let data = defaults.data(forKey: "preferences.v1"),
           var loaded = try? JSONDecoder().decode(Self.self, from: data) {
            var migrated = false
            if loaded.retentionDays == nil, let previous = try? JSONDecoder().decode(LegacyRetention.self, from: data) {
                loaded.setRetention(days: previous.days)
                migrated = true
            }
            // The previous UI stored no indication of whether 5 was selected explicitly.
            if loaded.previewTimingVersion == nil {
                if loaded.previewSeconds == 5 { loaded.previewSeconds = PreviewTiming.defaultSeconds }
                loaded.previewTimingVersion = 1
                migrated = true
            }
            if loaded.previewSeconds != 0 && !PreviewTiming.allowed.contains(loaded.previewSeconds) {
                loaded.previewSeconds = PreviewTiming.defaultSeconds
            }
            if (!loaded.history && loaded.paused) || loaded.historyPause.expired(at: .now) {
                loaded.historyPause = .recording
                migrated = true
            }
            if migrated { loaded.save(defaults) }
            return loaded
        }
        return Self()
    }
    func save(_ defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: "preferences.v1") }
    }
}

struct ShotReference {
    var recordID: UUID?
    let sessionID: UUID
    let capturedAt: Date
    let restriction: ShotRestriction?
    var excluded: Bool { restriction != nil }
    var pinID: UUID { recordID ?? sessionID }
    init(id: UUID?, excluded: Bool = false, restriction: ShotRestriction? = nil,
         sessionID: UUID = UUID(), capturedAt: Date = Date()) {
        self.recordID = id
        self.restriction = restriction ?? (excluded ? ShotRestriction(.unknown) : nil)
        self.sessionID = sessionID
        self.capturedAt = capturedAt
    }
}

enum ShotCopyStatus: String {
    case recorded = "已复制"
    case disabled = "已复制 · 历史已关闭"
    case paused = "已复制 · 记录已暂停"
    case excluded = "已复制 · 来源应用已排除"
    case failed = "已复制 · 历史保存失败"

    init(recordID: UUID?, excluded: Bool, preferences: Preferences) {
        if recordID != nil { self = .recorded }
        else if !preferences.onboarded || !preferences.history { self = .disabled }
        else if preferences.paused { self = .paused }
        else if excluded { self = .excluded }
        else { self = .failed }
    }
}

/// A fresh screenshot is recorded only after an explicit or automatic copy.
/// Edits of an existing record replace it even when recording has been paused.
struct ShotHistory {
    let store: HistoryStore
    var preserving: UUID? = nil

    @discardableResult
    func commit(_ reference: ShotReference, png: Data, copied: Bool, recording: Bool) -> UUID? {
        if let id = reference.recordID {
            return store.replaceImage(id: id, png: png) ? id : nil
        }
        guard copied, recording, !reference.excluded else { return nil }
        return store.add(.image(png), source: "KitPetch", preserving: preserving)
    }
}

extension NSImage {
    func outputPNG() -> Data? {
        StillFormat.losslessPNG(from: self)
    }
}

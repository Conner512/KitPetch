import Foundation

struct ComparisonPolicy: Codable, Equatable, Sendable {
    enum SavingRule: String, Sendable { case system, custom }

    var enabled = false
    var customDays: Int?
    var customLimitMB: Int?
    // Version 0.5.0 only stored per-field overrides. Retain these even
    // while the system rule is active so toggling back is lossless.
    private(set) var storedSavingRule: String?

    private var validDays: Int? {
        customDays.flatMap { (0...365).contains($0) ? $0 : nil }
    }

    private var validLimit: Int? {
        customLimitMB.flatMap { HistoryStore.validLimitMB.contains($0) ? $0 : nil }
    }

    var savingRule: SavingRule {
        if let rule = storedSavingRule.flatMap(SavingRule.init(rawValue:)) { return rule }
        return validDays != nil || validLimit != nil ? .custom : .system
    }

    func selecting(_ rule: SavingRule, in prefs: Preferences) -> Self {
        var result = self
        if rule == .custom {
            // Pin both effective values on explicit opt-in. A migrated
            // single-field override keeps its previous policy until then.
            result.customDays = validDays ?? days(prefs)
            result.customLimitMB = validLimit ?? limitMB(prefs)
        }
        result.storedSavingRule = rule.rawValue
        return result
    }

    func days(_ prefs: Preferences) -> Int {
        if savingRule == .custom, let validDays { return validDays }
        return prefs.autoCopy ? prefs.days : 1
    }

    func limitMB(_ prefs: Preferences) -> Int {
        if savingRule == .custom, let validLimit { return validLimit }
        return prefs.autoCopy ? prefs.storageLimitMB : HistoryStore.defaultLimitMB
    }
}

struct ComparisonRules: Equatable, Sendable {
    let enabled: Bool
    let days: Int
    let limit: Int
    let excluded: Set<String>

    init(_ preferences: Preferences) {
        let policy = preferences.comparison
        enabled = policy.enabled
        days = policy.days(preferences)
        limit = HistoryStore.bytes(forMB: policy.limitMB(preferences)) ?? HistoryStore.defaultByteLimit
        excluded = Set(preferences.excluded.map { $0.lowercased() })
    }

    func allows(source: String?) -> Bool {
        enabled && !excluded.contains((source ?? "").lowercased())
            && !excluded.contains((Bundle.main.bundleIdentifier ?? "com.conner.kitpetch").lowercased())
    }
}

/// Pixel coordinates are top-left based. p(old) = scale * q(current) + offset.
struct ComparisonAlignment: Equatable, Sendable {
    let scale: CGFloat
    let offset: CGPoint
    let overlap: CGRect
}

struct ComparisonCandidate: Identifiable, Equatable, Sendable {
    let id: UUID
    let date: Date
    let width: Int
    let height: Int
}

import AppKit

/// Exists only for the lifetime of a preview/editor. Never store window titles,
/// screenshots of the filtered desktop, or excluded app IDs in either history.
struct ShotRestriction: Equatable {
    enum Reason { case kitPetch, window, unknownWindow, changed, uncertain, scrollTarget, scrollOverlap, unknown }

    let reason: Reason
    let applications: Set<String>
    var supplement = false

    init(_ reason: Reason, _ applications: Set<String> = []) {
        self.reason = reason
        self.applications = applications
    }

    func explanation(name: (String) -> String?) -> String {
        let names = applications.sorted().map { name($0) ?? $0 }
        let apps = names.prefix(3).map { "「\($0)」" }.joined(separator: "、")
            + (names.count > 3 ? "等 \(names.count) 个应用" : "")
        let subject = supplement ? "补截画面" : "截图"
        switch reason {
        case .kitPetch: return "KitPetch 在「隐私与权限」的排除列表中，截图对照已停用。"
        case .unknownWindow: return "无法确认所选窗口的来源应用，本次无法对照。"
        case .window: return "\(subject)来自已排除的\(apps)，无法对照。"
        case .changed: return "\(subject)与已排除的\(apps)重叠，过滤后画面有变化，已暂停本次对照。"
        case .uncertain: return "未能确认\(subject)是否包含已排除的\(apps)，本次无法对照。"
        case .scrollTarget: return "滚动窗口来自已排除的\(apps)，无法对照。"
        case .scrollOverlap: return "滚动选区与已排除的\(apps)重叠，无法确认全程遮挡，本次无法对照。"
        case .unknown: return "截图来源已被隐私设置排除，无法对照这张截图。"
        }
    }

    @MainActor var message: String {
        explanation { id in
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: id).first?.localizedName {
                return app
            }
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return nil }
            return (FileManager.default.displayName(atPath: url.path) as NSString).deletingPathExtension
        }
    }
}

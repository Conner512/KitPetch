import Foundation

/// Resolve user-facing text independently of the stored source, filename,
/// template name and search key. Presentation never rewrites those values.
struct HistoryLabels {
    let chinese: Bool

    init(_ locale: Locale) {
        chinese = locale.language.languageCode?.identifier == "zh"
    }

    func callAsFunction(_ zh: String, _ en: String) -> String { chinese ? zh : en }

    func filter(_ filter: HistoryFilter?) -> String {
        guard let filter else { return self("收藏", "Favorites") }
        if chinese { return filter.rawValue }
        switch filter {
        case .all: return "All"
        case .text: return "Text"
        case .image: return "Images"
        case .file: return "Files"
        case .video: return "Videos"
        }
    }

    func pause(_ command: HistoryPauseCommand) -> String {
        if chinese { return command.rawValue }
        switch command {
        case .resume: return "Resume History"
        case .fifteen: return "Pause for 15 Minutes"
        case .custom: return "Pause for…"
        case .indefinite: return "Pause Indefinitely"
        }
    }

    func source(_ raw: String) -> String {
        let value = ClipboardSource.displayLabel(raw)
        if chinese { return value }
        switch value {
        case "来源未知": return "Unknown source"
        case "访达": return "Finder"
        case "截屏": return "Screenshot"
        default:
            let prefix = "前台 · "
            return value.hasPrefix(prefix) ? "Frontmost · " + value.dropFirst(prefix.count) : value
        }
    }

    func age(_ date: Date, now: Date) -> String {
        let minutes = max(0, Int(now.timeIntervalSince(date) / 60))
        if minutes == 0 { return self("刚刚", "Now") }
        if minutes < 60 { return self("\(minutes) 分钟前", "\(minutes)m ago") }
        if minutes < 1440 { return self("\(minutes / 60) 小时前", "\(minutes / 60)h ago") }
        return self("\(minutes / 1440) 天前", "\(minutes / 1440)d ago")
    }

    func preview(_ item: ClipRecord, in store: HistoryStore) -> String {
        if chinese { return HistoryAction.previewTitle(for: item, in: store) }
        guard item.isFile else { return "Preview" }
        if store.ownsRecording(item.id) { return "Play Recording" }
        return HistoryRecording.supportsPlayback(item, in: store) ? "Play" : "View Location"
    }
}

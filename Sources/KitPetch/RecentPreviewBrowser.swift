import AppKit
import SwiftUI

enum RecentPreviewScope: String, CaseIterable {
    case five = "最近 5 项", ten = "最近 10 项", twenty = "最近 20 项"
    case today = "今天", threeDays = "近 3 天", sevenDays = "近 7 天"

    var days: Int? {
        switch self {
        case .today: 1
        case .threeDays: 3
        case .sevenDays: 7
        default: nil
        }
    }

    func filter(_ items: [RecentPreviews.Item], now: Date, calendar: Calendar) -> [RecentPreviews.Item] {
        if let days {
            let today = calendar.startOfDay(for: now)
            guard let start = calendar.date(byAdding: .day, value: 1 - days, to: today),
                  let end = calendar.date(byAdding: .day, value: 1, to: today) else { return [] }
            return items.filter { start <= $0.reference.capturedAt && $0.reference.capturedAt < end }
        }
        return Array(items.prefix(self == .five ? 5 : self == .ten ? 10 : 20))
    }
}

/// A picker is a snapshot. Changing the scope never renumbers a selection
/// or causes a clipboard write. Validation runs again when restoring.
@MainActor
final class RecentPreviewBrowser: ObservableObject {
    struct Group: Identifiable {
        let id: Date
        let title: String?
        let items: [RecentPreviews.Item]
    }

    static let limit = 5
    let options: [RecentPreviews.Item]
    private let now: Date
    private let calendar: Calendar
    private let dateFormatter: DateFormatter
    private let timeFormatter: DateFormatter
    @Published private(set) var scope: RecentPreviewScope
    @Published private(set) var selecting = false
    @Published private(set) var selection: Set<UUID> = []
    private(set) var visible: [RecentPreviews.Item] = []
    private(set) var groups: [Group] = []
    var rangeChanged: (() -> Void)?

    init(options: [RecentPreviews.Item], scope: RecentPreviewScope = .five,
         now: Date = Date(), calendar: Calendar = .current) {
        self.options = options
        self.now = now
        self.calendar = calendar
        self.scope = scope
        func formatter(_ format: String) -> DateFormatter {
            let result = DateFormatter()
            result.locale = Locale(identifier: "zh_CN")
            result.calendar = calendar
            result.timeZone = calendar.timeZone
            result.dateFormat = format
            return result
        }
        dateFormatter = formatter("M月d日")
        timeFormatter = formatter("HH:mm")
        reloadGroups()
    }

    private func dateLabel(_ date: Date) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return "今天" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now)),
           calendar.isDate(date, inSameDayAs: yesterday) { return "昨天" }
        return dateFormatter.string(from: date)
    }

    func timestamp(_ item: RecentPreviews.Item) -> String {
        let date = item.reference.capturedAt
        let time = timeFormatter.string(from: date)
        return scope.days == nil && !calendar.isDate(date, inSameDayAs: now) ? "\(dateLabel(date)) \(time)" : time
    }

    private func reloadGroups() {
        visible = scope.filter(options, now: now, calendar: calendar)
        if scope.days == nil {
            groups = visible.isEmpty ? [] : [Group(id: now, title: nil, items: visible)]
        } else {
            let byDay = Dictionary(grouping: visible) { calendar.startOfDay(for: $0.reference.capturedAt) }
            groups = byDay.keys.sorted(by: >).map { Group(id: $0, title: dateLabel($0), items: byDay[$0] ?? []) }
        }
    }

    func setScope(_ value: RecentPreviewScope) {
        guard value != scope else { return }
        scope = value
        reloadGroups()
        rangeChanged?()
    }

    func toggleSelectionMode() {
        selecting.toggle()
        selection.removeAll()
    }

    func clear() { selection.removeAll() }
    func remove(_ item: RecentPreviews.Item) { selection.remove(item.id) }

    var confirmation: RecentPreviews.Choice? {
        selecting && !selection.isEmpty ? .multiple(selection) : nil
    }

    @discardableResult
    func activate(_ item: RecentPreviews.Item, extending: Bool = false) -> RecentPreviews.Choice? {
        guard visible.contains(where: { $0.id == item.id }) else { return nil }
        guard selecting || extending else { return .only(item.id) }
        if !selecting { selecting = true }
        if selection.contains(item.id) { selection.remove(item.id) }
        else if selection.count < Self.limit { selection.insert(item.id) }
        return nil
    }

    func resolve(_ choice: RecentPreviews.Choice) -> RecentPreviews.Choice? {
        if case .first(let number) = choice {
            guard !selecting, !visible.isEmpty, (1...Self.limit).contains(number) else { return nil }
            return .multiple(Set(visible.prefix(number).map(\.id)))
        }
        return choice
    }
}

enum RecentPreviewLayout {
    static let inset: CGFloat = 20
    static let spacing: CGFloat = 14
    static let tileWidth: CGFloat = 216
    static let header: CGFloat = 64
    static let footer: CGFloat = 58
    static let dayHeader: CGFloat = 34

    static func columns(width: CGFloat, largestGroup: Int, total: Int) -> Int {
        let available = width - 2 * inset + spacing
        // Do not reserve a fifth column if no date needs one. Keep a
        // reasonable aspect ratio when only one day has a single result.
        return max(1, min(total, max(3, largestGroup), 5, Int(available / (196 + spacing))))
    }

    static func tileHeight(width: CGFloat, columns: Int) -> CGFloat {
        let tile = (width - 2 * inset + spacing) / CGFloat(columns) - spacing
        return min(172, max(120, (tile * 0.65).rounded())) + 30
    }

    @MainActor static func frame(for browser: RecentPreviewBrowser, in visible: CGRect) -> CGRect {
        frame(for: browser.options.count, groups: browser.groups.map { $0.items.count },
              dated: browser.scope.days != nil, in: visible)
    }

    static func frame(for count: Int, in visible: CGRect) -> CGRect {
        frame(for: count, groups: count > 0 ? [count] : [], dated: false, in: visible)
    }

    private static func frame(for count: Int, groups: [Int], dated: Bool, in visible: CGRect) -> CGRect {
        let area = visible.insetBy(dx: 12, dy: 12)
        let slots = CGFloat(min(5, max(1, count)))
        let width = min(area.width, max(460, slots * (tileWidth + spacing) - spacing + 2 * inset))
        let columns = columns(width: width, largestGroup: groups.max() ?? 0, total: count)
        let rows = groups.reduce(0) { $0 + ($1 + columns - 1) / columns }
        let content = CGFloat(rows) * tileHeight(width: width, columns: columns)
            + CGFloat(max(0, rows - 1)) * spacing + (dated ? CGFloat(groups.count) * dayHeader : 0)
        let height = min(area.height, 700, header + max(128, content) + footer)
        return CGRect(x: (area.midX - width / 2).rounded(), y: (area.midY - height / 2).rounded(),
                      width: width, height: height)
    }
}

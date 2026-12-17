import Foundation

/// A draft contains only versioned references. Its order never depends on
/// the current search, category, or the history's presentation order.
struct HistoryTextSelection: Equatable {
    private(set) var records: [ClipRecord] = []

    init() {}

    private static func eligible(_ item: ClipRecord) -> Bool {
        item.isText && !item.isTemplate
    }

    init?(validating items: [ClipRecord]) {
        guard !items.isEmpty, items.allSatisfy(Self.eligible),
              Set(items.map(\.id)).count == items.count else { return nil }
        records = items
    }

    func position(of item: ClipRecord) -> Int? {
        records.firstIndex(of: item).map { $0 + 1 }
    }

    @discardableResult
    mutating func toggle(_ item: ClipRecord, in store: HistoryStore) -> Bool {
        guard Self.eligible(item), store.isCurrentAndAccessible(item) else { return false }
        if let index = records.firstIndex(where: { $0.id == item.id }) {
            guard records[index] == item else { return false }
            records.remove(at: index)
        } else {
            records.append(item)
        }
        return true
    }

    mutating func clear() { records.removeAll() }

    func isValid(in store: HistoryStore) -> Bool {
        records.allSatisfy(store.isCurrentAndAccessible)
    }

    // Resolve whole values, never card previews. A failed read aborts the
    // entire command, even when earlier rows have already been read.
    func text(in store: HistoryStore) -> String? {
        guard !records.isEmpty, isValid(in: store) else { return nil }
        var result = ""
        for (index, item) in records.enumerated() {
            guard case let .text(value)? = store.content(item.id) else { return nil }
            if index > 0 { result.append("\n") }
            result.append(value)
        }
        return isValid(in: store) ? result : nil
    }
}

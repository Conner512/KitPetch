import Foundation

/// Reopen only the existing local history. No directory scans, comparison
/// originals, thumbnail database or second retention policy.
@MainActor
struct RecentPreviewHistory {
    typealias Item = RecentPreviews.Item

    static let latestCount = 20
    static func firstDay(at date: Date = Date(), calendar: Calendar = .current) -> Date {
        let today = calendar.startOfDay(for: date)
        return calendar.date(byAdding: .day, value: -6, to: today) ?? today
    }

    // Keep the exact revision and file identity used by the open picker.
    private var loaded: [UUID: Item] = [:]
    private var forgotten: Set<UUID> = []

    mutating func forget(_ reference: ShotReference) {
        if let recordID = reference.recordID, loaded.removeValue(forKey: recordID) != nil {
            forgotten.insert(recordID)
        }
    }

    mutating func invalidateRecords(unless valid: (ClipRecord) -> Bool) -> Bool {
        let count = loaded.count
        loaded = loaded.filter { $0.value.record.map(valid) == true }
        return count != loaded.count
    }

    func contains(_ item: Item) -> Bool {
        guard let record = item.record else { return false }
        return loaded[record.id]?.id == item.id
    }

    mutating func choices(in store: HistoryStore, since cutoff: Date,
                          excluding excluded: Set<UUID>) -> [Item] {
        var result: [Item] = []
        for record in store.startupPreviewRecords {
            if result.count >= Self.latestCount && record.date < cutoff { break }
            guard !forgotten.contains(record.id), !excluded.contains(record.id),
                  store.isCurrentAndAccessible(record) else { continue }
            if let existing = loaded[record.id] {
                if existing.valid(in: store) { result.append(existing) }
                continue
            }
            let file: PreviewFile?
            let format: RecordingFormat?
            if record.isImage {
                file = nil
                format = nil
            } else {
                // Saved external URLs have no durable file identity. Only
                // KitPetch-owned recordings can be reopened across launches.
                guard let url = store.managedRecordingURL(for: record),
                      let owned = PreviewFile(url),
                      let type = RecordingFormat(rawValue: url.pathExtension.lowercased()) else { continue }
                file = owned
                format = type
            }
            let reference = ShotReference(id: record.id, sessionID: record.id, capturedAt: record.date)
            let item = Item(reference: reference, record: record, file: file,
                            savedImage: nil, format: format, contentRect: nil)
            loaded[record.id] = item
            result.append(item)
        }
        return result
    }
}

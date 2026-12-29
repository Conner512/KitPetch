import AppKit
import Combine
import CryptoKit
import ImageIO
import SQLite3

enum ClipContent: Equatable {
    case text(String)
    case image(Data)     // PNG
    case files([URL])    // ordered local references, never the file contents
}

// Preserve the existing SQLite column and digest prefix for every previous
// installation. The old "image" flag already stores an integer.
fileprivate enum ClipKind: Int {
    case text = 0, image = 1, files = 2

    static func read(_ row: OpaquePointer, column: Int32) throws -> Self {
        guard let kind = Self(rawValue: Int(sqlite3_column_int64(row, column))) else {
            throw StorageFailure()
        }
        return kind
    }
}

/// Cards receive only metadata. File paths, hashes and previews stay out of the index.
struct ClipRecord: Identifiable, Hashable {
    let id: UUID
    let date: Date
    let source: String
    fileprivate let kind: ClipKind
    fileprivate let revision: Int64
    let isVideo: Bool
    let includesGIF: Bool
    let isTemplate: Bool
    var isImage: Bool { kind == .image }
    var isFile: Bool { kind == .files }
    var isText: Bool { kind == .text }
}

// Keep the original video flag and file membership intact. A GIF or a
// selection of GIFs and movies also belongs in Videos, never a mixed document group.
private func containsAnimatedMedia(_ urls: [URL]) -> Bool {
    let others = urls.filter { $0.hasDirectoryPath || $0.pathExtension.lowercased() != "gif" }
    return others.count < urls.count && (others.isEmpty || FileReferences.isVideo(others))
}

/// All callers run on the UI thread. Reads do not write, promote or extend
/// records. Both the panel and any delayed output must recheck the same ID.
final class HistoryStore: ObservableObject {
    /// File length is measured after commit. Metadata, indexes and unused
    /// space account for the balance. Thumbnails only live in memory.
    struct DiskUsage: Equatable {
        let totalBytes: Int64
        let imageBytes: Int64
        let textBytes: Int64
        let fileBytes: Int64
        var overheadBytes: Int64 { totalBytes - imageBytes - textBytes - fileBytes }
    }

    @Published private(set) var records: [ClipRecord] = []
    @Published private(set) var templates: [ClipRecord] = []
    // Only revisions already present on opening the store may backfill a
    // previous session. Newly captured previews use their own live references.
    private(set) var startupPreviewRecords: [ClipRecord] = []
    var onError: ((String) -> Void)? {
        didSet {
            if let deferredError, let onError {
                self.deferredError = nil
                onError(deferredError)
            }
        }
    }

    static let pngLimit = 64 * 1_024 * 1_024
    static let textLimit = 2 * 1_024 * 1_024
    nonisolated private static let bytesPerMB = 1_024 * 1_024
    nonisolated static let defaultLimitMB = 512
    nonisolated static let validLimitMB = 1...(Int.max / bytesPerMB)
    nonisolated static let defaultByteLimit = defaultLimitMB * bytesPerMB
    static let defaultRecordLimit = 10_000

    nonisolated static func bytes(forMB mb: Int) -> Int? {
        guard validLimitMB.contains(mb) else { return nil }
        return mb * bytesPerMB
    }

    /// A confirmation applies to a specific set of revisions in this store.
    struct StoragePlan {
        let mb: Int
        var removalCount: Int { deletions.count }
        fileprivate let generation: UUID
        fileprivate let deletions: [UUID: Int64]
    }

    private let now: () -> Date
    private var byteLimit: Int
    private var generation = UUID()
    private let recordLimit: Int
    private var days: Int?  // nil removes the age limit, never the size or count limits.
    private var database: ClipDatabase?
    private var recordings: [UUID: ManagedRecording] = [:]
    private var recordingBytes: Int64 = 0
    private var payloadBytes: (images: Int64, text: Int64, files: Int64) = (0, 0, 0)
    private var deferredError: String?
    private var position: [UUID: Int] = [:]
    private var oldest: Date?
    private var search: (query: String, ids: Set<UUID>)?
    private var templateIndex = TemplateIndex()
    private let thumbnails = NSCache<NSUUID, NSImage>()
    private let decoder = ThumbnailDecoder()

    init(directory: URL, days: Int, now: @escaping () -> Date = Date.init,
         byteLimit: Int = HistoryStore.defaultByteLimit, recordLimit: Int = HistoryStore.defaultRecordLimit) {
        self.days = Self.clamp(days)
        self.now = now
        self.byteLimit = max(1, byteLimit)
        self.recordLimit = max(1, recordLimit)
        thumbnails.countLimit = 64
        thumbnails.totalCostLimit = 24 * 1_024 * 1_024
        do {
            let db = try ClipDatabase(directory: directory)
            var initial = IndexSnapshot()
            let cleaned = try db.transaction {
                try removeExpired(db)
                try trim(db)
                try db.classifyLegacyFiles()
                initial = try readIndex(db)
            }
            database = db
            publish(initial)
            startupPreviewRecords = initial.rows.filter {
                $0.source == "KitPetch" && ($0.isImage || (initial.recordings[$0.id]?.size ?? 0) > 0)
            }.sorted { $0.date > $1.date }
            if !cleaned { report("部分录制副本暂时无法清理，下次更新历史时将重试。") }
        } catch {
            database = nil
            report("无法打开本机历史记录，请检查存储空间及目录权限。")
        }
    }

    /// File length includes the SQLite index and page overhead, even when empty.
    var diskBytes: Int64? {
        guard let path = database?.path,
              let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              attributes[.type] as? FileAttributeType == .typeRegular else { return nil }
        return (attributes[.size] as? NSNumber).map { $0.int64Value + recordingBytes }
    }

    var diskUsage: DiskUsage? {
        guard let size = diskBytes, size >= payloadBytes.images + payloadBytes.text + payloadBytes.files else { return nil }
        return DiskUsage(totalBytes: size, imageBytes: payloadBytes.images, textBytes: payloadBytes.text,
                         fileBytes: payloadBytes.files)
    }

    private static func clamp(_ days: Int) -> Int? {
        days == 0 ? nil : max(1, min(days, 365))
    }

    private func cutoff(for days: Int?) -> Date? {
        days.map { now().addingTimeInterval(-Double($0) * 86_400) }
    }

    private func isExpired(_ date: Date) -> Bool {
        cutoff(for: days).map { date <= $0 } ?? false
    }

    private func removeExpired(_ db: ClipDatabase) throws {
        guard let cutoff = cutoff(for: days) else { return }
        try db.execute("DELETE FROM clips WHERE created <= ?", [.time(cutoff)])
    }

    // A missing limit is longer than any finite window.
    private func shorterWindow(_ requested: Int?) -> Int? {
        guard let days, let requested else { return self.days ?? requested }
        return min(days, requested)
    }

    /// Preview the same cleanup as configure, using only the in-memory index.
    func expiringCount(days: Int) -> Int {
        let window = shorterWindow(Self.clamp(days))
        guard let cutoff = cutoff(for: window) else { return 0 }
        return records.reduce(0) { $0 + ($1.date <= cutoff ? 1 : 0) }
    }

    func previewStorageLimit(mb: Int) -> StoragePlan? {
        guard let limit = Self.bytes(forMB: mb) else { return nil }
        guard let db = database else {
            report("本机历史记录不可用，请检查存储空间及目录权限。")
            return nil
        }
        do {
            let available = limit - (try db.templateBytes())
            guard available >= 0 else {
                report("上限低于文字收藏的占用，请先移除部分收藏或提高上限。")
                return nil
            }
            let selection = cleanupSelection(limit: available, cutoff: cutoff(for: days))
            return StoragePlan(mb: mb, generation: generation, deletions: try selection.revisions(in: db))
        } catch {
            report("无法预览历史记录清理范围，请重试。")
            return nil
        }
    }

    /// Re-evaluate inside the write transaction. A new copy, edit or expiry
    /// during the confirmation sheet must never expand the authorized set.
    @discardableResult
    func applyStorageLimit(_ plan: StoragePlan) -> Bool {
        guard let limit = Self.bytes(forMB: plan.mb) else { return false }
        return mutate(newLimit: limit) { db in
            let available = limit - (try db.templateBytes())
            guard available >= 0 else { throw StaleStoragePlan() }
            let selection = cleanupSelection(limit: available, cutoff: cutoff(for: days))
            guard plan.generation == generation, try selection.revisions(in: db) == plan.deletions else {
                throw StaleStoragePlan()
            }
            if plan.removalCount > 0 { try selection.delete(in: db) }
        }
    }

    /// The caller confirms shortening. Apply the shorter of the old and new
    /// windows first so an extension cannot revive expired records.
    @discardableResult
    func configure(days: Int) -> Bool {
        let previous = self.days
        let newDays = Self.clamp(days)
        self.days = shorterWindow(newDays)
        guard mutate(removeExpired) else {
            self.days = previous
            return false
        }
        self.days = newDays
        return true
    }

    func purge() {
        guard let oldest, isExpired(oldest) else { return }
        mutate(removeExpired)
    }

    func accessible(_ id: UUID) -> Bool {
        if templateIndex.items[id] != nil { return true }
        guard let index = position[id],
              records.indices.contains(index), records[index].id == id else { return false }
        return !isExpired(records[index].date)
    }

    func isCurrentAndAccessible(_ item: ClipRecord) -> Bool {
        record(item.id) == item
    }

    func record(_ id: UUID) -> ClipRecord? {
        guard accessible(id) else { return nil }
        if let index = position[id] { return records[index] }
        return templateIndex.items[id]
    }

    func content(_ id: UUID) -> ClipContent? {
        guard let item = record(id), let db = database else { return nil }
        do {
            var result: ClipContent?
            let sql = item.isTemplate ? "SELECT 0, payload FROM templates WHERE id = ?" :
                                        "SELECT image, payload FROM clips WHERE id = ?"
            try db.query(sql, [.string(id.uuidString)]) { row in
                guard let bytes = sqlite3_column_blob(row, 1) else { throw StorageFailure() }
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, 1)))
                switch try ClipKind.read(row, column: 0) {
                case .text:
                    guard let string = String(data: data, encoding: .utf8) else { throw StorageFailure() }
                    result = .text(string)
                case .image:
                    result = .image(data)
                case .files:
                    guard let urls = FileReferences.decode(data) else { throw StorageFailure() }
                    if let owned = recordings[id], owned.size > 0 {
                        guard let file = owned.verifiedURL(in: db.recordingsDirectory), urls == [file] else { return }
                    }
                    result = .files(urls)
                }
            }
            return result
        } catch {
            report("无法读取这条历史记录。")
            return nil
        }
    }

    /// Keep a two-megabyte clipping out of SwiftUI's text layout. Read only
    /// the first 1,200 UTF-8 bytes, then trim on a character boundary.
    func textPreview(_ id: UUID) -> String? {
        guard let item = record(id), item.isText, let db = database else { return nil }
        do {
            var result: String?
            let source = item.isTemplate ? "templates" : "clips"
            try db.query("SELECT substr(payload, 1, 1200) FROM \(source) WHERE id = ?",
                         [.string(id.uuidString)]) { row in
                guard let bytes = sqlite3_column_blob(row, 0) else { return }
                let buffer = UnsafeRawBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(row, 0)))
                result = String(String(decoding: buffer, as: UTF8.self).prefix(300))
            }
            return result
        } catch {
            report("无法读取文字预览。")
            return nil
        }
    }

    func thumbnail(_ id: UUID) -> NSImage? {
        guard accessible(id) else { return nil }
        if let cached = thumbnails.object(forKey: id as NSUUID) { return cached }
        guard case let .image(data) = content(id),
              let cg = Self.decode(data) else { return nil }
        return cache(cg, for: id)
    }

    /// A serial decoder loads only one full PNG at a time. An edit, deletion
    /// or expiry while decoding invalidates the result.
    @MainActor
    func loadThumbnail(_ id: UUID) async -> NSImage? {
        guard !Task.isCancelled, accessible(id), let index = position[id],
              let path = database?.path, records[index].isImage else { return nil }
        if let cached = thumbnails.object(forKey: id as NSUUID) { return cached }
        let record = records[index]
        guard let cg = await decoder.load(path: path, record: record),
              !Task.isCancelled, accessible(id), let current = position[id],
              records[current] == record else { return nil }
        return cache(cg, for: id)
    }

    /// An explicitly restored preview needs the full image to support editing
    /// and QR recognition. Reuse the serial reader and the exact SQL revision.
    @MainActor func loadPreviewPixels(_ item: ClipRecord) async -> CGImage? {
        guard !Task.isCancelled, item.isImage, isCurrentAndAccessible(item), let path = database?.path,
              let image = await decoder.pixels(path: path, record: item),
              !Task.isCancelled, isCurrentAndAccessible(item) else { return nil }
        return image
    }

    private actor ThumbnailDecoder {
        func pixels(path: String, record: ClipRecord) -> CGImage? {
            guard !Task.isCancelled, let data = try? read(path: path, record: record) else { return nil }
            return ComparisonPixels.decode(data)
        }

        func load(path: String, record: ClipRecord) -> CGImage? {
            guard !Task.isCancelled else { return nil }
            // Finish the read before decoding so a large thumbnail cannot
            // hold an open read transaction across an edit or clear.
            guard let bytes = try? read(path: path, record: record),
                  !Task.isCancelled else { return nil }
            return HistoryStore.decode(bytes)
        }

        private func read(path: String, record: ClipRecord) throws -> Data? {
            let db = try ClipDatabase(path: path, readOnly: true)
            var data: Data?
            try db.query("SELECT payload FROM clips WHERE seq = ? AND id = ? AND image = 1",
                         [.integer(Int(record.revision)), .string(record.id.uuidString)]) { row in
                if let bytes = sqlite3_column_blob(row, 0) {
                    data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, 0)))
                }
            }
            return data
        }
    }

    private static func decode(_ data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 672,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary)
    }

    private func cache(_ cg: CGImage, for id: UUID) -> NSImage {
        let image = NSImage(cgImage: cg, size: .zero)
        thumbnails.setObject(image, forKey: id as NSUUID, cost: cg.height * cg.bytesPerRow)
        return image
    }

    /// One pass per distinct search, even when SwiftUI asks for each card.
    /// Recheck expiry on every read, including hits in a cached search.
    func matches(_ id: UUID, query: String) -> Bool {
        guard let item = record(id), let db = database else { return false }
        if query.isEmpty { return true }
        if item.isTemplate {
            if templateIndex.search?.query != query {
                do {
                    var ids = Set<UUID>()
                    try db.query("SELECT id, payload FROM templates") { row in
                        let candidate = try ClipDatabase.id(row)
                        if templateIndex.names[candidate]?.localizedStandardContains(query) == true {
                            ids.insert(candidate)
                        } else if let raw = sqlite3_column_blob(row, 1) {
                            let bytes = UnsafeRawBufferPointer(start: raw, count: Int(sqlite3_column_bytes(row, 1)))
                            if String(decoding: bytes, as: UTF8.self).localizedStandardContains(query) {
                                ids.insert(candidate)
                            }
                        }
                    }
                    templateIndex.search = (query, ids)
                } catch {
                    report("无法搜索文字收藏。")
                    return false
                }
            }
            return templateIndex.search?.ids.contains(id) == true
        }
        if item.isImage { return false }
        if search?.query != query {
            do {
                var ids = Set<UUID>()
                try db.query("SELECT id, image, payload FROM clips WHERE image IN (0, 2)") { row in
                    let candidate = try ClipDatabase.id(row)
                    let kind = try ClipKind.read(row, column: 1)
                    guard accessible(candidate), let bytes = sqlite3_column_blob(row, 2) else { return }
                    let length = Int(sqlite3_column_bytes(row, 2))
                    if kind == .files {
                        // Never search the encoded paths: they can reveal private
                        // parent directory names or escaped punctuation.
                        guard let urls = FileReferences.decode(Data(bytes: bytes, count: length)),
                              urls.contains(where: { $0.lastPathComponent.localizedStandardContains(query) })
                        else { return }
                    } else {
                        let utf8 = UnsafeRawBufferPointer(start: bytes, count: length)
                        guard String(decoding: utf8, as: UTF8.self).localizedStandardContains(query) else { return }
                    }
                    ids.insert(candidate)
                }
                search = (query, ids)
            } catch {
                report("无法搜索本机历史记录。")
                return false
            }
        }
        return search?.ids.contains(id) == true
    }

    // Templates are immutable, explicit copies. Keep clipboard payloads in
    // SQLite and keep the UI index free of template bodies.
    private struct TemplateIndex {
        var items: [UUID: ClipRecord] = [:]
        var names: [UUID: String] = [:]
        var bySource: [UUID: UUID] = [:]
        var search: (query: String, ids: Set<UUID>)?
    }

    func templateName(_ id: UUID) -> String? {
        templateIndex.names[id]
    }

    func templateID(for sourceID: UUID) -> UUID? {
        guard accessible(sourceID) else { return nil }
        return templateIndex.bySource[sourceID]
    }

    static func validTemplateName(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 80, !name.contains(where: \.isNewline),
              !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { return nil }
        return name
    }

    private func validatedTemplateName(_ raw: String) -> String? {
        let name = Self.validTemplateName(raw)
        if name == nil { report("收藏名称须为 1 至 80 个字符，不能换行。") }
        return name
    }

    @discardableResult
    func saveTemplate(_ id: UUID, name: String) -> UUID? {
        guard let item = record(id), item.isText, !item.isTemplate else { return nil }
        if let saved = templateID(for: id) {
            return renameTemplate(saved, name: name) ? saved : nil
        }
        guard let name = validatedTemplateName(name) else { return nil }
        let newID = UUID()
        let saved = mutate(checkTemplateBudget: true) { db in
            // Match the source revision inside the same transaction. An open
            // naming panel must not resurrect an expired or removed record.
            try removeExpired(db)
            try db.execute("""
                INSERT INTO templates (id, created, label, digest, payload)
                SELECT ?, ?, ?, digest, payload FROM clips WHERE id = ? AND seq = ? AND image = 0
                """, [.string(newID.uuidString), .time(now()), .string(name),
                      .string(id.uuidString), .integer(Int(item.revision))])
            guard db.changedOneRow else { throw StorageFailure() }
        }
        return saved ? newID : nil
    }

    @discardableResult
    func renameTemplate(_ id: UUID, name: String) -> Bool {
        guard let item = templateIndex.items[id], let name = validatedTemplateName(name) else { return false }
        return mutate(checkTemplateBudget: true) { db in
            try db.execute("UPDATE templates SET label = ?, revision = revision + 1 WHERE id = ? AND revision = ?",
                           [.string(name), .string(id.uuidString), .integer(Int(item.revision))])
            guard db.changedOneRow else { throw StorageFailure() }
        }
    }

    @discardableResult
    func removeTemplate(_ id: UUID) -> Bool {
        guard let item = templateIndex.items[id] else { return false }
        return mutate { db in
            try db.execute("DELETE FROM templates WHERE id = ? AND revision = ?",
                           [.string(id.uuidString), .integer(Int(item.revision))])
            guard db.changedOneRow else { throw StorageFailure() }
        }
    }

    @discardableResult
    func add(_ content: ClipContent, source: String, preserving image: UUID? = nil) -> UUID? {
        write(content, source: source, replacing: nil, preserving: image)
    }

    /// Copying a colour must not evict the image being edited.
    /// Use the normal text index, deduplication and retention transaction.
    func recordEditorText(_ text: String, preserving image: UUID?) {
        _ = write(.text(text), source: "KitPetch", replacing: nil, preserving: image)
    }

    /// Temporary exports are ephemeral. Retain a private clone, or only the
    /// path once the user has saved the result to a destination of their own.
    @discardableResult
    func addRecording(at url: URL, replacing id: UUID? = nil, saved: Bool = false,
                      preserving image: UUID? = nil) -> (id: UUID, url: URL)? {
        guard let db = database else {
            report("本机历史记录不可用，请检查存储空间及目录权限。")
            return nil
        }
        if let id, !accessible(id) || recordings[id] == nil { return nil }
        let folder = db.recordingsDirectory
        do {
            let recording = try ManagedRecording.create(from: url, in: folder, at: now(), limit: byteLimit, saved: saved)
            let file = saved ? url : folder.appendingPathComponent(recording.name, isDirectory: false)
            guard let key = write(.files([file]), source: "KitPetch", replacing: id,
                                  recording: recording, preserving: image) else {
                try? recording.remove(in: folder)
                return nil
            }
            return (key, file)
        } catch ManagedRecording.Failure.tooLarge {
            report("录制文件超出历史容量，未写入历史。")
        } catch {
            report("无法保存录制文件到历史，请检查可用空间及目录权限。")
        }
        return nil
    }

    func managedRecordingURL(for item: ClipRecord) -> URL? {
        guard item.isFile, isCurrentAndAccessible(item), let db = database else { return nil }
        return recordings[item.id]?.verifiedURL(in: db.recordingsDirectory)
    }

    func ownsRecording(_ id: UUID) -> Bool {
        accessible(id) && (recordings[id]?.size ?? 0) > 0
    }

    @discardableResult
    func replaceImage(id: UUID, png: Data) -> Bool {
        guard accessible(id), let index = position[id], records[index].isImage else { return false }
        return write(.image(png), source: records[index].source, replacing: id) != nil
    }

    func delete(_ id: UUID) {
        if templateIndex.items[id] != nil {
            removeTemplate(id)
            return
        }
        mutate { db in
            try db.execute("DELETE FROM clips WHERE id = ?", [.string(id.uuidString)])
        }
    }

    @discardableResult
    func clear() -> Bool {
        mutate { db in try db.execute("DELETE FROM clips") }
    }

    private func write(_ content: ClipContent, source: String, replacing: UUID?,
                       recording: ManagedRecording? = nil, preserving image: UUID? = nil) -> UUID? {
        let bytes: Data
        let kind: ClipKind
        var isVideo = false, includesGIF = false
        switch content {
        case .text(let string):
            guard !string.isEmpty else { return nil }
            guard string.utf8.count <= Self.textLimit else {
                report("文本超过 2 MiB，未写入历史。")
                return nil
            }
            bytes = Data(string.utf8)
            kind = .text
        case .image(let data):
            guard data.count <= Self.pngLimit else {
                report("图片超过 64 MiB，未写入历史。")
                return nil
            }
            guard let src = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetType(src) as String? == "public.png",
                  CGImageSourceGetStatusAtIndex(src, 0) == .statusComplete else {
                report("无法读取 PNG 图片，未写入历史。")
                return nil
            }
            bytes = data
            kind = .image
        case .files(let urls):
            guard let data = FileReferences.encode(urls), !data.isEmpty else {
                report("无法保存文件引用，未写入历史。")
                return nil
            }
            bytes = data
            kind = .files
            isVideo = FileReferences.isVideo(urls)
            includesGIF = containsAnimatedMedia(urls)
        }
        guard bytes.count <= byteLimit - (recording?.size ?? 0) else {
            report("内容超出历史容量，未写入历史。")
            return nil
        }

        var hasher = SHA256()
        hasher.update(data: Data([UInt8(kind.rawValue)]))
        hasher.update(data: bytes)
        let digest = Data(hasher.finalize())
        var id = replacing ?? UUID()
        let saved = mutate(preserving: image) { db in
            try removeExpired(db)
            if let replacing, recording != nil {
                var current = false
                try db.query("SELECT seq FROM clips JOIN recordings USING (digest) WHERE id = ?",
                             [.string(replacing.uuidString)]) { row in
                    if let index = position[replacing] {
                        current = records[index].revision == sqlite3_column_int64(row, 0)
                    }
                }
                guard current else { throw StorageFailure() }
            }
            if replacing == nil {
                try db.query("SELECT id FROM clips WHERE digest = ?", [.blob(digest)]) { row in
                    id = try ClipDatabase.id(row)
                }
            }
            // REPLACE also resolves an edit whose flattened image equals some
            // other record, without keeping a second copy of either payload.
            try db.execute("""
                INSERT OR REPLACE INTO clips (id, created, source, image, digest, payload, video, gif_media)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """, [.string(id.uuidString), .time(now()), .string(source.isEmpty ? "来源未知" : source),
                      .integer(kind.rawValue), .blob(digest), .blob(bytes), .integer(isVideo ? 1 : 0),
                      .integer(includesGIF ? 1 : 0)])
            if let recording {
                try db.execute("""
                    INSERT OR REPLACE INTO recordings (digest, name, bytes, inode)
                    VALUES (?, ?, ?, ?)
                    """, [.blob(digest), .string(recording.name), .integer(recording.size), .integer(recording.inode)])
            }
            try trim(db, adding: bytes.count + (recording?.size ?? 0))
        }
        return saved ? id : nil
    }

    private struct StaleStoragePlan: Error {}

    private struct CleanupSelection {
        let predicate: String
        let args: [ClipDatabase.Value]

        func revisions(in db: ClipDatabase) throws -> [UUID: Int64] {
            var result: [UUID: Int64] = [:]
            try db.query("SELECT id, seq FROM clips WHERE " + predicate, args) { row in
                result[try ClipDatabase.id(row)] = sqlite3_column_int64(row, 1)
            }
            return result
        }

        func delete(in db: ClipDatabase) throws {
            try db.execute("DELETE FROM clips WHERE " + predicate, args)
        }
    }

    /// Exclude expired and individually oversized rows before computing the
    /// newest prefix that fits. A single oversized image must not crowd out
    /// all older content when reducing the limit. SQLite reads BLOB lengths
    /// from record headers without decoding the payloads.
    private func cleanupSelection(limit: Int, cutoff: Date?) -> CleanupSelection {
        let expired = cutoff == nil ? "" : "created <= ? OR "
        let current = cutoff == nil ? "" : "created > ? AND "
        let test = """
            \(expired)seq IN (
                SELECT seq FROM clips LEFT JOIN recordings USING (digest)
                WHERE length(payload) + IFNULL(bytes, 0) > ?
            ) OR seq <= (
                SELECT MAX(seq) FROM (
                    SELECT seq, ROW_NUMBER() OVER recent AS n,
                           SUM(length(payload) + IFNULL(bytes, 0)) OVER recent AS total
                    FROM clips LEFT JOIN recordings USING (digest)
                    WHERE \(current)length(payload) + IFNULL(bytes, 0) <= ?
                    WINDOW recent AS (ORDER BY seq DESC)
                ) WHERE n > ? OR total > ?
            )
            """
        let budget: [ClipDatabase.Value] = cutoff.map { [.time($0), .integer(limit)] } ?? [.integer(limit)]
        return CleanupSelection(predicate: test, args: budget + budget + [.integer(recordLimit), .integer(limit)])
    }

    private struct TemplateBudgetExceeded: Error {}

    private func trim(_ db: ClipDatabase, adding: Int = 0) throws {
        let available = max(0, byteLimit - (try db.templateBytes()))
        guard adding <= available else { throw TemplateBudgetExceeded() }
        try cleanupSelection(limit: available, cutoff: nil).delete(in: db)
    }

    private struct EditorImageDisplaced: Error {}

    @discardableResult
    private func mutate(newLimit: Int? = nil, checkTemplateBudget: Bool = false, preserving image: UUID? = nil,
                        _ body: (ClipDatabase) throws -> Void) -> Bool {
        guard let db = database else {
            report("本机历史记录不可用，请检查存储空间及目录权限。")
            return false
        }
        do {
            // A failing index rebuild must roll back any deletions too. Publish
            // both the effective limit and the new index only after COMMIT.
            var snapshot = IndexSnapshot()
            let cleaned = try db.transaction {
                try body(db)
                snapshot = try readIndex(db)
                if let image, snapshot.positions[image] == nil {
                    throw EditorImageDisplaced()
                }
                // Creating or renaming a favourite must not silently delete
                // other clippings to make room for the new copy.
                let bytes = snapshot.bytes
                if checkTemplateBudget && bytes.text + bytes.images + bytes.files > byteLimit {
                    throw TemplateBudgetExceeded()
                }
            }
            if let newLimit { byteLimit = newLimit }
            publish(snapshot)
            if !cleaned { report("部分录制副本暂时无法清理，下次更新历史时将重试。") }
            return true
        } catch is EditorImageDisplaced {
            // Only skip the history entry. The caller keeps its copy or preview.
            return false
        } catch is TemplateBudgetExceeded {
            report("存储空间不足，请移除部分文字收藏、清理历史或提高存储上限。")
            return false
        } catch is StaleStoragePlan {
            report("历史记录已变化，请重新确认存储上限。")
            return false
        } catch {
            report("历史记录更新失败，请检查可用空间及目录权限。")
            return false
        }
    }

    private struct IndexSnapshot {
        var rows: [ClipRecord] = []
        var templates: [ClipRecord] = []
        var templateIndex = TemplateIndex()
        var positions: [UUID: Int] = [:]
        var bytes: (images: Int64, text: Int64, files: Int64) = (0, 0, 0)
        var recordings: [UUID: ManagedRecording] = [:]
        var recordingBytes: Int64 = 0
    }

    private func readIndex(_ db: ClipDatabase) throws -> IndexSnapshot {
        var result = IndexSnapshot()
        result.positions.reserveCapacity(records.count)
        // Aggregate lengths while rebuilding the index without loading payloads.
        try db.query("""
            SELECT clips.id, clips.created, source, image, clips.seq, length(clips.payload),
                   name, bytes, inode, video, templates.id, gif_media
            FROM clips LEFT JOIN recordings USING (digest)
            LEFT JOIN templates USING (digest) ORDER BY clips.seq DESC
            """) { row in
            let id = try ClipDatabase.id(row)
            let date = Date(timeIntervalSince1970: sqlite3_column_double(row, 1))
            let source = String(cString: sqlite3_column_text(row, 2))
            let kind = try ClipKind.read(row, column: 3)
            let size = sqlite3_column_int64(row, 5)
            switch kind {
            case .image: result.bytes.images += size
            case .text:
                result.bytes.text += size
                if let key = sqlite3_column_text(row, 10) {
                    result.templateIndex.bySource[id] = UUID(uuidString: String(cString: key))
                }
            case .files:
                result.bytes.files += size
                if let recording = ClipDatabase.recording(row, column: 6) {
                    result.recordings[id] = recording
                    result.recordingBytes += Int64(recording.size)
                    result.bytes.files += Int64(recording.size)
                }
            }
            guard result.positions.updateValue(result.rows.count, forKey: id) == nil else { throw StorageFailure() }
            result.rows.append(ClipRecord(id: id, date: date, source: source, kind: kind,
                                          revision: sqlite3_column_int64(row, 4),
                                          isVideo: kind == .files && sqlite3_column_int(row, 9) == 1,
                                          includesGIF: kind == .files && sqlite3_column_int(row, 11) == 1,
                                          isTemplate: false))
        }
        result.bytes.text += Int64(try db.templateBytes())
        try db.query("SELECT id, created, revision, label FROM templates ORDER BY rowid DESC") { row in
            let id = try ClipDatabase.id(row)
            guard result.positions[id] == nil, let label = sqlite3_column_text(row, 3) else { throw StorageFailure() }
            let item = ClipRecord(id: id, date: Date(timeIntervalSince1970: sqlite3_column_double(row, 1)),
                                  source: "文字收藏", kind: .text, revision: sqlite3_column_int64(row, 2),
                                  isVideo: false, includesGIF: false, isTemplate: true)
            result.templates.append(item)
            result.templateIndex.items[id] = item
            result.templateIndex.names[id] = String(cString: label)
        }
        return result
    }

    private func publish(_ snapshot: IndexSnapshot) {
        startupPreviewRecords.removeAll { original in
            guard let index = snapshot.positions[original.id] else { return true }
            return snapshot.rows[index] != original
        }
        for previous in records where previous.isImage {
            if let index = snapshot.positions[previous.id], snapshot.rows[index] == previous { continue }
            thumbnails.removeObject(forKey: previous.id as NSUUID)
        }
        search = nil
        oldest = snapshot.rows.map(\.date).min()
        position = snapshot.positions
        payloadBytes = snapshot.bytes
        recordings = snapshot.recordings
        recordingBytes = snapshot.recordingBytes
        generation = UUID()
        templateIndex = snapshot.templateIndex
        if templates != snapshot.templates { templates = snapshot.templates }
        records = snapshot.rows
    }

    private func report(_ message: String) {
        if let onError { onError(message) } else { deferredError = message }
    }
}

private struct StorageFailure: Error {}

/// One database holds the index, reference payloads and recording ownership.
/// DELETE journals disappear at commit. No disk thumbnail or persistent WAL.
private final class ClipDatabase {
    enum Value {
        case string(String), time(Date), integer(Int), blob(Data)
    }
    private let handle: OpaquePointer
    let path: String
    var recordingsDirectory: URL {
        URL(fileURLWithPath: path, isDirectory: false).deletingLastPathComponent()
            .appendingPathComponent("Recordings", isDirectory: true)
    }

    init(path: String, readOnly: Bool) throws {
        var db: OpaquePointer?
        let mode = readOnly ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        guard sqlite3_open_v2(path, &db, mode | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw StorageFailure()
        }
        self.path = path
        handle = db
        sqlite3_busy_timeout(db, 750)
    }

    convenience init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // macOS exposes temporary directories through /var -> /private/var.
        // Resolve parent links before refusing a symlink at the file itself.
        guard let resolved = realpath(directory.path, nil) else { throw StorageFailure() }
        defer { free(resolved) }
        var url = URL(fileURLWithPath: String(cString: resolved)).appendingPathComponent("history.sqlite")
        try self.init(path: url.path, readOnly: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        var policy = URLResourceValues()
        policy.isExcludedFromBackup = true
        try? url.setResourceValues(policy)
        try execute("PRAGMA journal_mode = DELETE")
        try execute("PRAGMA secure_delete = ON")
        try execute("PRAGMA auto_vacuum = FULL")
        try execute("PRAGMA temp_store = MEMORY")
        try execute("""
            CREATE TABLE IF NOT EXISTS clips (
                seq INTEGER PRIMARY KEY, id TEXT NOT NULL UNIQUE, created REAL NOT NULL,
                source TEXT NOT NULL, image INTEGER NOT NULL,
                digest BLOB NOT NULL UNIQUE, payload BLOB NOT NULL, video INTEGER, gif_media INTEGER
            )
            """)
        // Preserve older tables, payloads and digest identities. A repeated
        // Finder copy of the same URL keeps ownership and cost unchanged.
        try execute("""
            CREATE TABLE IF NOT EXISTS recordings (
                digest BLOB PRIMARY KEY, name TEXT NOT NULL, bytes INTEGER NOT NULL, inode INTEGER NOT NULL
            ) WITHOUT ROWID
            """)
        // Separate ownership means age-based purges, count limits and a
        // regular clear never erase an explicitly named template.
        try execute("""
            CREATE TABLE IF NOT EXISTS templates (
                id TEXT NOT NULL PRIMARY KEY, created REAL NOT NULL, revision INTEGER NOT NULL DEFAULT 1,
                label TEXT NOT NULL, digest BLOB NOT NULL UNIQUE, payload BLOB NOT NULL
            )
            """)
    }

    deinit { sqlite3_close(handle) }

    var changedOneRow: Bool { sqlite3_changes(handle) == 1 }

    func templateBytes() throws -> Int {
        var total = 0
        try query("SELECT COALESCE(SUM(length(payload) + length(CAST(label AS BLOB))), 0) FROM templates") { row in
            total = Int(sqlite3_column_int64(row, 0))
        }
        return total
    }

    /// A nullable flag also recognizes rows written by an older KitPetch.
    /// Decode those references once, keeping index rebuilds
    /// independent of the number of paths in each selection.
    func classifyLegacyFiles() throws {
        var columns = Set<String>()
        try query("PRAGMA table_info(clips)") { row in
            columns.insert(String(cString: sqlite3_column_text(row, 1)))
        }
        if !columns.contains("video") { try execute("ALTER TABLE clips ADD COLUMN video INTEGER") }
        if !columns.contains("gif_media") { try execute("ALTER TABLE clips ADD COLUMN gif_media INTEGER") }
        var updates: [(Int, Int, Int)] = []
        try query("SELECT seq, payload FROM clips WHERE image = 2 AND (video IS NULL OR gif_media IS NULL)") { row in
            let length = Int(sqlite3_column_bytes(row, 1))
            var video = false, gif = false
            if length <= FileReferences.maxBytes, let raw = sqlite3_column_blob(row, 1),
               let urls = FileReferences.decode(Data(bytes: raw, count: length)) {
                video = FileReferences.isVideo(urls)
                gif = containsAnimatedMedia(urls)
            }
            updates.append((Int(sqlite3_column_int64(row, 0)), video ? 1 : 0, gif ? 1 : 0))
        }
        for (seq, video, gif) in updates {
            try execute("UPDATE clips SET video = ?, gif_media = ? WHERE seq = ?",
                        [.integer(video), .integer(gif), .integer(seq)])
        }
    }

    static func id(_ row: OpaquePointer) throws -> UUID {
        guard let text = sqlite3_column_text(row, 0), let id = UUID(uuidString: String(cString: text)) else {
            throw StorageFailure()
        }
        return id
    }

    static func recording(_ row: OpaquePointer, column: Int32) -> ManagedRecording? {
        guard let name = sqlite3_column_text(row, column) else { return nil }
        return ManagedRecording(name: String(cString: name),
                                size: Int(sqlite3_column_int64(row, column + 1)),
                                inode: Int(sqlite3_column_int64(row, column + 2)))
    }

    func transaction(_ body: () throws -> Void) throws -> Bool {
        try commit(body)
        // Retain the ownership ledger until after files have been unlinked.
        // A rollback keeps prior recordings intact. A crash or a transient
        // failure during cleanup can be retried on the next write or launch.
        let unused = "WHERE NOT EXISTS (SELECT 1 FROM clips WHERE clips.digest = recordings.digest)"
        do {
            var pending = false
            try query("SELECT 1 FROM recordings " + unused + " LIMIT 1") { _ in pending = true }
            var cleaned = true
            if pending {
                try commit {
                    try query("SELECT name, bytes, inode FROM recordings " + unused) { row in
                        do { try Self.recording(row, column: 0)?.remove(in: recordingsDirectory) }
                        catch { cleaned = false }
                    }
                    if cleaned { try execute("DELETE FROM recordings " + unused) }
                }
            }
            return cleaned
        } catch {
            return false
        }
    }

    private func commit(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try body()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func execute(_ sql: String, _ args: [Value] = []) throws {
        try query(sql, args) { _ in }
    }

    func query(_ sql: String, _ args: [Value] = [], row: (OpaquePointer) throws -> Void) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw StorageFailure() }
        defer { sqlite3_finalize(stmt) }
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self) // SQLITE_TRANSIENT
        for (offset, value) in args.enumerated() {
            let i = Int32(offset + 1)
            let status: Int32
            switch value {
            case .string(let string):
                status = sqlite3_bind_text(stmt, i, string, -1, copy)
            case .time(let date):
                status = sqlite3_bind_double(stmt, i, date.timeIntervalSince1970)
            case .integer(let number):
                status = sqlite3_bind_int64(stmt, i, Int64(number))
            case .blob(let data):
                status = data.withUnsafeBytes { sqlite3_bind_blob(stmt, i, $0.baseAddress, Int32($0.count), copy) }
            }
            guard status == SQLITE_OK else { throw StorageFailure() }
        }
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: try row(stmt)
            case SQLITE_DONE: return
            default: throw StorageFailure()
            }
        }
    }
}

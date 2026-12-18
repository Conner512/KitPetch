import CryptoKit
import Darwin
import Foundation

/// Lossless captures made with and without auto-copy may differ in PNG
/// density or creation time. Retain the exact compressed pixels, dimensions,
/// color profile and palette. Hash the existing data without another decode.
enum ComparisonPNG {
    static func digest(_ data: Data) -> Data? {
        data.withUnsafeBytes { buffer -> Data? in
            guard buffer.count >= 20,
                  buffer.loadUnaligned(as: UInt64.self).bigEndian == 0x89504e470d0a1a0a else { return nil }
            var hash = SHA256()
            var position = 8
            while position <= buffer.count - 12 {
                let length = Int(buffer.loadUnaligned(fromByteOffset: position, as: UInt32.self).bigEndian)
                let type = buffer.loadUnaligned(fromByteOffset: position + 4, as: UInt32.self).bigEndian
                let end = position + length + 12
                guard end <= buffer.count else { return nil }
                // ImageIO records DPI in both pHYs and eXIf. KitPetch writes
                // upright bitmaps with no EXIF orientation transform.
                if type != 0x70485973 && type != 0x74494d45 && type != 0x65584966 { // pHYs, tIME, eXIf
                    hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[position..<end]))
                }
                if type == 0x49454e44 { // IEND
                    return end == buffer.count ? Data(hash.finalize()) : nil
                }
                position = end
            }
            return nil
        }
    }
}

struct ComparisonRecord: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    let date: Date
    let source: String?
    let width: Int
    let height: Int
    let scale: CGFloat
    var expiresAt: Date?
    var contentRect: CGRect? = nil
    var pngDigest: Data? = nil // Missing in earlier manifests.
    var bytes = 0

    fileprivate func newer(than other: Self) -> Bool {
        date == other.date ? id.uuidString > other.id.uuidString : date > other.date
    }
}

/// Called only by the comparison coordinator's serial background queue.
/// An immutable pixels file is [thumbnail][lossless PNG]. A small manifest
/// publishes the entire capture. The separately replaceable descriptor file
/// may be absent after interruption; the original is sufficient to rebuild it.
final class ComparisonStore {
    private enum Failure: LocalizedError {
        case inaccessible, capacity, invalid, stale
        var errorDescription: String? {
            switch self {
            case .inaccessible: return "无法更新截图对照缓存，请检查本机存储空间和目录权限。"
            case .capacity: return "对照缓存容量不足，本次截图未加入缓存。可在「截图对照」中提高上限。"
            case .invalid: return "截图数据不完整，无法加入对照缓存。"
            case .stale: return "这张截图已失效。"
            }
        }
    }

    private struct Manifest: Codable {
        var record: ComparisonRecord
        let imageSize: Int
        let previewSize: Int

        var valid: Bool {
            record.date.timeIntervalSinceReferenceDate.isFinite &&
            (record.expiresAt?.timeIntervalSinceReferenceDate.isFinite ?? true) &&
            record.width > 0 && record.height > 0 && record.scale > 0 && record.scale.isFinite &&
            (1...256 * 1_024 * 1_024).contains(imageSize) &&
            (1...16 * 1_024 * 1_024).contains(previewSize)
        }

        func encoded() throws -> Data {
            // Keep the manifest's length unchanged when setting a finite
            // retention on a previously unlimited record (and vice versa).
            var copy = self
            copy.record.bytes = 0
            copy.record.expiresAt = record.expiresAt ?? .distantFuture
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            guard let data = try? encoder.encode(copy), data.count <= 32_768 else { throw Failure.invalid }
            return data
        }
    }

    private let now: () -> Date
    private let directory: Int32
    private var entries: [UUID: Manifest] = [:]
    private(set) var records: [ComparisonRecord] = []
    private(set) var bytes = 0
    // Retain the sizes of failed unlinks in the budget until space is really recovered.
    private var lengths: [String: Int] = [:]
    private var garbage = Set<String>()
    private static let featureLimit = 16 * 1_024 * 1_024

    init(directory url: URL, now: @escaping () -> Date = Date.init) {
        self.now = now
        let fm = FileManager.default
        try? fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0, fchmod(fd, 0o700) == 0,
              let names = try? fm.contentsOfDirectory(atPath: url.path) else {
            if fd >= 0 { close(fd) }
            directory = -1
            return
        }
        directory = fd
        var cacheURL = url
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try? cacheURL.setResourceValues(flags)
        recover(names)
    }

    deinit { if directory >= 0 { close(directory) } }

    private func recover(_ names: [String]) {
        var ids = Set<UUID>()
        for name in names {
            guard let dot = name.firstIndex(of: "."), let id = UUID(uuidString: String(name[..<dot])),
                  name[..<dot] == id.uuidString,
                  [".meta", ".pixels", ".features", ".part"].contains(String(name[dot...])),
                  let length = size(name), length <= Int.max - bytes else { continue }
            lengths[name] = length
            bytes += length
            ids.insert(id)
        }
        let instant = now()
        for id in ids {
            let key = id.uuidString
            discard(key + ".part")
            guard let size = lengths[key + ".meta"], size <= 32_768,
                  let data = read(key + ".meta"),
                  var entry = try? PropertyListDecoder().decode(Manifest.self, from: data),
                  entry.record.id == id, entry.valid,
                  (entry.record.expiresAt ?? .distantFuture) > instant,
                  lengths[key + ".pixels"] == entry.imageSize + entry.previewSize else {
                discardCapture(id)
                continue
            }
            if entry.record.expiresAt == .distantFuture { entry.record.expiresAt = nil }
            if let length = lengths[key + ".features"], !(1...Self.featureLimit).contains(length) {
                discard(key + ".features")
            }
            entry.record.bytes = size + entry.imageSize + entry.previewSize + (lengths[key + ".features"] ?? 0)
            entries[id] = entry
        }
        records = entries.values.map(\.record).sorted { $0.newer(than: $1) }
    }

    func save(_ record: ComparisonRecord, png: Data, thumbnail: Data, limit: Int,
              featureReserve: Int = 0) throws {
        guard directory >= 0 else { throw Failure.inaccessible }
        var entry = Manifest(record: record, imageSize: png.count, previewSize: thumbnail.count)
        guard entry.valid, entries[record.id] == nil else { throw Failure.invalid }
        entry.record.pngDigest = ComparisonPNG.digest(png)
        guard (record.expiresAt ?? .distantFuture) > now() else { throw Failure.stale }
        let metadata = try entry.encoded()
        entry.record.bytes = metadata.count + png.count + thumbnail.count
        // Near the single-record limit, the coordinator computes descriptors
        // first. Reject the complete record before evicting even one old image.
        guard featureReserve >= 0, featureReserve <= Self.featureLimit, limit >= featureReserve,
              entry.record.bytes <= limit - featureReserve else { throw Failure.capacity }
        let key = record.id.uuidString
        try reserve(entry.record, replacing: 0, limit: limit)
        try write([thumbnail, png], name: key + ".pixels")
        do {
            try write([metadata], name: key + ".part")
            try publish(key, suffix: ".meta")
        } catch {
            discard(key + ".pixels")
            discard(key + ".part")
            throw Failure.inaccessible
        }
        entries[record.id] = entry
        let position = records.firstIndex { record.newer(than: $0) } ?? records.endIndex
        records.insert(entry.record, at: position)
    }

    func saveFeatures(_ data: Data, for id: UUID, limit: Int) throws {
        guard var entry = active(id) else { throw Failure.stale }
        guard (1...Self.featureLimit).contains(data.count) else { throw Failure.invalid }
        let key = id.uuidString
        let previous = entry.record.bytes
        entry.record.bytes += data.count - (lengths[key + ".features"] ?? 0)
        try reserve(entry.record, replacing: previous, limit: limit)
        try write([data], name: key + ".part")
        try publish(key, suffix: ".features")
        replace(entry)
    }

    private func replace(_ entry: Manifest) {
        let id = entry.record.id
        entries[id] = entry
        if let index = records.firstIndex(where: { $0.id == id }) { records[index] = entry.record }
    }

    private func active(_ id: UUID) -> Manifest? {
        guard let entry = entries[id], (entry.record.expiresAt ?? .distantFuture) > now(),
              size(id.uuidString + ".meta") == lengths[id.uuidString + ".meta"],
              size(id.uuidString + ".pixels") == entry.imageSize + entry.previewSize else { return nil }
        return entry
    }

    func hasOriginal(_ id: UUID) -> Bool { active(id) != nil }

    // A query may repair a descriptor in place, but must never trigger
    // quota evictions or alter the published usage snapshot while reading.
    func restoreFeatures(_ data: Data, for id: UUID) throws {
        guard lengths[id.uuidString + ".features"] == data.count, active(id) != nil else { return }
        let key = id.uuidString
        try write([data], name: key + ".part")
        try publish(key, suffix: ".features")
    }

    func features(_ id: UUID) -> Data? {
        guard let length = lengths[id.uuidString + ".features"], (1...Self.featureLimit).contains(length),
              active(id) != nil else { return nil }
        return read(id.uuidString + ".features")
    }

    func thumbnail(_ id: UUID) -> Data? {
        guard let entry = active(id) else { return nil }
        return read(id.uuidString + ".pixels", count: entry.previewSize)
    }

    func original(_ id: UUID) -> Data? {
        guard let entry = active(id) else { return nil }
        return read(id.uuidString + ".pixels", offset: entry.previewSize, count: entry.imageSize)
    }

    /// Preflight the whole insertion before removing anything. A late
    /// feature job cannot evict newer captures just to reinsert an old one.
    private func reserve(_ record: ComparisonRecord, replacing old: Int, limit: Int) throws {
        guard record.bytes <= limit else { throw Failure.capacity }
        retryGarbage()
        let available = limit - record.bytes
        var occupied = bytes - old
        guard occupied > available else { return }
        var victims = Set<UUID>()
        for prior in records.reversed() {
            guard record.newer(than: prior) else { break }
            victims.insert(prior.id)
            occupied -= prior.bytes
            if occupied <= available { break }
        }
        guard occupied <= available else { throw Failure.capacity }
        remove(victims)
        guard bytes - old <= available else { throw Failure.inaccessible }
    }

    func prune(now: Date, limit: Int, excluded: Set<String>) {
        retryGarbage()
        let blocked = Set(excluded.map { $0.lowercased() })
        var victims = Set<UUID>()
        var occupied = bytes
        for record in records where (record.expiresAt ?? .distantFuture) <= now ||
            record.source.map({ blocked.contains($0.lowercased()) }) == true {
            victims.insert(record.id)
            occupied -= record.bytes
        }
        for record in records.reversed() {
            if occupied <= limit { break }
            if victims.contains(record.id) { continue }
            victims.insert(record.id)
            occupied -= record.bytes
        }
        remove(victims)
    }

    func clear() throws {
        guard directory >= 0 else { throw Failure.inaccessible }
        remove(Set(entries.keys))
        retryGarbage()
        if !garbage.isEmpty { throw Failure.inaccessible }
    }

    func discard(_ id: UUID) { remove([id]) }

    func applyRetention(days: Int) throws {
        guard directory >= 0 else { throw Failure.inaccessible }
        guard days >= 0 else { throw Failure.invalid }
        let instant = now()
        for index in records.indices {
            let record = records[index]
            guard (record.expiresAt ?? .distantFuture) > instant, var entry = entries[record.id] else { continue }
            let end = days == 0 ? nil : record.date.addingTimeInterval(TimeInterval(days) * 86_400)
            guard record.expiresAt != end else { continue }
            entry.record.expiresAt = end
            let key = record.id.uuidString
            let metadata = try entry.encoded()
            entry.record.bytes += metadata.count - (lengths[key + ".meta"] ?? 0)
            try write([metadata], name: key + ".part")
            try publish(key, suffix: ".meta")
            entries[record.id] = entry
            records[index] = entry.record
        }
    }

    private func remove(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        records.removeAll { ids.contains($0.id) }
        for id in ids {
            entries[id] = nil
            discardCapture(id)
        }
    }

    private func discardCapture(_ id: UUID) {
        for suffix in [".meta", ".features", ".pixels"] { discard(id.uuidString + suffix) }
    }

    private func retryGarbage() {
        for name in garbage { discard(name) }
    }

    private func discard(_ name: String) {
        guard let length = lengths[name] else { return }
        guard unlinkat(directory, name, 0) == 0 || errno == ENOENT else {
            garbage.insert(name)
            return
        }
        garbage.remove(name)
        lengths[name] = nil
        bytes -= length
    }

    // Every owned name is derived from a UUID. Anchor all operations to the
    // opened directory and never follow a link supplied as a cache entry.
    private func size(_ name: String) -> Int? {
        var info = stat()
        guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else { return nil }
        return Int(info.st_size)
    }

    private func read(_ name: String, offset: Int = 0, count: Int? = nil) -> Data? {
        guard let length = lengths[name] else { return nil }
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        let expected = count ?? length
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == length,
              lseek(fd, off_t(offset), SEEK_SET) == offset,
              let data = try? file.read(upToCount: expected), data.count == expected else { return nil }
        return data
    }

    private func write(_ chunks: [Data], name: String) throws {
        let fd = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.inaccessible }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            for chunk in chunks { try file.write(contentsOf: chunk) }
            try file.close()
        } catch {
            try? file.close()
            if let partial = size(name) {
                lengths[name] = partial
                bytes += partial
                discard(name)
            }
            throw Failure.inaccessible
        }
        let length = chunks.reduce(0) { $0 + $1.count }
        lengths[name] = length
        bytes += length
    }

    private func publish(_ key: String, suffix: String) throws {
        let part = key + ".part", name = key + suffix
        guard let length = lengths[part], renameat(directory, part, directory, name) == 0 else {
            discard(part)
            throw Failure.inaccessible
        }
        lengths[part] = nil
        bytes -= lengths[name] ?? 0
        lengths[name] = length
    }
}

import AppKit
import Combine
import CryptoKit
import ImageIO

/// The stored payload, preview and descriptor are all independent of the
/// clipboard. Reuse an existing encoding without promoting it to history.
private struct PendingComparison: Sendable {
    let record: ComparisonRecord
    let image: CGImage
    let png: Data?
    var cost: Int { image.bytesPerRow * image.height + (png?.count ?? 0) }
}

enum ComparisonPixels {
    static func decode(_ data: Data) -> CGImage? {
        guard !Task.isCancelled, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width <= 64_000_000 / max(1, image.height) else { return nil }
        return image
    }

    static func thumbnail(_ image: CGImage) -> Data? {
        let ratio = min(1, 384 / CGFloat(max(image.width, image.height)))
        let width = max(1, Int(CGFloat(image.width) * ratio)), height = max(1, Int(CGFloat(image.height) * ratio))
        guard let profile = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: profile, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let small = context.makeImage() else { return nil }
        return StillFormat.pngData(small, dpi: nil)
    }
}

private enum ComparisonJob {
    case configure(ComparisonRules), clear, prune, apply(Int), save(PendingComparison), index, retry

    var cost: Int {
        if case .save(let pending) = self { return pending.cost }
        return 0
    }
}

private struct ComparisonSnapshot {
    let records: [ComparisonRecord]?
    let lookup: [UUID: ComparisonRecord]?
    let nextExpiry: Date?
    let bytes: Int
    let pending: Bool
    let needsRetry: Bool
    let notice: String?
}

/// Single writer. Opening the cache, Image I/O, rebuilding features after an
/// interrupted write, and matching all run outside the main actor.
actor ComparisonRepository {
    private let directory: URL
    private lazy var store = ComparisonStore(directory: directory)
    private var rules: ComparisonRules?
    private var index = ComparisonIndex()
    private var records: [UUID: ComparisonRecord] = [:]
    private var backlog: [UUID] = []
    private var indexed = Set<UUID>()
    private var unreadable = Set<UUID>()
    private var checksums = [UUID: SHA256.Digest]()
    private var legacyDigests = [UUID: Data]()
    private(set) var originalReads = 0
    private(set) var rebuildReads = 0

    init(directory: URL) { self.directory = directory }

    fileprivate func run(_ job: ComparisonJob) -> ComparisonSnapshot {
        var changed = true
        var notice: String?
        do {
            switch job {
            case .configure(let updated):
                rules = updated
                prune()
                if !updated.enabled {
                    index = ComparisonIndex()
                    resetIndexState()
                } else {
                    backlog = store.records.reversed().compactMap { indexed.contains($0.id) ? nil : $0.id }
                }
            case .prune: prune()
            case .clear:
                index = ComparisonIndex()
                resetIndexState()
                try store.clear()
            case .apply(let days):
                prune()
                try store.applyRetention(days: days)
                prune()
            case .save(let input):
                if let rules, rules.allows(source: input.record.source) {
                    try autoreleasepool {
                        guard let thumb = ComparisonPixels.thumbnail(input.image),
                              let png = input.png ?? StillFormat.pngData(input.image, dpi: nil) else {
                            throw CocoaError(.fileWriteUnknown)
                        }
                        // Compute the exact cost up front only at the single-record boundary.
                        let size = png.count + thumb.count
                        let nearLimit = size <= rules.limit && rules.limit - size < 64 * 1_024
                        let prepared = nearLimit ? ComparisonFeatures.extract(input.image, contentRect: input.record.contentRect) : nil
                        let data = prepared?.encoded
                        try store.save(input.record, png: png, thumbnail: thumb, limit: rules.limit,
                                       featureReserve: data?.count ?? 0)
                        if let data, let prepared {
                            try store.saveFeatures(data, for: input.record.id, limit: rules.limit)
                            add(prepared, data: data, id: input.record.id)
                        } else { backlog.append(input.record.id) }
                    }
                }
            case .retry:
                changed = false
                let missing = unreadable.subtracting(indexed).subtracting(backlog)
                backlog.append(contentsOf: missing)
            case .index:
                changed = false
                // Fast startup for existing records. Rebuild at most one
                // unindexed image before yielding to writes and searches.
                if let rules, rules.enabled {
                    for _ in 0..<16 {
                        guard let id = backlog.popLast() else { break }
                        guard let record = records[id], rules.allows(source: record.source), !indexed.contains(id) else { continue }
                        if let (features, data) = cachedFeatures(record) {
                            add(features, data: data, id: id)
                            // A pre-digest plain image cannot be retrieved by
                            // its visual features. Backfill only those rare
                            // images; never load a whole library of originals.
                            if !features.informative && record.pngDigest == nil {
                                legacyDigests[id] = store.original(id).flatMap(ComparisonPNG.digest)
                                break
                            }
                            continue
                        }
                        changed = true
                        try autoreleasepool {
                            guard let features = rebuild(record) else { return }
                            let data = features.encoded
                            add(features, data: data, id: id)
                            // Failing to cache a derivative must not delete a
                            // valid user capture. Retry it on a later read.
                            try store.saveFeatures(data, for: id, limit: rules.limit)
                        }
                        break
                    }
                }
            }
        } catch {
            changed = true
            notice = error.localizedDescription
        }
        if changed {
            records = Dictionary(uniqueKeysWithValues: store.records.map { ($0.id, $0) })
            let live = Set(records.keys)
            indexed.formIntersection(live)
            unreadable.formIntersection(live)
            if checksums.count > indexed.count {
                checksums = checksums.filter { live.contains($0.key) }
            }
            if !legacyDigests.isEmpty { legacyDigests = legacyDigests.filter { live.contains($0.key) } }
            index.retain(live)
        }
        return ComparisonSnapshot(records: changed ? store.records : nil,
                                  lookup: changed ? records : nil,
                                  nextExpiry: changed ? records.values.lazy.compactMap(\.expiresAt).min() : nil,
                                  bytes: store.bytes,
                                  pending: !backlog.isEmpty, needsRetry: !unreadable.isSubset(of: indexed),
                                  notice: notice)
    }

    private func prune() {
        guard let rules else { return }
        store.prune(now: Date(), limit: rules.limit, excluded: rules.excluded)
    }

    private func resetIndexState() {
        indexed.removeAll()
        unreadable.removeAll()
        checksums.removeAll()
        legacyDigests.removeAll()
        backlog.removeAll()
    }

    private func add(_ value: ComparisonFeatures, data: Data, id: UUID) {
        indexed.insert(id)
        unreadable.remove(id)
        checksums[id] = SHA256.hash(data: data)
        index.insert(id, features: value)
    }

    nonisolated static func exactDigest(_ image: CGImage, png: Data?) -> Data? {
        guard !Task.isCancelled, let data = png ?? StillFormat.pngData(image, dpi: nil) else { return nil }
        return ComparisonPNG.digest(data)
    }

    /// Include identical captures even before the feature worker finishes,
    /// or when a low-detail image has no reliable landmarks to index.
    func ranked(_ query: ComparisonFeatures, excluding id: UUID, before date: Date,
                digest: Data? = nil) -> [UUID] {
        guard let rules, rules.enabled, !Task.isCancelled else { return [] }
        let now = Date()
        let visual = index.ranked(query, records: records, excluding: id, before: date, now: now)
        guard let digest else { return visual }
        let exact = store.records.compactMap { record -> UUID? in
            guard record.id != id, record.date <= date, (record.expiresAt ?? .distantFuture) > now,
                  record.width == query.width, record.height == query.height,
                  (record.pngDigest ?? legacyDigests[record.id]) == digest,
                  rules.allows(source: record.source) else { return nil }
            return record.id
        }
        guard !exact.isEmpty else { return visual }
        let seen = Set(exact)
        return exact + visual.filter { !seen.contains($0) }
    }

    func isExactMatch(_ id: UUID, digest: Data?) -> Bool {
        guard let digest, let record = records[id], rules?.allows(source: record.source) == true,
              (record.pngDigest ?? legacyDigests[id]) == digest else { return false }
        guard store.hasOriginal(id) else {
            unreadable.insert(id)
            return false
        }
        unreadable.remove(id)
        return true
    }

    func hasUnreadableEntries(before date: Date, excluding current: UUID) -> Bool {
        let now = Date()
        return unreadable.contains { id in
            guard id != current, let record = records[id], record.date <= date,
                  (record.expiresAt ?? .distantFuture) > now else { return false }
            return rules?.allows(source: record.source) == true
        }
    }

    private func cachedFeatures(_ record: ComparisonRecord) -> (ComparisonFeatures, Data)? {
        guard let data = store.features(record.id),
              checksums[record.id].map({ $0 == SHA256.hash(data: data) }) ?? true,
              let features = ComparisonFeatures(data: data),
              features.width == record.width, features.height == record.height,
              features.contentRect == ComparisonFeatures.sanitizeContentRect(record.contentRect,
                  width: record.width, height: record.height) else { return nil }
        return (features, data)
    }

    private func rebuild(_ record: ComparisonRecord) -> ComparisonFeatures? {
        guard !Task.isCancelled else { return nil }
        guard let png = store.original(record.id), let image = ComparisonPixels.decode(png),
              image.width == record.width, image.height == record.height else {
            if !Task.isCancelled { unreadable.insert(record.id) }
            return nil
        }
        rebuildReads += 1
        let features = ComparisonFeatures.extract(image, contentRect: record.contentRect)
        guard !Task.isCancelled else { return nil }
        if record.pngDigest == nil { legacyDigests[record.id] = ComparisonPNG.digest(png) }
        unreadable.remove(record.id)
        return features
    }

    func descriptor(_ id: UUID) -> ComparisonFeatures? {
        guard !Task.isCancelled, let record = records[id], rules?.allows(source: record.source) == true,
              (record.expiresAt ?? .distantFuture) > Date() else { return nil }
        if let (features, _) = cachedFeatures(record) {
            unreadable.remove(id)
            return features
        }
        // A file may have disappeared or changed after the in-memory
        // postings were built. Recover now, without waiting for a restart.
        return autoreleasepool {
            guard let features = rebuild(record) else { return nil }
            let data = features.encoded
            try? store.restoreFeatures(data, for: id)
            if indexed.contains(id) { checksums[id] = SHA256.hash(data: data) }
            return features
        }
    }

    func thumbnail(_ id: UUID) -> CGImage? {
        guard !Task.isCancelled, let record = records[id], rules?.allows(source: record.source) == true,
              let data = store.thumbnail(id) else { return nil }
        return ComparisonPixels.decode(data)
    }

    func selected(_ id: UUID) -> (CGImage, ComparisonFeatures)? {
        guard !Task.isCancelled, let features = descriptor(id), let data = store.original(id),
              let image = ComparisonPixels.decode(data), image.width == features.width,
              image.height == features.height else { return nil }
        originalReads += 1
        return (image, features)
    }
}

@MainActor final class ComparisonService: ObservableObject {
    @Published private(set) var records: [ComparisonRecord] = []
    @Published private(set) var bytes = 0
    @Published private(set) var notice: String?
    @Published private(set) var loading = false
    private(set) var revision = 0
    private(set) var rules: ComparisonRules?
    @Published private(set) var pendingBytes = 0
    private var jobs: [ComparisonJob] = []
    private var worker: Task<Void, Never>?
    private var hasIndexWork = false
    private var needsRetry = false
    private var epoch = 0
    private let budget: Int
    private var expiry: Task<Void, Never>?
    private var active: [UUID: ComparisonRecord] = [:]
    let repository: ComparisonRepository
    weak var session: ComparisonSession?
    var closeWindow: (() -> Void)?
    var onFailure: ((String) -> Void)?
    var busy: Bool { worker != nil || hasIndexWork || !jobs.isEmpty }

    init(directory: URL? = nil, budget: Int = 224 * 1_024 * 1_024) {
        let folder = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("KitPetch/Comparison", isDirectory: true)
        self.budget = budget
        repository = ComparisonRepository(directory: folder)
    }

    func configure(_ prefs: Preferences) {
        let next = ComparisonRules(prefs)
        guard rules != next else { return }
        if !next.enabled || next.excluded != rules?.excluded {
            invalidate()
            dropQueued { !next.allows(source: $0.source) }
        }
        rules = next
        loading = true
        schedule(.configure(next))
    }

    func candidate(_ id: UUID) -> ComparisonCandidate? {
        guard let record = active[id], allows(id) else { return nil }
        return .init(id: id, date: record.date, width: record.width, height: record.height)
    }

    func allows(_ id: UUID) -> Bool {
        guard let record = active[id], rules?.allows(source: record.source) == true else { return false }
        return (record.expiresAt ?? .distantFuture) > Date()
    }

    @discardableResult
    func enqueue(_ image: NSImage, reference: ShotReference, source: String?, png: Data?,
                 contentRect: CGRect? = nil) -> Bool {
        guard let rules, !reference.excluded, rules.allows(source: source) else { return false }
        guard let pixels = StillFormat.pixels(of: image), pixels.width <= 64_000_000 / max(1, pixels.height) else {
            fail("图像尺寸过大或无法读取，本次未加入对照缓存。")
            return false
        }
        let date = reference.capturedAt
        let roi = contentRect.map { ComparisonFeatures.sanitizeContentRect($0, width: pixels.width, height: pixels.height) }
        let effectiveROI = (roi != nil && roi != CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height)) ? roi : nil
        let record = ComparisonRecord(id: reference.sessionID, date: date, source: source,
                                      width: pixels.width, height: pixels.height,
                                      scale: CGFloat(pixels.width) / max(1, image.size.width),
                                      expiresAt: rules.days == 0 ? nil : date.addingTimeInterval(Double(rules.days) * 86_400),
                                      contentRect: effectiveROI)
        let input = PendingComparison(record: record, image: pixels, png: png)
        guard input.cost <= budget - pendingBytes, jobs.count < 36 else {
            fail("正在处理较多截图，本次未加入对照缓存。")
            return false
        }
        pendingBytes += input.cost
        schedule(.save(input))
        return true
    }

    func clear() {
        invalidate()
        // Supersede every unstarted job, including configuration changes
        // which would otherwise republish a pre-clear snapshot.
        dropQueued { _ in true }
        jobs.removeAll()
        hasIndexWork = false
        expiry?.cancel()
        active.removeAll()
        records.removeAll()
        notice = nil
        loading = true
        schedule(.clear)
        if let rules { schedule(.configure(rules)) }
    }

    // A normal quit must finish requested deletion and pending captures.
    // Missing descriptors are recoverable and need not delay termination.
    var hasPendingWrites: Bool { loading || pendingBytes > 0 }

    func finishPendingWrites() async {
        while hasPendingWrites && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    func retryUnreadable() {
        guard needsRetry, rules?.enabled == true else { return }
        needsRetry = false
        schedule(.retry)
    }

    func applyRetention(days: Int) {
        guard (0...365).contains(days) else { return }
        loading = true
        schedule(.apply(days))
    }

    func purgeIfNeeded() {
        if records.contains(where: { ($0.expiresAt ?? .distantFuture) <= Date() }) { schedule(.prune) }
    }

    private func invalidate() {
        epoch &+= 1
        session?.close()
        closeWindow?()
    }

    private func dropQueued(_ remove: (ComparisonRecord) -> Bool) {
        jobs.removeAll { job in
            if case .save(let pending) = job, remove(pending.record) {
                pendingBytes -= pending.cost
                return true
            }
            return false
        }
    }

    private func fail(_ message: String) {
        notice = message
        onFailure?(message)
    }

    private func schedule(_ job: ComparisonJob) {
        jobs.append(job)
        guard worker == nil else { return }
        worker = Task(priority: .utility) { [weak self] in
            while let self {
                guard !jobs.isEmpty || hasIndexWork else {
                    worker = nil
                    session?.indexDidSettle()
                    return
                }
                let job = jobs.isEmpty ? .index : jobs.removeFirst()
                let token = epoch
                let result = await repository.run(job)
                pendingBytes -= job.cost
                guard token == epoch else { continue }
                hasIndexWork = result.pending
                needsRetry = result.needsRetry
                if let list = result.records, let lookup = result.lookup {
                    records = list
                    active = lookup
                    bytes = result.bytes
                    session?.validateSelection()
                    updateExpiry(result.nextExpiry)
                }
                loading = jobs.contains { job in
                    switch job {
                    case .configure, .apply, .clear: return true
                    default: return false
                    }
                }
                if let message = result.notice { fail(message) }
                else if case .save = job { notice = nil }
                revision &+= 1
                await Task.yield()
            }
        }
    }

    private func updateExpiry(_ next: Date?) {
        expiry?.cancel()
        guard let end = next else { return }
        let delay = max(0.05, end.timeIntervalSinceNow)
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(min(delay, 365 * 86_400)))
            if !Task.isCancelled { self?.schedule(.prune) }
        }
    }
}

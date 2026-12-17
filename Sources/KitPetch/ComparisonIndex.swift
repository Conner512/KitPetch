import Foundation

/// Only small signatures are resident. The low 16 bits choose a bucket;
/// the remaining 10 bits and a compact record ordinal fit one posting.
/// Full descriptors are fetched only for candidates with shared evidence.
struct ComparisonIndex {
    private struct Entry {
        let id: UUID
        let hash: UInt64
        let keyCount: Int
    }
    private static let mask: UInt32 = (1 << 22) - 1
    private var buckets: [UInt16: [UInt32]] = [:]
    private var entries: [Entry] = []
    private var live = Set<UUID>()
    var count: Int { live.count }
    var cursor: Int { entries.count }

    mutating func insert(_ id: UUID, features: ComparisonFeatures) {
        guard live.insert(id).inserted else { return }
        let slot = UInt32(entries.count)
        let keys = features.informative ? features.keys : []
        entries.append(Entry(id: id, hash: features.hash, keyCount: keys.count))
        for key in keys {
            let bucket = UInt16(truncatingIfNeeded: key)
            buckets[bucket, default: []].append((key >> 16) << 22 | slot)
        }
    }

    mutating func retain(_ ids: Set<UUID>) {
        live.formIntersection(ids)
        // Drop unreachable postings periodically; stale ordinals are never
        // reused until every bucket has been remapped.
        guard !live.isEmpty else { self = Self(); return }
        guard entries.count - live.count >= max(24, live.count / 3) else { return }
        var map = [UInt32](repeating: .max, count: entries.count)
        var kept: [Entry] = []
        for (i, entry) in entries.enumerated() where live.contains(entry.id) {
            map[i] = UInt32(kept.count)
            kept.append(entry)
        }
        for key in Array(buckets.keys) {
            let new = buckets[key]!.compactMap { value -> UInt32? in
                let to = map[Int(value & Self.mask)]
                return to == .max ? nil : ((value & ~Self.mask) | to)
            }
            buckets[key] = new.isEmpty ? nil : new
        }
        entries = kept
    }

    /// Size, source and age never filter the local-content channel.
    /// Repeated visual elements have less influence than uncommon ones.
    func ranked(_ query: ComparisonFeatures, records: [UUID: ComparisonRecord],
                excluding current: UUID, before date: Date, after start: Int = 0,
                now: Date = Date(), localOnly: Bool = false) -> [UUID] {
        guard query.informative, !live.isEmpty else { return [] }
        let keys = query.keys
        var hits = [Int](repeating: 0, count: entries.count)
        var weights = [Double](repeating: 0, count: entries.count)
        let first = start <= entries.count ? start : 0
        for key in keys {
            if Task.isCancelled { return [] }
            guard let postings = buckets[UInt16(truncatingIfNeeded: key)] else { continue }
            let sig = key >> 16
            var matching: [Int] = []
            for posting in postings where posting >> 22 == sig {
                let slot = Int(posting & Self.mask)
                if slot >= first { matching.append(slot) }
            }
            let weight = 1.0 / sqrt(Double(max(1, matching.count)))
            for slot in matching { hits[slot] += 1; weights[slot] += weight }
        }
        var result: [(UUID,Double,Date)] = []
        for slot in first..<entries.count {
            let entry = entries[slot]
            guard entry.keyCount > 0, entry.id != current, live.contains(entry.id),
                  let record = records[entry.id], record.date <= date,
                  (record.expiresAt ?? .distantFuture) > now else { continue }
            let distance = (entry.hash ^ query.hash).nonzeroBitCount
            let global = !localOnly && distance <= 12
            guard hits[slot] >= 3 || global else { continue }
            let denominator = Double(max(1, min(entry.keyCount, keys.count)))
            let score = weights[slot] / denominator + (global ? Double(13 - distance) * 0.008 : 0)
            result.append((entry.id, score, record.date))
        }
        return result.sorted { lhs, rhs in
            if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
            if lhs.2 != rhs.2 { return lhs.2 > rhs.2 }
            return lhs.0.uuidString < rhs.0.uuidString
        }.map(\.0)
    }
}

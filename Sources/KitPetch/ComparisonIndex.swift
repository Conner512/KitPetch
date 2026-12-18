import Foundation

/// Only small signatures are resident. The low 16 bits choose a bucket;
/// the remaining high bits and a compact 22-bit record ordinal fit one posting.
/// Full descriptors are fetched only for candidates with shared evidence.
struct ComparisonIndex {
    private struct Entry {
        let id: UUID
        let hash: UInt64
        let edgeHash: UInt64
        let contentWidth: Int
        let contentHeight: Int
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
        entries.append(Entry(id: id,
                             hash: features.hash,
                             edgeHash: features.edgeHash,
                             contentWidth: max(1, Int(features.contentRect.width.rounded())),
                             contentHeight: max(1, Int(features.contentRect.height.rounded())),
                             keyCount: keys.count))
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
    /// High-frequency UI chrome sub-keys receive visual stop-word dampening
    /// so shared toolbars or stock glyphs do not outvote distinctive content.
    func ranked(_ query: ComparisonFeatures, records: [UUID: ComparisonRecord],
                excluding current: UUID, before date: Date, after start: Int = 0,
                now: Date = Date(), localOnly: Bool = false) -> [UUID] {
        guard query.informative, !live.isEmpty else { return [] }
        let keys = query.keys
        var hits = [Int](repeating: 0, count: entries.count)
        var distinctiveHits = [Int](repeating: 0, count: entries.count)
        var weights = [Double](repeating: 0, count: entries.count)
        let first = start <= entries.count ? start : 0
        let liveTotal = max(1, live.count)

        for key in keys {
            if Task.isCancelled { return [] }
            guard let postings = buckets[UInt16(truncatingIfNeeded: key)] else { continue }
            let sig = key >> 16
            var matching: [Int] = []
            var df = 0
            for posting in postings where posting >> 22 == sig {
                let slot = Int(posting & Self.mask)
                if live.contains(entries[slot].id) { df += 1 }
                if slot >= first { matching.append(slot) }
            }
            guard !matching.isEmpty else { continue }
            let effectiveDF = max(1, df)
            let isCommonChrome = liveTotal >= 20 && effectiveDF * 3 > liveTotal
            let weight: Double
            if isCommonChrome {
                weight = 0.08 / Double(effectiveDF)
            } else {
                let idf = log2(1.0 + Double(liveTotal + 1) / Double(effectiveDF))
                weight = idf / sqrt(Double(effectiveDF))
            }
            for slot in matching {
                hits[slot] += 1
                if !isCommonChrome { distinctiveHits[slot] += 1 }
                weights[slot] += weight
            }
        }

        let qW = Double(max(1, Int(query.contentRect.width.rounded())))
        let qH = Double(max(1, Int(query.contentRect.height.rounded())))
        var result: [(UUID, Double, Date)] = []
        for slot in first..<entries.count {
            let entry = entries[slot]
            guard entry.id != current, live.contains(entry.id),
                  let record = records[entry.id], record.date <= date,
                  (record.expiresAt ?? .distantFuture) > now else { continue }

            let aspect = (qW * Double(entry.contentHeight)) / (qH * Double(entry.contentWidth))
            let sameAspect = (0.84...1.19).contains(aspect)
            let lumaDist = (entry.hash ^ query.hash).nonzeroBitCount
            let edgeDist = (entry.edgeHash ^ query.edgeHash).nonzeroBitCount
            let globalLuma = !localOnly && sameAspect && lumaDist <= 12
            let globalEdge = !localOnly && sameAspect && edgeDist <= 10 && lumaDist <= 22
            let global = globalLuma || globalEdge

            let lo = Double(max(1, min(entry.keyCount, keys.count)))
            let hi = Double(max(1, max(entry.keyCount, keys.count)))
            let denominator = lo + 0.12 * (hi - lo)
            let localScore = entry.keyCount > 0 && !keys.isEmpty ? weights[slot] / denominator : 0

            let localPass: Bool
            if liveTotal > 64 {
                localPass = hits[slot] >= 3 && (distinctiveHits[slot] >= 2 || hits[slot] >= 6) && localScore >= 0.0014
            } else {
                localPass = hits[slot] >= 3
            }
            guard localPass || global else { continue }

            var score = localScore
            if globalLuma { score += Double(13 - lumaDist) * 0.008 }
            if globalEdge { score += Double(11 - edgeDist) * 0.005 }
            result.append((entry.id, score, record.date))
        }
        let sorted = result.sorted { lhs, rhs in
            if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
            if lhs.2 != rhs.2 { return lhs.2 > rhs.2 }
            return lhs.0.uuidString < rhs.0.uuidString
        }
        guard sorted.count > 96, let bestScore = sorted.first?.1 else {
            return sorted.map(\.0)
        }
        let noiseFloor = min(0.006, bestScore * 0.10)
        var pruned: [UUID] = []
        pruned.reserveCapacity(min(sorted.count, 128))
        for (index, item) in sorted.enumerated() {
            if index >= 96 && item.1 < noiseFloor { break }
            pruned.append(item.0)
        }
        return pruned
    }
}

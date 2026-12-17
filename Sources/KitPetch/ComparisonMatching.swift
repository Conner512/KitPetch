import Foundation
import CoreGraphics

struct ComparisonMatch: Sendable {
    let score: Double
    /// Tentative geometry only. Use verifiedAlignment after manual selection.
    let alignment: ComparisonAlignment?
}

extension ComparisonFeatures {
    private struct Neighbor {
        var index = -1
        var first = 129, second = 129
        mutating func consider(_ distance: Int, index: Int) {
            if distance < first {
                second = first
                first = distance
                self.index = index
            } else if distance < second { second = distance }
        }
        var distinctive: Bool { first <= 36 && first * 7 < second * 6 }
    }

    private struct Pair {
        let x: Double, y: Double, u: Double, v: Double
        let pitch: Double, ratio: Double
        let distance: Int
    }

    private func correspondences(to other: ComparisonFeatures) -> [Pair] {
        var forward = [Neighbor](repeating: Neighbor(), count: points.count)
        var reverse = [Neighbor](repeating: Neighbor(), count: other.points.count)
        for (i, p) in points.enumerated() {
            if i % 32 == 0 && Task.isCancelled { return [] }
            var closest = Neighbor()
            for (j, q) in other.points.enumerated() {
                let distance = (p.a ^ q.a).nonzeroBitCount + (p.b ^ q.b).nonzeroBitCount
                if distance < closest.second { closest.consider(distance, index: j) }
                if distance < reverse[j].second { reverse[j].consider(distance, index: i) }
            }
            forward[i] = closest
        }
        var pairs = [Pair]()
        for (i, match) in forward.enumerated() where match.distinctive {
            let j = match.index
            guard reverse[j].distinctive && reverse[j].index == i else { continue }
            let p = points[i], q = other.points[j]
            let ratio = Double(q.pitch) / Double(p.pitch)
            guard (0.37...2.7).contains(ratio) else { continue }
            pairs.append(Pair(x: Double(p.x), y: Double(p.y), u: Double(q.x), v: Double(q.y),
                              pitch: Double(q.pitch), ratio: ratio, distance: match.first))
        }
        return pairs.sorted { $0.distance < $1.distance }
    }

    private struct Transform {
        let s: Double, x: Double, y: Double
        func residual(_ p: Pair) -> Double {
            let dx = p.x * s + x - p.u, dy = p.y * s + y - p.v
            return (dx * dx + dy * dy) / max(1, p.pitch * p.pitch)
        }
        func contains(_ p: Pair) -> Bool {
            abs(p.ratio - s) < s * 0.22 && residual(p) <= 5.76
        }
        func overlap(current: CGRect, old: CGRect) -> CGRect {
            current.intersection(CGRect(x: -x / s, y: -y / s, width: old.width / s, height: old.height / s))
        }
    }

    /// Try a one-point scale vote and deterministic two-point similarities.
    /// Re-estimate from the winning consensus without allowing shear/rotation.
    private static func consensus(_ pairs: [Pair]) -> (Transform, [Pair])? {
        guard pairs.count >= 4 else { return nil }
        var best: Transform?
        var bestCount = 3
        func consider(_ s: Double, _ point: Pair) {
            guard (0.48...2.05).contains(s), abs(s - point.ratio) < s * 0.22 else { return }
            let model = Transform(s: s, x: point.u - s * point.x, y: point.v - s * point.y)
            var votes = 0
            for other in pairs where model.contains(other) { votes += 1 }
            if votes > bestCount { best = model; bestCount = votes }
        }
        for i in 0..<min(100, pairs.count) {
            if Task.isCancelled { return nil }
            let p = pairs[i]
            consider(1, p)
            consider(p.ratio, p)
            if bestCount * 10 >= pairs.count * 9 { break }
            for j in 1...3 {
                let q = pairs[(i * 31 + j * 67) % pairs.count]
                let dx = q.x - p.x, dy = q.y - p.y
                let length = dx * dx + dy * dy
                if length > 576 { consider(((q.u - p.u) * dx + (q.v - p.v) * dy) / length, p) }
            }
        }
        guard var model = best else { return nil }
        for _ in 0..<2 {
            let good = pairs.filter(model.contains)
            guard good.count >= 4 else { return nil }
            var a = 0.0, b = 0.0, c = 0.0, d = 0.0
            for p in good { a += p.x; b += p.y; c += p.u; d += p.v }
            let n = Double(good.count)
            a /= n; b /= n; c /= n; d /= n
            var destinationNorm = 0.0, norm = 0.0
            for p in good {
                let dx = p.x - a, dy = p.y - b
                destinationNorm += (p.u - c) * (p.u - c) + (p.v - d) * (p.v - d)
                norm += dx * dx + dy * dy
            }
            guard norm > 1 else { return nil }
            // The ratio of RMS radii is symmetric when old/new swap.
            let scale = sqrt(destinationNorm / norm)
            guard (0.48...2.05).contains(scale) else { return nil }
            // Avoid drift across a crop when a common pixel ratio agrees
            // to within half a pixel at the typical landmark radius.
            let common: [Double] = [1, 0.5, 2, 0.75, 4.0/3, 1.5, 2.0/3]
            let snapped = common.first { abs($0 - scale) * sqrt(norm / n) < 0.5 * max(1, scale) }
            let s = snapped ?? scale
            let x = c - a * s, y = d - b * s
            model = Transform(s: s, x: s == 1 ? x.rounded() : x, y: s == 1 ? y.rounded() : y)
        }
        return (model, pairs.filter(model.contains))
    }

    private func coarseSimilarity(_ old: Self) -> Double {
        let aspect = Double(width) * Double(old.height) / (Double(height) * Double(old.width))
        guard (0.88...1.14).contains(aspect), (hash ^ old.hash).nonzeroBitCount <= 12 else { return 0 }
        var difference = 0, range = 0
        for (a, b) in zip(overview, old.overview) {
            difference += abs(Int(a) - Int(b))
            range += abs(Int(a) - Int(overview[0])) + abs(Int(b) - Int(old.overview[0]))
        }
        guard difference <= 14 * overview.count, difference * 3 <= range else { return 0 }
        return 1 - Double(difference) / Double(overview.count * 24)
    }

    /// Measure only the predicted intersection. A small crop should not have
    /// to account for every landmark in a much larger desktop or long capture.
    private func population(in rect: CGRect) -> [CGPoint] {
        points.compactMap { p in
            let x = (Double(p.x) - rect.minX) / rect.width
            let y = (Double(p.y) - rect.minY) / rect.height
            guard x >= 0, x < 1, y >= 0, y < 1 else { return nil }
            return CGPoint(x: x, y: y)
        }
    }

    /// A hash or a few co-located icons are useful for retrieval only. Check
    /// how much of the actual content they explain before offering a result.
    private func sharedContent(_ old: Self, model: Transform, rect: CGRect, inliers: [Pair],
                               consistentScale: Bool) -> Double? {
        let source = CGRect(x: rect.minX * model.s + model.x, y: rect.minY * model.s + model.y,
                            width: rect.width * model.s, height: rect.height * model.s)
        let a = population(in: rect), b = old.population(in: source)
        let samples = a.count <= b.count ? a : b
        guard samples.count >= 4 else { return nil }
        // Dense documents have enough samples to distinguish individual rows.
        // Use a coarser grid for small crops to avoid empty cells at low zoom.
        let side = samples.count >= 192 ? 8 : 4
        var counts = [Int](repeating: 0, count: side * side)
        var hits = counts
        func cell(_ x: Double, _ y: Double) -> Int {
            Int(y * Double(side)) * side + Int(x * Double(side))
        }
        for p in samples { counts[cell(p.x, p.y)] += 1 }
        var xs = [Double](), ys = [Double]()
        // Only close matches of the complete 128-bit patches vote for content.
        for p in inliers where p.distance <= 20 {
            let x = (p.x - rect.minX) / rect.width, y = (p.y - rect.minY) / rect.height
            guard x >= 0, x < 1, y >= 0, y < 1 else { continue }
            hits[cell(x, y)] += 1
            xs.append(x)
            ys.append(y)
        }
        guard xs.count >= 4 else { return nil }
        // A single column beside whitespace is meaningful if the matches
        // explain most of the available details on BOTH sides.
        let mostlyIdentical = xs.count * 2 >= max(a.count, b.count)
        guard mostlyIdentical || hits.filter({ $0 > 0 }).count >= 3 else { return nil }
        // Ignore stray icon matches outside a single shared line or sidebar.
        let trim = xs.count / 8
        xs.sort()
        ys.sort()
        let last = xs.count - 1 - trim
        let spread = min(xs[last] - xs[trim], ys[last] - ys[trim])
        guard mostlyIdentical || spread >= 0.20 else { return nil }
        // Resampling between pyramid levels can remove many exact corners.
        // Relax density only for a well supported, full-frame scale change.
        let resampled = consistentScale && spread >= 0.45 && xs.count >= 12

        // Cap each cell at its sample budget. A high concentration of votes
        // on a fixed toolbar must not compensate for an unrelated document.
        var support = 0
        for i in hits.indices { support += min(4 * hits[i], counts[i]) }
        let density = Double(support) / Double(samples.count)
        let minimumDensity = resampled ? 0.08 : (side == 8 ? 0.40 : 0.24)
        guard density >= minimumDensity else { return nil }
        // When the middle is populated, a common header AND footer (or two
        // sidebars) need corroboration between them, not just at the edges.
        for stride in [1, side] {
            var inside = 0, agreed = 0
            let middle = side / 4 ..< 3 * side / 4
            for i in hits.indices where middle.contains(i / stride % side) {
                inside += counts[i]
                agreed += hits[i]
            }
            if inside >= 48 && agreed * (resampled ? 80 : 20) < inside { return nil }
        }
        return density
    }

    func match(_ old: Self) -> ComparisonMatch? {
        guard informative, old.informative, !Task.isCancelled else { return nil }
        if let match = geometricMatch(old) { return match }
        // Very small or periodic images may not yield a unique transform.
        // Only exact agreement of the complete stored descriptors can rescue
        // them. Do not infer slider alignment from a descriptor alone.
        guard !Task.isCancelled, width == old.width, height == old.height,
              overview == old.overview, points == old.points else { return nil }
        return ComparisonMatch(score: 1, alignment: nil)
    }

    private func geometricMatch(_ old: Self) -> ComparisonMatch? {
        let pairs = correspondences(to: old)
        guard let (model, good) = Self.consensus(pairs), good.count >= 5 else { return nil }
        let rect = model.overlap(current: bounds, old: old.bounds)
        guard rect.width >= 28, rect.height >= 28 else { return nil }
        let area = rect.width * rect.height
        let coverage = max(area / (bounds.width * bounds.height),
                           area * model.s * model.s / (old.bounds.width * old.bounds.height))
        var cells = Set<Int>(), independent = Set<Int>()
        var minX = 1.0, maxX = 0.0, minY = 1.0, maxY = 0.0
        var residuals = [Double]()
        for p in good {
            let x = (p.x - rect.minX) / rect.width, y = (p.y - rect.minY) / rect.height
            minX = min(minX, x); maxX = max(maxX, x)
            minY = min(minY, y); maxY = max(maxY, y)
            cells.insert(Int(y * 4) * 4 + Int(x * 4))
            independent.insert(Int(p.y / 10) * 100_000 + Int(p.x / 10))
            residuals.append(model.residual(p))
        }
        let spanX = maxX - minX, spanY = maxY - minY
        let quality = Double(good.count) / Double(pairs.count)
        guard independent.count >= 5, coverage >= 0.09, quality >= 0.10, !Task.isCancelled else { return nil }
        let global = coarseSimilarity(old)
        let consistentScale = abs(model.s - 1) > 0.02 && quality >= 0.5 && global >= 0.96
            && area >= bounds.width * bounds.height * 0.9
            && area * model.s * model.s >= old.bounds.width * old.bounds.height * 0.9
        guard let support = sharedContent(old, model: model, rect: rect, inliers: good,
                                          consistentScale: consistentScale) else { return nil }
        let evidence = min(1, Double(independent.count) / 30)
        let spread = min(1, Double(cells.count) / 10)
        let score = 0.20 * evidence + 0.20 * quality + 0.15 * spread + 0.15 * coverage
            + 0.20 * support + 0.10 * global
        let candidate = ComparisonMatch(score: score * 0.7, alignment: nil)
        guard independent.count >= 8, cells.count >= 4, spanX >= 0.45, spanY >= 0.45,
              quality >= 0.13, !Task.isCancelled else { return candidate }
        residuals.sort()
        guard residuals[residuals.count / 2] < 1.55, residuals[residuals.count * 9 / 10] < 4.5 else { return candidate }
        // Reject two competing scroll motions and repeated-table aliases.
        let other = pairs.filter { !model.contains($0) }
        if other.count >= 5, let (_, alternatives) = Self.consensus(other),
           alternatives.count >= max(5, good.count / 8) { return candidate }
        return ComparisonMatch(score: score, alignment: ComparisonAlignment(scale: model.s,
            offset: CGPoint(x: model.x, y: model.y), overlap: rect))
    }

    /// Photometric cross-check after the user has selected a candidate.
    /// Only evaluate the intersection. A large blank canvas or sticky
    /// toolbar alone cannot account for the agreement of all display cells.
    func verifiedAlignment(with old: Self, currentImage: CGImage, oldImage: CGImage) -> ComparisonAlignment? {
        guard currentImage.width == width, currentImage.height == height,
              oldImage.width == old.width, oldImage.height == old.height,
              let alignment = match(old)?.alignment, !Task.isCancelled else { return nil }
        let rect = alignment.overlap
        let source = CGRect(x: rect.minX * alignment.scale + alignment.offset.x,
                            y: rect.minY * alignment.scale + alignment.offset.y,
                            width: rect.width * alignment.scale, height: rect.height * alignment.scale)
        let reduction = min(1, alignment.scale, sqrt(1_200_000 / (rect.width * rect.height)))
        let w = Int(rect.width * reduction), h = Int(rect.height * reduction)
        guard w >= 24, h >= 24,
              let lhs = ComparisonGray(currentImage, width: w, height: h, rect: rect),
              !Task.isCancelled, let rhs = ComparisonGray(oldImage, width: w, height: h, rect: source),
              !Task.isCancelled else { return nil }
        let a = lhs.smoothed(), b = rhs.smoothed()
        let shift = Self.refine(a, b, width: w, height: h)
        let delta = shift.x + shift.y * w
        let x0 = 1 + max(0, -shift.x), x1 = w - 1 - max(0, shift.x)
        let y0 = 1 + max(0, -shift.y), y1 = h - 1 - max(0, shift.y)
        var aligned = 0, unsupported = 0, total = 0, shared = 0
        for row in 0..<5 {
            if Task.isCancelled { return nil }
            for col in 0..<5 {
                var agreement = 0, energy = 0
                for y in max(y0, row * h / 5)..<min(y1, (row+1) * h / 5) {
                    for x in max(x0, col * w / 5)..<min(x1, (col+1) * w / 5) {
                        let i = y * w + x
                        let ax = Int(a[i+1]) - Int(a[i-1]), ay = Int(a[i+w]) - Int(a[i-w])
                        let j = i + delta
                        let bx = Int(b[j+1]) - Int(b[j-1]), by = Int(b[j+w]) - Int(b[j-w])
                        let strength = max(abs(ax) + abs(ay), abs(bx) + abs(by))
                        if strength < 12 { continue }
                        energy += strength
                        agreement += max(0, strength - abs(ax-bx) - abs(ay-by))
                    }
                }
                guard energy >= 96 else { continue }
                total += energy
                shared += agreement
                if agreement * 100 >= energy * 52 { aligned += 1 }
                else if agreement * 100 < energy * 38 { unsupported += 1 }
            }
        }
        guard aligned >= 6, unsupported <= max(1, aligned / 10), shared * 100 >= total * 62 else { return nil }
        guard delta != 0 else { return alignment }
        let dx = alignment.offset.x + CGFloat(shift.x) * source.width / CGFloat(w)
        let dy = alignment.offset.y + CGFloat(shift.y) * source.height / CGFloat(h)
        let model = Transform(s: alignment.scale,
                              x: alignment.scale == 1 ? dx.rounded() : dx,
                              y: alignment.scale == 1 ? dy.rounded() : dy)
        let overlap = model.overlap(current: bounds, old: old.bounds)
        guard !overlap.isEmpty else { return nil }
        return ComparisonAlignment(scale: model.s, offset: CGPoint(x: model.x, y: model.y), overlap: overlap)
    }

    /// Integer crops can be off by one when the landmarks came from a
    /// downsampled level. Refine on an independent grid of up to 16K samples.
    private static func refine(_ a: [UInt8], _ b: [UInt8], width: Int, height: Int) -> (x: Int, y: Int) {
        var best = (x: 0, y: 0)
        var minimum = Int.max
        let step = max(1, Int(ceil(sqrt(Double(a.count) / 16_384))))
        for dy in -2...2 {
            for dx in -2...2 {
                let delta = dy * width + dx
                var difference = 0
                for y in stride(from: 2, to: height - 2, by: step) {
                    for x in stride(from: 2, to: width - 2, by: step) {
                        let i = y * width + x
                        difference += min(64, abs(Int(a[i]) - Int(b[i + delta])))
                    }
                }
                if difference < minimum || (difference == minimum && dx == 0 && dy == 0) {
                    minimum = difference
                    best = (dx, dy)
                }
            }
        }
        return best
    }
}

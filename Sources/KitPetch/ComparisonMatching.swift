import Foundation
import CoreGraphics

struct ComparisonMatch: Sendable {
    static let minimumCandidateScore = 0.41
    static let autoSelectScore = 0.68
    let score: Double
    /// Tentative geometry only. Use verifiedAlignment after selection.
    let alignment: ComparisonAlignment?
    /// High-confidence same-origin match eligible for automatic pre-selection.
    let confident: Bool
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
        var distinctive: Bool { first <= 38 && first * 7 < second * 6 }
    }

    private struct Pair {
        let x: Double, y: Double, u: Double, v: Double
        let pitch: Double, ratio: Double
        let distance: Int
    }

    private func correspondences(to other: ComparisonFeatures) -> (pairs: [Pair], ambiguousPoints: [CGPoint]) {
        guard !points.isEmpty, !other.points.isEmpty else { return ([], []) }
        var forward = [Neighbor](repeating: Neighbor(), count: points.count)
        var reverse = [Neighbor](repeating: Neighbor(), count: other.points.count)
        for (i, p) in points.enumerated() {
            if i % 32 == 0 && Task.isCancelled { return ([], []) }
            var closest = Neighbor()
            for (j, q) in other.points.enumerated() {
                let distance = (p.a ^ q.a).nonzeroBitCount + (p.b ^ q.b).nonzeroBitCount
                if distance < closest.second { closest.consider(distance, index: j) }
                if distance < reverse[j].second { reverse[j].consider(distance, index: i) }
            }
            forward[i] = closest
        }
        var pairs = [Pair]()
        var ambiguousPoints = [CGPoint]()
        for (i, match) in forward.enumerated() {
            let p = points[i]
            if !match.distinctive {
                if match.first <= 12 && match.second <= 16 {
                    ambiguousPoints.append(CGPoint(x: CGFloat(p.x), y: CGFloat(p.y)))
                }
                continue
            }
            let j = match.index
            guard reverse[j].distinctive && reverse[j].index == i else { continue }
            let q = other.points[j]
            let ratio = Double(q.pitch) / Double(p.pitch)
            guard (0.37...2.7).contains(ratio) else { continue }
            pairs.append(Pair(x: Double(p.x), y: Double(p.y), u: Double(q.x), v: Double(q.y),
                              pitch: Double(q.pitch), ratio: ratio, distance: match.first))
        }
        return (pairs.sorted { $0.distance < $1.distance }, ambiguousPoints)
    }

    private struct Transform {
        let s: Double, x: Double, y: Double
        func residual(_ p: Pair) -> Double {
            let dx = p.x * s + x - p.u, dy = p.y * s + y - p.v
            return (dx * dx + dy * dy) / max(1, p.pitch * p.pitch)
        }
        func contains(_ p: Pair) -> Bool {
            abs(p.ratio - s) < s * 0.24 && residual(p) <= 5.76
        }
        func overlap(current: CGRect, old: CGRect) -> CGRect {
            let mappedOld = CGRect(x: (old.minX - x) / s, y: (old.minY - y) / s,
                                   width: old.width / s, height: old.height / s)
            return current.intersection(mappedOld)
        }
    }

    /// Try one-point scale votes and deterministic two-point similarities.
    /// Re-estimate from the winning consensus without allowing shear/rotation.
    private static func consensus(_ pairs: [Pair]) -> (Transform, [Pair])? {
        guard pairs.count >= 4 else { return nil }
        var best: Transform?
        var bestCount = 3
        func consider(_ s: Double, _ point: Pair) {
            guard (0.48...2.08).contains(s), abs(s - point.ratio) < s * 0.24 else { return }
            let model = Transform(s: s, x: point.u - s * point.x, y: point.v - s * point.y)
            var votes = 0
            for other in pairs where model.contains(other) { votes += 1 }
            if votes > bestCount { best = model; bestCount = votes }
        }
        for i in 0..<min(140, pairs.count) {
            if Task.isCancelled { return nil }
            let p = pairs[i]
            consider(1, p)
            consider(p.ratio, p)
            if bestCount * 10 >= pairs.count * 9 { break }
            for j in 1...4 {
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
            let scale = sqrt(destinationNorm / norm)
            guard (0.48...2.08).contains(scale) else { return nil }
            let common: [Double] = [1, 0.5, 2, 0.75, 4.0/3, 1.5, 2.0/3, 0.625, 1.25, 0.8]
            let snapped = common.first { abs($0 - scale) * sqrt(norm / n) < 0.5 * max(1, scale) }
            let s = snapped ?? scale
            let x = c - a * s, y = d - b * s
            model = Transform(s: s, x: s == 1 ? x.rounded() : x, y: s == 1 ? y.rounded() : y)
        }
        return (model, pairs.filter(model.contains))
    }

    private func coarseSimilarity(_ old: Self) -> Double {
        let aspect = (contentBounds.width * old.contentBounds.height)
            / max(1, contentBounds.height * old.contentBounds.width)
        guard (0.86...1.16).contains(aspect) else { return 0 }
        let lumaDist = (hash ^ old.hash).nonzeroBitCount
        let edgeDist = (edgeHash ^ old.edgeHash).nonzeroBitCount
        guard lumaDist <= 14 || edgeDist <= 10 else { return 0 }
        var difference = 0, range = 0
        for (a, b) in zip(overview, old.overview) {
            difference += abs(Int(a) - Int(b))
            range += abs(Int(a) - Int(overview[0])) + abs(Int(b) - Int(old.overview[0]))
        }
        var chromaDiff = 0
        for (a, b) in zip(chroma, old.chroma) { chromaDiff += abs(Int(a) - Int(b)) }
        guard difference <= 16 * overview.count, chromaDiff <= 12 * chroma.count,
              difference * 3 <= max(1, range) else { return 0 }
        let lumaScore = 1 - Double(difference) / Double(overview.count * 26)
        let chromaScore = 1 - Double(chromaDiff) / Double(chroma.count * 20)
        return max(0, min(1, 0.75 * lumaScore + 0.25 * chromaScore))
    }

    private enum DenseCheck {
        case unavailable
        case rejected
        case passed(Double)
    }

    private func samplePlane(_ plane: [UInt8], offset: Int = 0, side: Int, u: Double, v: Double) -> Double {
        let x = min(Double(side - 1), max(0, u * Double(side) - 0.5))
        let y = min(Double(side - 1), max(0, v * Double(side) - 0.5))
        let x0 = Int(x), y0 = Int(y)
        let x1 = min(side - 1, x0 + 1), y1 = min(side - 1, y0 + 1)
        let fx = x - Double(x0), fy = y - Double(y0)
        let p00 = Double(plane[offset + y0 * side + x0])
        let p10 = Double(plane[offset + y0 * side + x1])
        let p01 = Double(plane[offset + y1 * side + x0])
        let p11 = Double(plane[offset + y1 * side + x1])
        let top = p00 + (p10 - p00) * fx
        let bottom = p01 + (p11 - p01) * fx
        return top + (bottom - top) * fy
    }

    /// Compare the predicted overlap directly on the 32x32 luma + 16x16 chroma
    /// planes at matched spatial resolution (no disk original reads).
    /// Allows localized edits while rejecting screens whose main body differs.
    private func denseOverlap(_ old: Self, model: Transform, rect: CGRect) -> DenseCheck {
        let source = CGRect(x: rect.minX * model.s + model.x, y: rect.minY * model.s + model.y,
                            width: rect.width * model.s, height: rect.height * model.s)
        guard contentBounds.width > 0, contentBounds.height > 0,
              old.contentBounds.width > 0, old.contentBounds.height > 0 else { return .unavailable }
        let side = Double(Self.overviewSide)
        let texWA = side * rect.width / contentBounds.width
        let texHA = side * rect.height / contentBounds.height
        let texWB = side * source.width / old.contentBounds.width
        let texHB = side * source.height / old.contentBounds.height
        let minTexX = min(texWA, texWB), minTexY = min(texHA, texHB)
        // Sub-crops (<70% extent on either frame) have asymmetric overview texel footprints
        // that cause row-level gradient phase mismatch; defer sub-crops to local landmarks.
        guard minTexX >= 22.0, minTexY >= 22.0 else { return .unavailable }

        let gridW = min(16, max(8, Int(minTexX.rounded(.down))))
        let gridH = min(16, max(8, Int(minTexY.rounded(.down))))
        let subX = max(1, min(4, Int(ceil(max(texWA, texWB) / Double(gridW)))))
        let subY = max(1, min(4, Int(ceil(max(texHA, texHB) / Double(gridH)))))
        let subCount = Double(subX * subY)

        var lumaA = [Double](repeating: 0, count: gridW * gridH)
        var lumaB = [Double](repeating: 0, count: gridW * gridH)
        var coA = [Double](repeating: 0, count: gridW * gridH)
        var coB = [Double](repeating: 0, count: gridW * gridH)
        var cgA = [Double](repeating: 0, count: gridW * gridH)
        var cgB = [Double](repeating: 0, count: gridW * gridH)

        for gy in 0..<gridH {
            for gx in 0..<gridW {
                var sumYA = 0.0, sumYB = 0.0
                for sy in 0..<subY {
                    let fy = (Double(gy) + (Double(sy) + 0.5) / Double(subY)) / Double(gridH)
                    let py = rect.minY + fy * rect.height
                    let qy = source.minY + fy * source.height
                    let va = (py - contentBounds.minY) / contentBounds.height
                    let vb = (qy - old.contentBounds.minY) / old.contentBounds.height
                    for sx in 0..<subX {
                        let fx = (Double(gx) + (Double(sx) + 0.5) / Double(subX)) / Double(gridW)
                        let px = rect.minX + fx * rect.width
                        let qx = source.minX + fx * source.width
                        let ua = (px - contentBounds.minX) / contentBounds.width
                        let ub = (qx - old.contentBounds.minX) / old.contentBounds.width
                        sumYA += samplePlane(overview, side: Self.overviewSide, u: ua, v: va)
                        sumYB += samplePlane(old.overview, side: Self.overviewSide, u: ub, v: vb)
                    }
                }
                let idx = gy * gridW + gx
                lumaA[idx] = sumYA / subCount
                lumaB[idx] = sumYB / subCount

                let cfx = (Double(gx) + 0.5) / Double(gridW)
                let cfy = (Double(gy) + 0.5) / Double(gridH)
                let cua = (rect.minX + cfx * rect.width - contentBounds.minX) / contentBounds.width
                let cva = (rect.minY + cfy * rect.height - contentBounds.minY) / contentBounds.height
                let cub = (source.minX + cfx * source.width - old.contentBounds.minX) / old.contentBounds.width
                let cvb = (source.minY + cfy * source.height - old.contentBounds.minY) / old.contentBounds.height
                coA[idx] = samplePlane(chroma, offset: 0, side: Self.chromaSide, u: cua, v: cva)
                cgA[idx] = samplePlane(chroma, offset: Self.chromaPlaneCount, side: Self.chromaSide, u: cua, v: cva)
                coB[idx] = samplePlane(old.chroma, offset: 0, side: Self.chromaSide, u: cub, v: cvb)
                cgB[idx] = samplePlane(old.chroma, offset: Self.chromaPlaneCount, side: Self.chromaSide, u: cub, v: cvb)
            }
        }

        // Estimate modest global exposure offset (clamped to +/-14 levels).
        var deltas = zip(lumaA, lumaB).map { $0 - $1 }
        deltas.sort()
        let dcShift = min(14, max(-14, deltas[deltas.count / 2] * 0.5))

        var activeScores: [Double] = []
        var centerActiveScores: [Double] = []
        var outerActiveScores: [Double] = []

        for by in 0..<4 {
            let y0 = by * gridH / 4, y1 = max(y0 + 1, (by + 1) * gridH / 4)
            for bx in 0..<4 {
                let x0 = bx * gridW / 4, x1 = max(x0 + 1, (bx + 1) * gridW / 4)
                var meanA = 0.0, meanB = 0.0, chromaDiff = 0.0, count = 0.0
                var energyA = 0.0, energyB = 0.0, gradEnergy = 0.0, gradAgree = 0.0

                for y in y0..<y1 {
                    for x in x0..<x1 {
                        let i = y * gridW + x
                        let aVal = lumaA[i] - dcShift, bVal = lumaB[i]
                        meanA += aVal
                        meanB += bVal
                        chromaDiff += abs(coA[i] - coB[i]) + abs(cgA[i] - cgB[i])
                        count += 1

                        let xn = min(gridW - 1, x + 1), yn = min(gridH - 1, y + 1)
                        if xn > x || yn > y {
                            let ax = lumaA[y * gridW + xn] - lumaA[i]
                            let ay = lumaA[yn * gridW + x] - lumaA[i]
                            let bxG = lumaB[y * gridW + xn] - lumaB[i]
                            let byG = lumaB[yn * gridW + x] - lumaB[i]
                            let magA = abs(ax) + abs(ay), magB = abs(bxG) + abs(byG)
                            energyA += magA
                            energyB += magB
                            let strength = max(magA, magB)
                            if strength >= 4.0 {
                                gradEnergy += strength
                                gradAgree += max(0, strength - abs(ax - bxG) - abs(ay - byG))
                            }
                        }
                    }
                }
                guard count > 0 else { continue }
                meanA /= count
                meanB /= count
                chromaDiff /= count
                let meanDiff = abs(meanA - meanB)
                let avgEnergy = max(energyA, energyB) / count

                // Blocks that are flat AND identically colored on BOTH screenshots
                // are mutually blank whitespace/margins; neither inflate nor penalize.
                if avgEnergy < 5.0 && meanDiff < 11.0 && chromaDiff < 10.0 {
                    continue
                }

                let toneSim = max(0, 1.0 - meanDiff / 68.0)
                let colorPenalty = max(0, (chromaDiff - 8.0) / 48.0)
                let blockSim: Double
                if gradEnergy >= 5.0 * count {
                    let gradSim = gradAgree / gradEnergy
                    blockSim = max(0, min(1, gradSim * (0.32 + 0.68 * toneSim) - colorPenalty))
                } else {
                    // One side has moderate/low gradient or solid color fill difference.
                    let asymPenalty = avgEnergy >= 5.0 ? min(0.55, abs(energyA - energyB) / (count * 24.0)) : 0
                    blockSim = max(0, min(1, toneSim - asymPenalty - colorPenalty))
                }

                activeScores.append(blockSim)
                if (1...2).contains(bx) && (1...2).contains(by) {
                    centerActiveScores.append(blockSim)
                } else {
                    outerActiveScores.append(blockSim)
                }
            }
        }

        // Entire overlap is uniform background on both sides.
        guard !activeScores.isEmpty else { return .passed(0.75) }
        activeScores.sort(by: >)
        let n = activeScores.count
        // Require the upper ~60% of active blocks to agree (allowing ~35-40% localized edits).
        let keep = max(1, (n * 6 + 9) / 10)
        let trimmedMean = activeScores.prefix(keep).reduce(0, +) / Double(keep)
        let pivotScore = activeScores[min(n - 1, n / 2)]
        guard trimmedMean >= 0.54, pivotScore >= 0.40 else { return .rejected }

        // If the 2D center has active content, reject pure border/frame matches.
        if centerActiveScores.count >= 2 {
            let centerGood = centerActiveScores.filter { $0 >= 0.44 }.count
            let centerMean = centerActiveScores.reduce(0, +) / Double(centerActiveScores.count)
            let outerMean = outerActiveScores.isEmpty ? 0 : outerActiveScores.reduce(0, +) / Double(outerActiveScores.count)
            if centerGood == 0 && (centerMean < 0.32 || (centerMean < 0.40 && outerMean < 0.88)) {
                return .rejected
            }
        }
        return .passed(trimmedMean)
    }

    private func population(in rect: CGRect, minPitch: Double = 0) -> [CGPoint] {
        guard rect.width > 0, rect.height > 0 else { return [] }
        return points.compactMap { p in
            guard Double(p.pitch) >= minPitch else { return nil }
            let x = (Double(p.x) - rect.minX) / rect.width
            let y = (Double(p.y) - rect.minY) / rect.height
            guard x >= 0, x < 1, y >= 0, y < 1 else { return nil }
            return CGPoint(x: x, y: y)
        }
    }

    private static func contentSpan(_ coords: [CGFloat]) -> Double {
        guard coords.count >= 4 else { return 0 }
        let sorted = coords.sorted()
        let lo = Double(sorted[sorted.count / 12])
        let hi = Double(sorted[sorted.count - 1 - sorted.count / 12])
        return max(0.05, hi - lo)
    }

    /// Evaluate bidirectional content explanation and 2D interior corroboration.
    /// Accounts for landmark quota dilution on crop-vs-full pairs without letting
    /// a sparse window ignore hundreds of unmatched landmarks on a same-size dense page.
    private func sharedContent(_ old: Self, model: Transform, rect: CGRect, inliers: [Pair],
                               fracA: Double, fracB: Double, consistentScale: Bool) -> Double? {
        let source = CGRect(x: rect.minX * model.s + model.x, y: rect.minY * model.s + model.y,
                            width: rect.width * model.s, height: rect.height * model.s)
        // Exclude fine-scale landmarks that exceed the coarser frame's Nyquist resolution.
        let a = population(in: rect, minPitch: max(0, 0.82 / model.s))
        let b = old.population(in: source, minPitch: max(0, 0.82 * model.s))
        guard a.count >= 4, b.count >= 4 else { return nil }

        // Quota-dilution caps: if one side is a small sub-region of a large image that
        // saturated its global landmark budget, cap the denser side's expected denominator
        // to what the larger parent image could allocate inside that sub-region.
        let capFromB = (old.points.count >= 360 && fracB < 0.72)
            ? max(b.count, Int((Double(b.count) * 1.25).rounded(.up)))
            : max(a.count, b.count)
        let capFromA = (points.count >= 360 && fracA < 0.72)
            ? max(a.count, Int((Double(a.count) * 1.25).rounded(.up)))
            : max(a.count, b.count)
        let denomA = max(4, min(a.count, capFromB))
        let denomB = max(4, min(b.count, capFromA))
        let scaleA = Double(denomA) / Double(max(1, a.count))
        let scaleB = Double(denomB) / Double(max(1, b.count))
        let minSamples = min(denomA, denomB)

        let side = minSamples >= 180 ? 8 : 4
        var countsA = [Int](repeating: 0, count: side * side)
        var countsB = [Int](repeating: 0, count: side * side)
        var weightedHits = [Double](repeating: 0, count: side * side)
        var rawHits = [Int](repeating: 0, count: side * side)
        func cell(_ x: Double, _ y: Double) -> Int {
            min(side - 1, max(0, Int(y * Double(side)))) * side + min(side - 1, max(0, Int(x * Double(side))))
        }

        var coreCountA = 0, coreCountB = 0
        var deepCoreA = 0, deepCoreB = 0
        for p in a {
            countsA[cell(p.x, p.y)] += 1
            if (0.18...0.82).contains(p.x) && (0.18...0.82).contains(p.y) { coreCountA += 1 }
            if (0.32...0.84).contains(p.x) && (0.24...0.76).contains(p.y) { deepCoreA += 1 }
        }
        for p in b {
            countsB[cell(p.x, p.y)] += 1
            if (0.18...0.82).contains(p.x) && (0.18...0.82).contains(p.y) { coreCountB += 1 }
            if (0.32...0.84).contains(p.x) && (0.24...0.76).contains(p.y) { deepCoreB += 1 }
        }

        var xs = [Double](), ys = [Double]()
        var coreHits = 0, deepCoreHits = 0
        for p in inliers where p.distance <= 22 {
            let x = (p.x - rect.minX) / rect.width, y = (p.y - rect.minY) / rect.height
            guard x >= 0, x < 1, y >= 0, y < 1 else { continue }
            let c = cell(x, y)
            rawHits[c] += 1
            weightedHits[c] += resampledWeight(distance: p.distance, consistentScale: consistentScale)
            xs.append(x)
            ys.append(y)
            if (0.18...0.82).contains(x) && (0.18...0.82).contains(y) { coreHits += 1 }
            if (0.32...0.84).contains(x) && (0.24...0.76).contains(y) { deepCoreHits += 1 }
        }
        guard xs.count >= 4 else { return nil }

        let mostlyIdentical = xs.count * 2 >= max(denomA, denomB)
        guard mostlyIdentical || rawHits.filter({ $0 > 0 }).count >= 3 else { return nil }

        // Compare match span against the actual landmark content span on BOTH sides
        // so single-column beside whitespace passes while sidebar-only matches fail.
        let contentSpanX = max(Self.contentSpan(a.map(\.x)), Self.contentSpan(b.map(\.x)))
        let contentSpanY = max(Self.contentSpan(a.map(\.y)), Self.contentSpan(b.map(\.y)))
        let trim = xs.count / 8
        xs.sort()
        ys.sort()
        let last = xs.count - 1 - trim
        let matchSpanX = xs[last] - xs[trim]
        let matchSpanY = ys[last] - ys[trim]
        if !mostlyIdentical {
            guard matchSpanX >= min(0.20, contentSpanX * 0.42),
                  matchSpanY >= min(0.20, contentSpanY * 0.42) else { return nil }
            if contentSpanX >= 0.50 && matchSpanX < contentSpanX * 0.34 { return nil }
            if contentSpanY >= 0.50 && matchSpanY < contentSpanY * 0.34 { return nil }
        }

        let spread = min(matchSpanX, matchSpanY)
        let resampled = consistentScale && spread >= 0.42 && xs.count >= 10

        var supportA = 0.0, supportB = 0.0
        for i in weightedHits.indices {
            supportA += min(weightedHits[i], Double(countsA[i]))
            supportB += min(weightedHits[i], Double(countsB[i]))
        }
        let densityA = min(1.0, supportA / Double(denomA))
        let densityB = min(1.0, supportB / Double(denomB))
        let density = (2.0 * densityA * densityB) / max(0.001, densityA + densityB)
        let minimumDensity = resampled ? 0.07 : (side == 8 ? 0.32 : 0.22)
        guard densityA >= minimumDensity * 0.85,
              densityB >= minimumDensity * 0.85,
              density >= minimumDensity else { return nil }

        // 1D middle bands check (rejects header+footer or left+right sidebars).
        for stride in [1, side] {
            var insideA = 0, insideB = 0, agreed = 0
            let middle = side / 4 ..< 3 * side / 4
            for i in rawHits.indices where middle.contains(i / stride % side) {
                insideA += countsA[i]
                insideB += countsB[i]
                agreed += rawHits[i]
            }
            let effectiveInside = Int(max(Double(insideA) * scaleA, Double(insideB) * scaleB).rounded())
            if effectiveInside >= 36 && agreed * (resampled ? 64 : 20) < effectiveInside { return nil }
        }

        // True 2D inner core check: perimeter-only matches (menu bar + Dock + sidebars
        // or decorative window frames) cannot pass when the 2D center is populated.
        // True 2D inner core checks: perimeter/wallpaper+sidebar matches cannot pass
        // when the 2D interior body is populated on either screenshot, even if outer
        // borders alone contain >50% of total landmarks.
        let effectiveCore = Int(max(Double(coreCountA) * scaleA, Double(coreCountB) * scaleB).rounded())
        if effectiveCore >= 24 {
            if coreHits == 0 || coreHits * (resampled ? 48 : 18) < effectiveCore {
                return nil
            }
        }
        let effectiveDeepCore = Int(max(Double(deepCoreA) * scaleA, Double(deepCoreB) * scaleB).rounded())
        if effectiveDeepCore >= 24 {
            if deepCoreHits == 0 || deepCoreHits * (resampled ? 56 : 20) < effectiveDeepCore {
                return nil
            }
        }
        return density
    }

    private func resampledWeight(distance: Int, consistentScale: Bool) -> Double {
        if consistentScale { return distance <= 16 ? 3.4 : 2.4 }
        return distance <= 14 ? 2.8 : 1.8
    }

    func match(_ old: Self) -> ComparisonMatch? {
        guard informative, old.informative, !Task.isCancelled else { return nil }
        if let match = geometricMatch(old) { return match }
        if let rescued = lowCornerDenseMatch(old) { return rescued }
        // Very small or periodic images may not yield a unique transform.
        // Only exact agreement of the complete stored descriptors can rescue
        // them. Do not infer slider alignment from a descriptor alone.
        guard !Task.isCancelled, width == old.width, height == old.height,
              overview == old.overview, chroma == old.chroma, points == old.points else { return nil }
        return ComparisonMatch(score: 1, alignment: nil, confident: false)
    }

    /// Rescue genuinely low-corner screenshots (smooth charts, photos, minimalist
    /// dialogs) when both frames have few corners and strong 32x32 dense agreement.
    private func lowCornerDenseMatch(_ old: Self) -> ComparisonMatch? {
        guard min(contentBounds.width, contentBounds.height) >= 128,
              min(old.contentBounds.width, old.contentBounds.height) >= 128,
              max(points.count, old.points.count) < 56,
              activeBlocks >= 4, old.activeBlocks >= 4 else { return nil }
        let aspect = (contentBounds.width * old.contentBounds.height)
            / max(1, contentBounds.height * old.contentBounds.width)
        guard (0.94...1.06).contains(aspect) else { return nil }
        let s = Double(old.contentBounds.width / max(1, contentBounds.width))
        guard (0.5...2.0).contains(s) else { return nil }
        let model = Transform(s: s,
                              x: Double(old.contentBounds.minX) - s * Double(contentBounds.minX),
                              y: Double(old.contentBounds.minY) - s * Double(contentBounds.minY))
        let rect = model.overlap(current: contentBounds, old: old.contentBounds)
        guard rect.width >= 28, rect.height >= 28 else { return nil }
        let global = coarseSimilarity(old)
        guard global >= 0.72, case .passed(let dense) = denseOverlap(old, model: model, rect: rect),
              dense >= 0.78 else { return nil }
        let score = 0.55 * dense + 0.45 * global
        guard score >= ComparisonMatch.minimumCandidateScore else { return nil }
        let fullRect = model.overlap(current: bounds, old: old.bounds)
        let overlap = fullRect.isEmpty ? rect : fullRect
        let alignment = ComparisonAlignment(scale: model.s, offset: CGPoint(x: model.x, y: model.y), overlap: overlap)
        return ComparisonMatch(score: score, alignment: alignment, confident: score >= ComparisonMatch.autoSelectScore)
    }

    private func geometricMatch(_ old: Self) -> ComparisonMatch? {
        let (pairs, ambiguousPoints) = correspondences(to: old)
        guard let (model, good) = Self.consensus(pairs) else {
            // If periodic self-similarity wiped out nearly all distinctive pairs across full-frame,
            // still allow identical/near-identical periodic frames as unaligned candidates.
            if ambiguousPoints.count >= max(48, points.count / 3) {
                let global = coarseSimilarity(old)
                let model = Transform(s: Double(old.contentBounds.width / max(1, contentBounds.width)),
                                      x: Double(old.contentBounds.minX - contentBounds.minX),
                                      y: Double(old.contentBounds.minY - contentBounds.minY))
                let rect = model.overlap(current: contentBounds, old: old.contentBounds)
                if global >= 0.85, case .passed(let dense) = denseOverlap(old, model: model, rect: rect), dense >= 0.85 {
                    return ComparisonMatch(score: 0.72 * dense, alignment: nil, confident: false)
                }
            }
            return nil
        }
        let rect = model.overlap(current: contentBounds, old: old.contentBounds)
        guard rect.width >= 28, rect.height >= 28 else { return nil }
        let inRectAmbiguous = ambiguousPoints.filter { rect.contains($0) }.count
        let inRectPairs = pairs.filter { rect.contains(CGPoint(x: $0.x, y: $0.y)) }.count
        let periodicAmbiguity = inRectAmbiguous >= max(36, inRectPairs * 3)

        let denseCheck = denseOverlap(old, model: model, rect: rect)
        if case .rejected = denseCheck { return nil }
        let denseScore: Double? = {
            if case .passed(let value) = denseCheck { return value }
            return nil
        }()
        // Require >= 5 geometric inliers unless dense 32x32 structure strongly corroborates 4 inliers.
        guard good.count >= 5 || (good.count == 4 && (denseScore ?? 0) >= 0.78) else { return nil }

        let area = Double(rect.width * rect.height)
        let areaA = Double(max(1, contentBounds.width * contentBounds.height))
        let areaB = Double(max(1, old.contentBounds.width * old.contentBounds.height))
        let fracA = area / areaA
        let fracB = (area * model.s * model.s) / areaB
        let coverage = max(fracA, fracB)

        var cells = Set<Int>(), independent = Set<Int>()
        var minX = 1.0, maxX = 0.0, minY = 1.0, maxY = 0.0
        var residuals = [Double]()
        for p in good {
            let x = (p.x - rect.minX) / rect.width, y = (p.y - rect.minY) / rect.height
            guard x >= -0.02, x <= 1.02, y >= -0.02, y <= 1.02 else { continue }
            let cx = min(0.999, max(0, x)), cy = min(0.999, max(0, y))
            minX = min(minX, cx); maxX = max(maxX, cx)
            minY = min(minY, cy); maxY = max(maxY, cy)
            cells.insert(Int(cy * 4) * 4 + Int(cx * 4))
            independent.insert(Int(p.y / 10) * 100_000 + Int(p.x / 10))
            residuals.append(model.residual(p))
        }
        let minIndependent = (denseScore ?? 0) >= 0.78 ? 4 : 5
        let spanX = maxX - minX, spanY = maxY - minY
        let quality = Double(good.count) / Double(max(1, pairs.count))
        guard independent.count >= minIndependent, coverage >= 0.09, quality >= 0.10,
              !residuals.isEmpty, !Task.isCancelled else { return nil }

        // Hard-reject poor geometric residuals instead of leaking unaligned false positives.
        residuals.sort()
        guard residuals[residuals.count / 2] < 1.65,
              residuals[residuals.count * 9 / 10] < 4.65 else { return nil }

        let global = coarseSimilarity(old)
        let consistentScale = abs(model.s - 1) > 0.02 && quality >= 0.45
            && (global >= 0.90 || (denseScore ?? 0) >= 0.78)
            && fracA >= 0.88 && fracB >= 0.88
        guard let support = sharedContent(old, model: model, rect: rect, inliers: good,
                                          fracA: fracA, fracB: fracB,
                                          consistentScale: consistentScale) else { return nil }

        let expectedIndependent = min(fracA, fracB) < 0.5 ? max(12.0, min(28.0, Double(min(points.count, old.points.count)) * min(fracA, fracB) * 0.45)) : 28.0
        let evidence = min(1, Double(independent.count) / expectedIndependent)
        let spread = min(1, Double(cells.count) / 10)
        let appearance = denseScore ?? max(global, support)
        let score = 0.18 * evidence + 0.16 * quality + 0.12 * spread + 0.14 * coverage
            + 0.22 * support + 0.18 * appearance
        guard score >= ComparisonMatch.minimumCandidateScore else { return nil }

        // Competing scroll motions / periodic table aliases:
        // Only survive (with alignment: nil) if dense appearance proves the frames truly match;
        // otherwise two unrelated tables sharing row spacing are rejected completely.
        let other = pairs.filter { !model.contains($0) }
        let hasCompetingAlias: Bool = {
            if periodicAmbiguity { return true }
            guard other.count >= 5, let (_, alternatives) = Self.consensus(other) else { return false }
            return alternatives.count >= max(5, good.count / 8)
        }()
        if hasCompetingAlias {
            guard (denseScore ?? global) >= 0.72, support >= 0.40 else { return nil }
            let fallbackScore = score * 0.78
            guard fallbackScore >= ComparisonMatch.minimumCandidateScore else { return nil }
            return ComparisonMatch(score: fallbackScore, alignment: nil, confident: false)
        }

        // Narrow single-column beside whitespace remains a valid candidate without unlocking
        // an under-constrained slider; wide content with narrow matches was already rejected in sharedContent.
        guard independent.count >= 8, cells.count >= 4, spanX >= 0.42, spanY >= 0.42,
              quality >= 0.13, residuals[residuals.count / 2] < 1.55,
              residuals[residuals.count * 9 / 10] < 4.5, !Task.isCancelled else {
            let unalignedScore = score * 0.78
            guard unalignedScore >= ComparisonMatch.minimumCandidateScore,
                  (denseScore ?? support) >= 0.55 else { return nil }
            return ComparisonMatch(score: unalignedScore, alignment: nil, confident: false)
        }

        let fullOverlap = model.overlap(current: bounds, old: old.bounds)
        let reportedOverlap = (contentBounds == bounds && old.contentBounds == old.bounds)
            ? fullOverlap
            : (fullOverlap.isEmpty ? rect : fullOverlap)
        let alignment = ComparisonAlignment(scale: model.s,
                                            offset: CGPoint(x: model.x, y: model.y),
                                            overlap: reportedOverlap)
        let isConfident = score >= ComparisonMatch.autoSelectScore
            && min(fracA, fracB) >= 0.42
            && (denseScore ?? 0.65) >= 0.62
        return ComparisonMatch(score: score, alignment: alignment, confident: isConfident)
    }

    /// For a pair chosen by the user, a label column alone can locate a crop
    /// even though its narrow span cannot establish a full-width wipe. Keep
    /// this separate from candidate scoring and verification for the slider.
    func linkedAlignment(with old: Self, currentImage: CGImage, oldImage: CGImage) -> ComparisonAlignment? {
        guard currentImage.width == width, currentImage.height == height,
              oldImage.width == old.width, oldImage.height == old.height,
              informative, old.informative, !Task.isCancelled else { return nil }
        // Use the same sampling grid from either preview. Quantization and
        // scale votes are more stable with the crop as the source image.
        if (bounds.width * bounds.height, width) > (old.bounds.width * old.bounds.height, old.width) {
            guard let reverse = old.registerCrop(with: self, currentImage: oldImage, oldImage: currentImage) else {
                return nil
            }
            let s = reverse.scale, d = reverse.offset, area = reverse.overlap
            return ComparisonAlignment(scale: 1 / s, offset: CGPoint(x: -d.x / s, y: -d.y / s),
                                       overlap: CGRect(x: area.minX * s + d.x, y: area.minY * s + d.y,
                                                       width: area.width * s, height: area.height * s))
        }
        return registerCrop(with: old, currentImage: currentImage, oldImage: oldImage)
    }

    private func registerCrop(with old: Self, currentImage: CGImage, oldImage: CGImage) -> ComparisonAlignment? {
        let (pairs, ambiguous) = correspondences(to: old)
        guard let (model, good) = Self.consensus(pairs), !Task.isCancelled else { return nil }
        let rect = model.overlap(current: contentBounds, old: old.contentBounds)
        let area = rect.width * rect.height
        let coverage = max(area / (contentBounds.width * contentBounds.height),
                           area * model.s * model.s / (old.contentBounds.width * old.contentBounds.height))
        guard min(rect.width, rect.height) >= 48, coverage >= 0.20 else { return nil }

        // Count independent positions, not multiple pyramid levels of one icon.
        let unique = good.filter { $0.distance <= 22 && rect.contains(CGPoint(x: $0.x, y: $0.y)) }
        let cells = Set(unique.map { Int($0.y / 12) * 100_000 + Int($0.x / 12) })
        let local = pairs.filter { rect.contains(CGPoint(x: $0.x, y: $0.y)) }
        let unclear = ambiguous.filter { rect.contains($0) }.count
        guard cells.count >= 7, unique.count * 6 >= local.count,
              unclear < max(32, local.count * 3) else { return nil }
        let spanX = Self.contentSpan(unique.map { ($0.x - rect.minX) / rect.width })
        let spanY = Self.contentSpan(unique.map { ($0.y - rect.minY) / rect.height })
        guard max(spanX, spanY) >= 0.32, min(spanX, spanY) >= 0.06 else { return nil }
        let remaining = local.filter { !model.contains($0) }
        if let (_, alternate) = Self.consensus(remaining), alternate.count * 2 >= good.count { return nil }

        // Independently verify the whole predicted intersection, not just
        // the supporting landmarks. Ignore decorative padding on either side.
        let count = Double(unique.count)
        let center = CGPoint(x: unique.reduce(0) { $0 + $1.x } / count,
                             y: unique.reduce(0) { $0 + $1.y } / count)
        // A subpixel landmark error over a short baseline can shift the far
        // end of a tall crop a couple of pixels. Keep the pivot fixed and
        // try only nearby scales that pass the same photometric proof.
        let step = min(model.s * 0.005, max(1, model.s) / max(rect.width, rect.height))
        for bias in [0.0, 2, -2] {
            if Task.isCancelled { return nil }
            let s = model.s + bias * step
            guard (0.48...2.08).contains(s) else { continue }
            let adjusted = Transform(s: s, x: model.x + (model.s - s) * center.x,
                                     y: model.y + (model.s - s) * center.y)
            let overlap = adjusted.overlap(current: contentBounds, old: old.contentBounds)
            guard !overlap.isEmpty else { continue }
            let aligned = ComparisonAlignment(scale: s, offset: CGPoint(x: adjusted.x, y: adjusted.y), overlap: overlap)
            if let result = verifyPhotometric(alignment: aligned, rect: overlap, old: old,
                                               currentImage: currentImage, oldImage: oldImage, clampToContent: true) {
                return result
            }
            if model.s == 1 { break }
        }
        return nil
    }

    /// Photometric cross-check after a candidate is selected.
    /// Evaluates the content intersection first; if a window capture changed
    /// its decorative wallpaper border, align the inner window cleanly.
    func verifiedAlignment(with old: Self, currentImage: CGImage, oldImage: CGImage) -> ComparisonAlignment? {
        guard currentImage.width == width, currentImage.height == height,
              oldImage.width == old.width, oldImage.height == old.height,
              let matched = match(old)?.alignment, !Task.isCancelled else { return nil }
        if let verified = verifyPhotometric(alignment: matched, rect: matched.overlap,
                                            old: old, currentImage: currentImage, oldImage: oldImage) {
            return verified
        }
        // If decorative window background changed (e.g., different wallpaper),
        // retry photometric verification restricted to the inner window content overlap.
        if contentBounds != bounds || old.contentBounds != old.bounds {
            let model = Transform(s: Double(matched.scale), x: Double(matched.offset.x), y: Double(matched.offset.y))
            let inner = model.overlap(current: contentBounds, old: old.contentBounds)
            if !inner.isEmpty, inner != matched.overlap {
                return verifyPhotometric(alignment: matched, rect: inner,
                                         old: old, currentImage: currentImage, oldImage: oldImage,
                                         clampToContent: true)
            }
        }
        return nil
    }

    private func verifyPhotometric(alignment: ComparisonAlignment, rect: CGRect, old: Self,
                                   currentImage: CGImage, oldImage: CGImage,
                                   clampToContent: Bool = false) -> ComparisonAlignment? {
        let source = CGRect(x: rect.minX * alignment.scale + alignment.offset.x,
                            y: rect.minY * alignment.scale + alignment.offset.y,
                            width: rect.width * alignment.scale, height: rect.height * alignment.scale)
        let reduction = min(1, alignment.scale, sqrt(1_200_000 / max(1, rect.width * rect.height)))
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
                for y in max(y0, row * h / 5)..<min(y1, (row + 1) * h / 5) {
                    for x in max(x0, col * w / 5)..<min(x1, (col + 1) * w / 5) {
                        let i = y * w + x
                        let ax = Int(a[i + 1]) - Int(a[i - 1]), ay = Int(a[i + w]) - Int(a[i - w])
                        let j = i + delta
                        let bx = Int(b[j + 1]) - Int(b[j - 1]), by = Int(b[j + w]) - Int(b[j - w])
                        let strength = max(abs(ax) + abs(ay), abs(bx) + abs(by))
                        if strength < 12 { continue }
                        energy += strength
                        agreement += max(0, strength - abs(ax - bx) - abs(ay - by))
                    }
                }
                guard energy >= 96 else { continue }
                total += energy
                shared += agreement
                if agreement * 100 >= energy * 52 { aligned += 1 }
                else if agreement * 100 < energy * 38 { unsupported += 1 }
            }
        }
        guard aligned >= 6, unsupported * 2 <= aligned, shared * 100 >= total * 58 else { return nil }
        let dx = alignment.offset.x + CGFloat(shift.x) * source.width / CGFloat(w)
        let dy = alignment.offset.y + CGFloat(shift.y) * source.height / CGFloat(h)
        let model = Transform(s: alignment.scale,
                              x: alignment.scale == 1 ? dx.rounded() : dx,
                              y: alignment.scale == 1 ? dy.rounded() : dy)
        let overlap = clampToContent
            ? model.overlap(current: contentBounds, old: old.contentBounds)
            : model.overlap(current: bounds, old: old.bounds)
        guard !overlap.isEmpty else { return nil }
        if delta == 0 && overlap == alignment.overlap { return alignment }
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

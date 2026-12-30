import Accelerate
import CoreGraphics
import Foundation

/// One downward scroll session. All calls are serialized on the capture worker.
/// Only a horizontal projection of the last accepted frame and the final pixels
/// are retained. A failed match never advances the reference frame.
final class ScrollStitcher {
    enum Result: Equatable { case appended, unchanged, noMatch, limit }

    private(set) var height = 0
    private(set) var count = 0
    private var width = 0
    private var pixels = Data()
    private var previous: Profile?
    private var indicator: ScrollIndicator?
    private var space = CGColorSpaceCreateDeviceRGB()
    private static let format = CGImageAlphaInfo.premultipliedLast.rawValue
    static let maxPixels = 46_000_000
    static let maxSide = 30_000

    /// Verify both joins before touching the composite. A transient frame
    /// alone must never advance the reference or authorize another scroll.
    private struct Bridge {
        let image: CGImage
        let first: Int
        let second: Int
        let firstCut: Int
        let secondCut: Int
    }

    private func bridge(from old: Profile, to new: Profile, through frames: [CGImage]) -> Bridge? {
        var selected: Bridge?
        for frame in frames.prefix(2) {
            guard frame.width == width, frame.height == old.rows, let mid = Profile(frame),
                  case let .aligned(a, firstCut) = mid.match(old),
                  case let .aligned(b, secondCut) = new.match(mid),
                  max(a, b) * 3 <= old.rows * 2, firstCut < b + secondCut else { continue }
            if let prior = selected {
                // Repeating rows can suggest several incompatible paths.
                guard prior.first + prior.second == a + b else { return nil }
                if max(prior.first, prior.second) <= max(a, b) { continue }
            }
            selected = Bridge(image: frame, first: a, second: b, firstCut: firstCut, secondCut: secondCut)
        }
        return selected
    }

    func append(_ image: CGImage, through frames: [CGImage] = [], automaticStep: Bool = false) -> Result {
        let w = image.width, h = image.height
        guard w >= 16, h >= 16 else { return .noMatch }
        guard w <= Self.maxSide, h <= Self.maxSide, w <= Self.maxPixels / h else { return .limit }
        if let previous, w != width || h != previous.rows { return .noMatch }
        guard let current = Profile(image) else { return .noMatch }
        let added: Int, seam: Int
        var intermediate: Bridge?
        if let previous {
            switch current.match(previous) {
            case .same: return .unchanged
            case let .aligned(delta, cut) where !automaticStep || delta <= h / 2:
                (added, seam) = (delta, cut)
            // Automatic input targets at most one fifth of the viewport.
            // Require two independent joins for an unexpectedly large jump.
            case .unknown, .aligned:
                guard let link = bridge(from: previous, to: current, through: frames) else { return .noMatch }
                intermediate = link
                (added, seam) = (link.first + link.second, link.secondCut)
            }
        } else {
            (added, seam) = (h, 0)
            if let rgb = image.colorSpace, rgb.model == .rgb { space = rgb }
        }
        let nextHeight = height + added
        guard nextHeight <= Self.maxSide, w <= Self.maxPixels / nextHeight else { return .limit }

        // Replace the bottom of the existing composite inside the verified
        // overlap. This drops a pinned footer from the old view and a pinned
        // header from the new view. The clip is integral, with no scaling.
        let stride = w * 4, rows = intermediate.map { h - $0.firstCut + $0.second } ?? (h - seam)
        pixels.count = nextHeight * stride
        let ok = pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) -> Bool in
            guard let base = bytes.baseAddress,
                  let ctx = CGContext(data: base.advanced(by: (nextHeight - rows) * stride),
                                      width: w, height: rows, bitsPerComponent: 8, bytesPerRow: stride,
                                      space: space, bitmapInfo: Self.format) else { return false }
            ctx.setBlendMode(.copy)
            ctx.interpolationQuality = .none
            // The buffer starts at the first verified cut. Quartz measures
            // from the bottom, so place the intermediate frame above the tail.
            if let link = intermediate {
                ctx.draw(link.image, in: CGRect(x: 0, y: link.second, width: w, height: h))
                ctx.clip(to: CGRect(x: 0, y: 0, width: w, height: h - seam))
            }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

            // Process only verified joins. A later frame can confirm a thumb
            // on both sides of the seam without retaining either full frame.
            let buffer = bytes.bindMemory(to: ScrollIndicator.Pixel.self)
            func check(_ frame: CGImage, offset: Int, cut: Int, end: Int) {
                let current = ScrollIndicator(frame, space: space, offset: offset, cut: cut)
                if let current, let previous = indicator, current.follows(previous, viewportHeight: h) {
                    previous.clear(buffer, width: w, until: offset + cut)
                    current.clear(buffer, width: w, until: end)
                }
                indicator = current
            }
            if let link = intermediate {
                check(link.image, offset: nextHeight - h - link.second, cut: link.firstCut, end: nextHeight - h + seam)
            }
            check(image, offset: nextHeight - h, cut: seam, end: nextHeight)
            return true
        }
        guard ok else { pixels.count = height * stride; return .noMatch }
        width = w
        height = nextHeight
        count += intermediate == nil ? 1 : 2
        previous = current
        return .appended
    }

    /// Borrow the stitched pixels for this synchronous resize. Only the small
    /// result escapes the worker, so a live preview never pins or copies the
    /// large backing store when the next screen is appended.
    func preview(maxWidth: Int, maxHeight: Int) -> CGImage? {
        guard count > 0, maxWidth > 0, maxHeight > 0 else { return nil }
        let ratio = min(1, Double(maxWidth) / Double(width), Double(maxHeight) / Double(height))
        let w = max(1, Int((Double(width) * ratio).rounded()))
        let h = max(1, Int((Double(height) * ratio).rounded()))
        guard let bitmap = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: space, bitmapInfo: Self.format), let dst = bitmap.data else { return nil }
        let success = pixels.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Bool in
            guard let address = bytes.baseAddress else { return false }
            // Very long captures can exceed 180 MB. Sample at least six
            // source rows per preview row on those pages instead of scanning
            // the whole image again. The full-resolution export is untouched.
            let stride = max(1, height / (h * 6))
            var input = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: address),
                                      height: vImagePixelCount(height / stride), width: vImagePixelCount(width),
                                      rowBytes: width * 4 * stride)
            var output = vImage_Buffer(data: dst, height: vImagePixelCount(h), width: vImagePixelCount(w),
                                       rowBytes: bitmap.bytesPerRow)
            // Scaling treats all four 8-bit channels identically, including RGBA.
            return vImageScale_ARGB8888(&input, &output, nil, vImage_Flags(kvImageNoFlags)) == kvImageNoError
        }
        return success ? bitmap.makeImage() : nil
    }

    func output() -> CGImage? {
        guard count > 0, let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: Self.format),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    private enum Match { case same, unknown, aligned(Int, Int) }

    /// Preserve every physical row. Horizontal subsampling is used only for
    /// finding registration; the projection never becomes part of the export.
    private struct Profile {
        typealias Color = SIMD4<UInt8>
        let cols: Int, rows: Int
        let rgb: [Color]

        init?(_ image: CGImage) {
            let w = min(144, image.width), h = image.height
            var samples = [Color](repeating: .zero, count: w * h)
            let ok = samples.withUnsafeMutableBytes { raw -> Bool in
                guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h,
                                          bitsPerComponent: 8, bytesPerRow: w * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: ScrollStitcher.format) else { return false }
                ctx.interpolationQuality = .low
                ctx.setBlendMode(.copy)
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            guard ok else { return nil }
            cols = w
            rows = h
            rgb = samples
        }

        @inline(__always) private func diff(_ a: Color, _ b: Color) -> Int {
            max(abs(Int(a.x) - Int(b.x)), abs(Int(a.y) - Int(b.y)), abs(Int(a.z) - Int(b.z)))
        }

        private struct Anchor {
            let x: Int, y: Int
            let before: Color, center: Color, after: Color, left: Color, right: Color
            let tolerance: Int
        }

        // Pick changing, vertically distinctive samples, spread over the
        // viewport rather than just its center. Static UI, white margins and
        // the outer scrollbar strips do not vote for a displacement.
        private var inner: Range<Int> {
            let margin = max(2, cols / 22)
            return margin..<(cols - margin)
        }

        // Smooth tint changes in translucent sidebars must not turn every
        // empty scanline into a competing landmark.
        private static let noiseFloor = 5

        // An exact match may skip the stroke veto only *after* the color
        // pass has resolved reverse motion and competing offsets. A repeated
        // row pattern alone is never evidence of a unique displacement.
        private func identical(to old: Profile, displacement: Int) -> Bool {
            let offset = displacement * cols * MemoryLayout<Color>.stride
            return rgb.withUnsafeBytes { a in
                old.rgb.withUnsafeBytes { b in
                    guard let left = a.baseAddress, let right = b.baseAddress,
                          offset >= 0, offset < a.count, a.count == b.count else { return false }
                    return memcmp(left, right.advanced(by: offset), a.count - offset) == 0
                }
            }
        }

        func match(_ old: Profile) -> Match {
            if identical(to: old, displacement: 0) { return .same }
            let primary = matchColors(old)
            if case .same = primary { return primary }
            if case let .aligned(d, _) = primary, identical(to: old, displacement: d) { return primary }
            guard rows >= 96, cols >= 36 else { return primary }
            // The central section is independent of pinned headers, footers
            // and scroll indicators. A flat region changing color in place
            // (for example an animated panel) should not vote for movement.
            let body = (rows / 6)..<(rows - rows / 6)
            let span = (cols / 10)..<(cols - cols / 10)
            var masked = [Bool](repeating: false, count: cols)
            for x in span {
                var run = 0, offset = 0
                for y in body {
                    let i = y * cols + x
                    let value = Int(rgb[i].y) - Int(old.rgb[i].y)
                    if abs(value) >= 35, abs(value - offset) <= 6 {
                        run += 1
                        if run >= rows / 12 {
                            masked[x] = true
                            break
                        }
                    } else {
                        run = 0
                        offset = value
                    }
                }
            }
            let xs = span.filter { !masked[$0 - 1] && !masked[$0] && !masked[$0 + 1] }
            guard xs.count >= cols / 2 else { return primary }
            let current = strokes(body, xs), prior = old.strokes(body, xs)

            // Normalized squared error of signed horizontal edges. Flat
            // background area contributes no weight. A match requires strokes
            // at multiple heights, not just identical horizontal separators.
            func assess(_ d: Int) -> (error: Int, cut: Int, points: Int, lines: Int, spread: Int)? {
                let band = (body.lowerBound + max(0, -d))..<(body.upperBound - max(0, d))
                var energy = 0, residual = 0, points = 0, lines = 0
                var first = rows, last = -1, best = Int.max, cut = 0
                let middle = (band.lowerBound + band.upperBound) / 2
                for y in band {
                    var hits = 0, cost = abs(y - middle) * 2
                    for x in xs {
                        let i = y * cols + x, j = i + d * cols
                        let a = Int(current[i]), b = Int(prior[j])
                        let edge = max(abs(a), abs(b))
                        if edge < 12 { continue }
                        if d != 0, max(abs(a - Int(prior[i])), abs(b - Int(current[j]))) < 12 { continue }
                        let error = abs(a - b)
                        points += 1
                        energy += a * a + b * b
                        residual += error * error
                        if error < 10 + edge / 4 { hits += 1 }
                        cost += error + edge / 8
                    }
                    if hits >= 3 {
                        first = min(y, first)
                        last = y
                        lines += 1
                    }
                    if cost < best { best = cost; cut = y }
                }
                guard energy > 0 else { return nil }
                return (residual * 10_000 / energy, cut, points, lines, last - first)
            }

            // Identical card backgrounds can conceal changed labels. Veto
            // such a color match only when the text gives contrary evidence.
            if case let .aligned(d, _) = primary {
                if d >= body.count { return primary }
                if let fit = assess(d), fit.points >= 80, fit.error >= 1700 { return .unknown }
                return primary
            }
            if let fit = assess(0), fit.error < 180, fit.lines >= 15, fit.spread >= rows / 6 { return .same }

            var anchors = [(index: Int, value: Int)]()
            for y in body {
                var peak = 0, index = 0
                for x in xs {
                    let i = y * cols + x
                    let contrast = min(abs(Int(current[i])), abs(Int(current[i] - prior[i])))
                    if contrast > peak { peak = contrast; index = i }
                }
                if peak >= 25 { anchors.append((index, Int(current[index]))) }
            }
            guard anchors.count >= 12 else { return .unknown }
            if anchors.count > 160 { anchors = (0..<160).map { anchors[$0 * anchors.count / 160] } }
            var candidates = [(delta: Int, support: Int)]()
            let reach = rows * 5 / 12
            for d in -reach...reach where d != 0 {
                var votes = 0, eligible = 0
                for anchor in anchors {
                    let j = anchor.index + d * cols
                    guard j >= body.lowerBound * cols, j < body.upperBound * cols else { continue }
                    eligible += 1
                    if abs(anchor.value - Int(prior[j])) <= 10 + abs(anchor.value) / 3 { votes += 1 }
                }
                if votes >= 8, votes * 2 >= eligible { candidates.append((d, votes * 100 / eligible)) }
            }

            // Bound the expensive comparisons. Reject a tie, including a
            // competing reverse displacement or a repeating template.
            candidates.sort { $0.support > $1.support }
            guard let top = candidates.first, top.support >= 70,
                  candidates.count <= 12 || candidates[12].support < top.support - 3 else { return .unknown }
            var best = Int.max, second = Int.max, displacement = 0, cut = 0
            for (d, support) in candidates.prefix(12) where support >= top.support - 20 {
                guard let fit = assess(d), fit.points >= 80, fit.lines >= 12,
                      fit.spread >= min(rows / 6, (body.count - abs(d)) / 3) else { continue }
                if fit.error < best {
                    second = best
                    best = fit.error
                    displacement = d
                    cut = fit.cut
                } else {
                    second = min(second, fit.error)
                }
            }
            guard displacement > 0, best < 230, second - best > 140 else { return .unknown }
            return .aligned(displacement, cut)
        }

        // Smooth the edge profile vertically to tolerate subtle text
        // rerasterization while retaining one sample per physical row.
        private func strokes(_ body: Range<Int>, _ xs: [Int]) -> [Int16] {
            var grid = [Int16](repeating: 0, count: rgb.count)
            for y in (body.lowerBound - 1)...body.upperBound {
                for x in xs {
                    let i = y * cols + x
                    let a = rgb[i + 1], b = rgb[i - 1]
                    let g = (Int(a.x) - Int(b.x) + 2 * (Int(a.y) - Int(b.y)) + Int(a.z) - Int(b.z)) / 4
                    grid[i] = Int16(max(-96, min(g, 96)))
                }
            }
            for y in body {
                for x in xs {
                    let i = y * cols + x
                    grid[i] = (grid[i - cols] + 2 * grid[i] + grid[i + cols]) / 4
                }
            }
            return grid
        }

        private func matchColors(_ old: Profile) -> Match {
            var anchors = [Anchor]()
            var first = rows, last = -1, changes = 0, strongChanges = 0
            let xs = inner
            for y in 1..<(rows - 1) {
                var best = 0, offset = 0, edge = 0
                for x in xs {
                    let i = y * cols + x
                    let movement = diff(rgb[i], old.rgb[i])
                    if movement < 2 { continue }
                    changes += 1
                    if movement <= Self.noiseFloor { continue }
                    if movement > 40 { strongChanges += 1 }
                    first = min(first, y)
                    last = y
                    let contrast = max(diff(rgb[i], rgb[i - cols]), diff(rgb[i], rgb[i + cols]))
                    // Vary the tie-breaker along the row. Repeated prefixes
                    // in lists and code should not win every vote.
                    let strength = min(contrast, movement)
                    guard strength > Self.noiseFloor else { continue }
                    let score = strength * cols + (x * 37 + y * 53) % cols
                    if score > best {
                        best = score
                        edge = contrast
                        offset = i
                    }
                }
                if best != 0 {
                    anchors.append(Anchor(x: offset % cols, y: y, before: rgb[offset - cols], center: rgb[offset],
                                          after: rgb[offset + cols], left: rgb[offset - 2], right: rgb[offset + 2],
                                          tolerance: max(Self.noiseFloor, min(24, edge / 8))))
                }
            }
            if changes < max(4, rows * cols / 20_000) { return .same }
            // A hover highlight may fade when scrolling stops. Require
            // stationary lettering inside that strip, not just a quiet page.
            if last - first < rows / 3, strongChanges <= max(4, rows * cols / 1000) {
                let strip = first <= last ? first...last : 1...(rows - 2)
                if matchingEdges(old, delta: 0, band: strip) { return .same }
            }
            let minimum = max(6, rows / 6)
            guard last - first >= 3, anchors.count >= 3 else { return .unknown }
            // Fixed cost per candidate, even on Retina and 5K displays.
            if anchors.count > 160 {
                anchors = (0..<160).map { anchors[$0 * anchors.count / 160] }
            }

            // Count votes for both directions. A reverse movement cannot be
            // appended below the document, even if a repeating row lines up.
            var candidates = [(shift: Int, support: Int)]()
            let reach = min(rows - minimum, last - first)
            // Anchors are sorted by row. As d advances both ends of the
            // eligible range move left, so each boundary crosses at most
            // 160 anchors over the entire search. Stop scoring an offset
            // once too many votes are already lost for it to qualify.
            var lower = anchors.count, upper = anchors.count
            for d in -reach...reach where d != 0 {
                // Three votes from the edge of a clipped icon can score 100%
                // and displace a well-supported shorter movement. Filter these
                // jumps before ranking, in both directions.
                if abs(d) > rows / 2, last - first + 1 - abs(d) < rows / 8 { continue }
                while lower > 0 && anchors[lower - 1].y + d >= first { lower -= 1 }
                while upper > lower && anchors[upper - 1].y + d > last { upper -= 1 }
                let eligible = upper - lower
                guard eligible >= 3 else { continue }
                let needed = max(3, (eligible + 1) / 2)
                var votes = 0
                for index in lower..<upper {
                    let a = anchors[index]
                    let i = (a.y + d) * cols + a.x
                    if diff(a.center, old.rgb[i]) <= a.tolerance &&
                        diff(a.before, old.rgb[i - cols]) <= a.tolerance &&
                        diff(a.after, old.rgb[i + cols]) <= a.tolerance &&
                        diff(a.left, old.rgb[i - 2]) <= a.tolerance &&
                        diff(a.right, old.rgb[i + 2]) <= a.tolerance {
                        votes += 1
                    } else if votes + upper - index - 1 < needed { break }
                }
                guard votes >= needed else { continue }
                candidates.append((d, votes * 100 / eligible))
            }

            // Similar lines can share a prefix. Check actual differences
            // across the width for the strongest candidates. Cap work for
            // repetitive backgrounds with no unique registration.
            guard let support = candidates.map(\.support).max() else { return .unknown }
            let contenders = candidates.filter { $0.support >= support - max(6, (100 - support) / 2) }
            guard contenders.count <= 20 else { return .unknown }
            var best = Int.max, second = Int.max, displacement = 0, cut = 0
            for (d, _) in contenders {
                let delta = abs(d), band = first...(last - delta)
                let fit = d > 0 ? verify(old, delta: delta, band: band)
                                : old.verify(self, delta: delta, band: band)
                guard let fit else { continue }
                // A highlighted row can dominate the raw color error in an
                // otherwise sparse column. Only recheck an unambiguous forward
                // vote with substantial overlap and matching edge structure.
                if fit.error >= 2500 {
                    guard contenders.count == 1, d > 0, fit.error < 6500,
                          band.count >= rows / 3, matchingEdges(old, delta: d, band: band)
                    else { continue }
                }
                if fit.error < best {
                    second = best
                    best = fit.error
                    displacement = d
                    cut = fit.seam
                } else {
                    second = min(second, fit.error)
                }
            }
            // A long jump supported only by near-identical list templates
            // requires an exact match. Otherwise retry in the document body.
            if displacement > rows / 2, best > 0 { return .unknown }
            guard displacement > 0, second - best > max(3, best / 10) else { return .unknown }
            return .aligned(displacement, cut)
        }

        // Compare signed vertical gradients so a local tint cancels but
        // strokes, including their direction, must still register. A single
        // long horizontal rule gets a bounded vote, never a whole line of text.
        private func matchingEdges(_ old: Profile, delta: Int, band: ClosedRange<Int>) -> Bool {
            var first = rows, last = -1, lines = 0, good = 0, bad = 0
            for y in band {
                var hits = 0, misses = 0
                for x in inner {
                    let i = y * cols + x, j = i + delta * cols
                    let a = rgb[i], b = rgb[i - cols], c = old.rgb[j], d = old.rgb[j - cols]
                    let contrast = max(diff(a, b), diff(c, d))
                    guard contrast >= 24 else { continue }
                    if delta > 0, max(diff(a, old.rgb[i]), diff(c, rgb[j])) <= Self.noiseFloor { continue }
                    let error = max(abs(Int(a.x) - Int(b.x) - Int(c.x) + Int(d.x)),
                                    abs(Int(a.y) - Int(b.y) - Int(c.y) + Int(d.y)),
                                    abs(Int(a.z) - Int(b.z) - Int(c.z) + Int(d.z)))
                    if error < 8 + contrast / 6 { hits += 1 } else { misses += 1 }
                }
                if hits >= 3 {
                    lines += 1
                    first = min(first, y)
                    last = y
                }
                good += min(hits, cols / 4)
                bad += min(misses, cols / 4)
            }
            return lines >= 10 && last - first >= (delta == 0 ? 10 : rows / 6) && bad * 4 < good
        }

        // Verify the *whole* moving region, not just landmark pixels. Prefer
        // a quiet join near its center; never blend or stretch characters.
        private func verify(_ old: Profile, delta: Int, band: ClosedRange<Int>) -> (error: Int, seam: Int)? {
            var total = 0, bad = 0, seam = 0, best = Int.max
            let middle = (band.lowerBound + band.upperBound) / 2
            // A fading pinned header can have the smallest absolute residual.
            // Score the full overlap, but choose the join only in its middle
            // half, away from the new header and the previous footer.
            let margin = min(rows / 6, (rows - delta) / 3)
            let lower = min(middle, max(band.lowerBound + band.count / 4, margin))
            let upper = max(middle, min(band.upperBound - band.count / 4, rows - delta - margin))
            for y in band {
                var residual = 0, edges = 0
                for x in inner {
                    let i = y * cols + x, j = i + delta * cols
                    let motion = max(diff(old.rgb[i], rgb[i]), diff(old.rgb[j], rgb[j]))
                    if motion <= Self.noiseFloor { continue }
                    let error = diff(rgb[i], old.rgb[j])
                    let weight = min(64, motion)
                    bad += min(weight, max(0, error - 4))
                    total += weight
                    residual += min(32, error)
                    edges += min(8, diff(rgb[i], rgb[i - cols]))
                }
                let cost = residual * 16 + edges + abs(y - middle) * 2
                if y >= lower, y <= upper, cost < best { best = cost; seam = y }
            }
            guard total > 0 else { return nil }
            return (bad * 10_000 / total, seam)
        }
    }
}

import Accelerate
import CoreGraphics
import Foundation

/// A compact, versioned index. Locations are in original image pixels, with
/// (0, 0) at the top left. No display thumbnail is used to extract landmarks.
/// Version 2 adds a content-region ROI (excluding decorative window wallpaper
/// padding) and a 32x32 luma + 16x16 chroma dense overview for overlap checks.
struct ComparisonFeatures: Sendable {
    static let version = 2
    static let maximumPoints = 1_008
    static let overviewSide = 32
    static let chromaSide = 16
    static let overviewCount = overviewSide * overviewSide
    static let chromaPlaneCount = chromaSide * chromaSide
    static let chromaCount = chromaPlaneCount * 2
    private static let headerScalarsSize = 32
    private static let headerSize = headerScalarsSize + overviewCount + chromaCount
    private static let pointSize = 28

    let width: Int
    let height: Int
    let contentRect: CGRect
    let hash: UInt64
    let edgeHash: UInt64
    let overview: [UInt8]
    let chroma: [UInt8]
    let points: [Landmark]
    let activeBlocks: Int

    var bounds: CGRect { CGRect(x: 0, y: 0, width: width, height: height) }
    var contentBounds: CGRect { contentRect }
    var informative: Bool { points.count >= 4 || activeBlocks >= 4 }

    struct Landmark: Sendable, Equatable {
        let x: Float, y: Float, pitch: Float
        let a: UInt64, b: UInt64
    }

    // Six independent 20-bit projections across the 128-bit descriptor.
    // 20-bit keys substantially improve recall under minor resampling or
    // manual crop offsets while keeping false bucket collisions low.
    var keys: [UInt32] {
        var distinct = Set<UInt32>()
        distinct.reserveCapacity(points.count * 6 + 4)
        for point in points {
            for proj in 0..<6 {
                let word = proj < 3 ? point.a : point.b
                let shift = (proj % 3) * 21
                let sub = UInt32(truncatingIfNeeded: word >> shift) & 0x000f_ffff
                guard (4...16).contains(sub.nonzeroBitCount) else { continue }
                distinct.insert(sub | (UInt32(proj) << 20))
            }
        }
        if points.count < 24 && activeBlocks >= 4 {
            for proj in 0..<3 {
                let sub = UInt32(truncatingIfNeeded: edgeHash >> (proj * 21)) & 0x000f_ffff
                if (3...17).contains(sub.nonzeroBitCount) {
                    distinct.insert(sub | (UInt32(6 + proj) << 20))
                }
            }
        }
        return distinct.sorted()
    }

    /// Store little-endian scalars, not the in-memory layout of Swift structs.
    var encoded: Data {
        var bytes = Data(capacity: Self.headerSize + points.count * Self.pointSize)
        func put<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
        }
        put(UInt32(Self.version))
        put(UInt32(width))
        put(UInt32(height))
        put(UInt32(points.count))
        put(UInt32(max(0, Int(contentRect.minX.rounded()))))
        put(UInt32(max(0, Int(contentRect.minY.rounded()))))
        put(UInt32(max(1, Int(contentRect.width.rounded()))))
        put(UInt32(max(1, Int(contentRect.height.rounded()))))
        bytes.append(contentsOf: overview)
        bytes.append(contentsOf: chroma)
        for p in points {
            put(p.x.bitPattern)
            put(p.y.bitPattern)
            put(p.pitch.bitPattern)
            put(p.a)
            put(p.b)
        }
        return bytes
    }

    init?(data: Data) {
        guard data.count >= Self.headerSize else { return nil }
        let parsed: ComparisonFeatures? = data.withUnsafeBytes { raw in
            var cursor = 0
            func get<T: FixedWidthInteger>(_ type: T.Type) -> T {
                defer { cursor += MemoryLayout<T>.size }
                return T(littleEndian: raw.loadUnaligned(fromByteOffset: cursor, as: type))
            }
            guard get(UInt32.self) == Self.version else { return nil }
            let w = Int(get(UInt32.self)), h = Int(get(UInt32.self)), n = Int(get(UInt32.self))
            let cx = Int(get(UInt32.self)), cy = Int(get(UInt32.self))
            let cw = Int(get(UInt32.self)), ch = Int(get(UInt32.self))
            guard w > 0, h > 0, n >= 0, n <= Self.maximumPoints,
                  cw > 0, ch > 0, cx >= 0, cy >= 0, cx <= w - cw, cy <= h - ch,
                  raw.count == Self.headerSize + n * Self.pointSize else { return nil }
            let overviewEnd = cursor + Self.overviewCount
            let overview = Array(raw[cursor..<overviewEnd])
            let chromaEnd = overviewEnd + Self.chromaCount
            let chroma = Array(raw[overviewEnd..<chromaEnd])
            cursor = chromaEnd
            var points = [Landmark]()
            points.reserveCapacity(n)
            for _ in 0..<n {
                let x = Float(bitPattern: get(UInt32.self)), y = Float(bitPattern: get(UInt32.self))
                let pitch = Float(bitPattern: get(UInt32.self))
                guard (0...Float(w)).contains(x), (0...Float(h)).contains(y),
                      (1...16).contains(pitch) else { return nil }
                points.append(Landmark(x: x, y: y, pitch: pitch, a: get(UInt64.self), b: get(UInt64.self)))
            }
            let roi = CGRect(x: cx, y: cy, width: cw, height: ch)
            return ComparisonFeatures(width: w, height: h, contentRect: roi, overview: overview,
                                      chroma: chroma, points: points)
        }
        guard let parsed else { return nil }
        self = parsed
    }

    private init(width: Int, height: Int, contentRect: CGRect, overview: [UInt8],
                 chroma: [UInt8], points: [Landmark]) {
        self.width = width
        self.height = height
        self.contentRect = contentRect
        self.overview = overview
        self.chroma = chroma
        self.points = points

        let s = Self.overviewSide
        // Downsample 32x32 luma into 16x16 means for stable 64-bit brightness dHash.
        var luma16 = [Int](repeating: 0, count: 256)
        for y in 0..<16 {
            for x in 0..<16 {
                let i = (y * 2) * s + (x * 2)
                luma16[y * 16 + x] = (Int(overview[i]) + Int(overview[i + 1])
                    + Int(overview[i + s]) + Int(overview[i + s + 1]) + 2) >> 2
            }
        }
        var brightnessHash: UInt64 = 0
        for y in 0..<8 {
            for x in 0..<8 {
                let i = y * 32 + x * 2
                let d = x.isMultiple(of: 2) ? 1 : 16
                let p = x.isMultiple(of: 2) ? 16 : 1
                let first = luma16[i] + luma16[i + p]
                let second = luma16[i + d] + luma16[i + d + p]
                brightnessHash = (brightnessHash << 1) | (first > second + 2 ? 1 : 0)
            }
        }
        self.hash = brightnessHash

        // 8x8 block gradient-energy map (each block is 4x4 texels of 32x32 overview).
        var blockEnergies = [Int](repeating: 0, count: 64)
        var nonFlat16 = 0
        for by in 0..<8 {
            for bx in 0..<8 {
                var energy = 0
                for dy in 0..<4 {
                    let y = by * 4 + dy
                    let yNext = min(s - 1, y + 1)
                    for dx in 0..<4 {
                        let x = bx * 4 + dx
                        let xNext = min(s - 1, x + 1)
                        let c = Int(overview[y * s + x])
                        energy += abs(Int(overview[y * s + xNext]) - c) + abs(Int(overview[yNext * s + x]) - c)
                    }
                }
                blockEnergies[by * 8 + bx] = energy
            }
        }
        for qy in 0..<4 {
            for qx in 0..<4 {
                let e = blockEnergies[(qy * 2) * 8 + (qx * 2)]
                    + blockEnergies[(qy * 2) * 8 + (qx * 2 + 1)]
                    + blockEnergies[(qy * 2 + 1) * 8 + (qx * 2)]
                    + blockEnergies[(qy * 2 + 1) * 8 + (qx * 2 + 1)]
                if e >= 96 { nonFlat16 += 1 }
            }
        }
        self.activeBlocks = nonFlat16

        var structureHash: UInt64 = 0
        for by in 0..<8 {
            for bx in 0..<8 {
                let cur = blockEnergies[by * 8 + bx]
                let neighbor = bx.isMultiple(of: 2)
                    ? blockEnergies[by * 8 + ((bx + 1) & 7)]
                    : blockEnergies[((by + 1) & 7) * 8 + bx]
                structureHash = (structureHash << 1) | (cur > neighbor + 16 ? 1 : 0)
            }
        }
        self.edgeHash = structureHash
    }

    static func sanitizeContentRect(_ candidate: CGRect?, width: Int, height: Int) -> CGRect {
        let full = CGRect(x: 0, y: 0, width: width, height: height)
        guard let candidate, candidate.origin.x.isFinite, candidate.origin.y.isFinite,
              candidate.width.isFinite, candidate.height.isFinite else { return full }
        // Clamp before conversion, as even finite cached coordinates can exceed Int.max.
        func pixel(_ value: CGFloat, limit: Int) -> Int {
            Int(min(CGFloat(limit), max(0, value)).rounded())
        }
        let minX = pixel(candidate.minX, limit: width)
        let minY = pixel(candidate.minY, limit: height)
        let maxX = pixel(candidate.maxX, limit: width)
        let maxY = pixel(candidate.maxY, limit: height)
        guard maxX - minX >= 24, maxY - minY >= 24 else { return full }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    static func extract(_ image: CGImage, contentRect: CGRect? = nil) -> ComparisonFeatures {
        let w = image.width, h = image.height
        let roi = sanitizeContentRect(contentRect, width: w, height: h)
        let (overview, chroma) = extractOverview(image, rect: roi)
        var points = [Landmark]()
        let rw = Double(roi.width), rh = Double(roi.height)
        let area = rw * rh
        // Half-octave pyramid steps eliminate blind spots around 1.1x-1.25x zoom
        // while keeping long captures bounded by area rather than longest side.
        let levels = [1.0, 0.75, 0.5, 0.375, 0.25, 0.1875, 0.125, 0.09375, 0.0625]
        let scales = Array(levels.filter { area * $0 * $0 <= 3_000_000 && min(rw, rh) * $0 >= 42 }.prefix(6))
        let limit = min(maximumPoints, area > 9_000_000 ? 1_008 : area > 600_000 ? 896 : 576)
        var base: ComparisonGray?
        for (index, scale) in scales.enumerated() {
            if Task.isCancelled { break }
            let width = Int((rw * scale).rounded()), height = Int((rh * scale).rounded())
            guard let plane = base?.scaled(width: width, height: height)
                ?? ComparisonGray(image, width: width, height: height, rect: roi) else { break }
            if index == 0 { base = plane }
            let remaining = max(0, limit - points.count)
            guard remaining > 0 else { break }
            let quota = remaining / (scales.count - index)
            let level = landmarks(plane, quota: quota,
                                  originX: Float(roi.minX), originY: Float(roi.minY),
                                  xStep: Float(rw) / Float(width), yStep: Float(rh) / Float(height))
            points.append(contentsOf: level)
        }
        return ComparisonFeatures(width: w, height: h, contentRect: roi, overview: overview,
                                  chroma: chroma, points: points)
    }

    private static func extractOverview(_ image: CGImage, rect: CGRect) -> ([UInt8], [UInt8]) {
        let s = overviewSide
        let superScale = 8
        let big = s * superScale // 256x256 intermediate prevents point-sampling Moiré on 4K UI lines
        var rgba = [UInt8](repeating: 255, count: big * big * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ok = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: big, height: big, bitsPerComponent: 8,
                                          bytesPerRow: big * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  rect.width > 0, rect.height > 0 else { return false }
            context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: big, height: big))
            let sx = CGFloat(big) / rect.width, sy = CGFloat(big) / rect.height
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: -rect.minX * sx, y: (rect.maxY - CGFloat(image.height)) * sy,
                                           width: CGFloat(image.width) * sx, height: CGFloat(image.height) * sy))
            return true
        }
        guard ok else {
            return ([UInt8](repeating: 0, count: overviewCount),
                    [UInt8](repeating: 128, count: chromaCount))
        }
        var r32 = [Int](repeating: 0, count: overviewCount)
        var g32 = [Int](repeating: 0, count: overviewCount)
        var b32 = [Int](repeating: 0, count: overviewCount)
        var luma = [UInt8](repeating: 0, count: overviewCount)
        for oy in 0..<s {
            for ox in 0..<s {
                var rs = 0, gs = 0, bs = 0
                let baseY = oy * superScale, baseX = ox * superScale
                for dy in 0..<superScale {
                    let rowOffset = ((baseY + dy) * big + baseX) * 4
                    for dx in 0..<superScale {
                        let idx = rowOffset + dx * 4
                        rs += Int(rgba[idx])
                        gs += Int(rgba[idx + 1])
                        bs += Int(rgba[idx + 2])
                    }
                }
                let r = (rs + 32) >> 6, g = (gs + 32) >> 6, b = (bs + 32) >> 6
                let out = oy * s + ox
                r32[out] = r; g32[out] = g; b32[out] = b
                luma[out] = UInt8(clamping: (77 * r + 150 * g + 29 * b + 128) >> 8)
            }
        }
        var chroma = [UInt8](repeating: 128, count: chromaCount)
        let cs = chromaSide
        for cy in 0..<cs {
            for cx in 0..<cs {
                let i0 = (cy * 2) * s + (cx * 2)
                let r = (r32[i0] + r32[i0 + 1] + r32[i0 + s] + r32[i0 + s + 1] + 2) >> 2
                let g = (g32[i0] + g32[i0 + 1] + g32[i0 + s] + g32[i0 + s + 1] + 2) >> 2
                let b = (b32[i0] + b32[i0 + 1] + b32[i0 + s] + b32[i0 + s + 1] + 2) >> 2
                let co = 128 + ((r - b) >> 1)
                let cg = 128 + ((g - ((r + b) >> 1)) >> 1)
                let out = cy * cs + cx
                chroma[out] = UInt8(clamping: co)
                chroma[chromaPlaneCount + out] = UInt8(clamping: cg)
            }
        }
        return (luma, chroma)
    }

    private struct Corner {
        var score = 0
        var x = 0, y = 0
    }

    // FAST-style contiguous arc test. Checking diametrically opposite
    // samples first rejects flat patches and long edges before the loop.
    private static func strength(_ center: UnsafePointer<UInt8>, _ w: Int, _ ring: [Int]) -> Int {
        let c = Int(center.pointee)
        let threshold = 8
        if abs(c - Int(center[3])) <= threshold && abs(c - Int(center[-3])) <= threshold { return 0 }
        if abs(c - Int(center[3*w])) <= threshold && abs(c - Int(center[-3*w])) <= threshold { return 0 }
        let d = w * 2
        if abs(c - Int(center[d+2])) <= threshold && abs(c - Int(center[-d-2])) <= threshold { return 0 }
        if abs(c - Int(center[d-2])) <= threshold && abs(c - Int(center[2-d])) <= threshold { return 0 }
        var bright = 0, dark = 0, sum = 0
        for i in 0..<24 {
            let delta = Int(center[ring[i & 15]]) - c
            if i < 16 { sum += abs(delta) }
            bright = delta > threshold ? bright + 1 : 0
            dark = delta < -threshold ? dark + 1 : 0
            if bright >= 9 || dark >= 9 {
                if i < 15 {
                    for j in (i+1)..<16 { sum += abs(Int(center[ring[j]]) - c) }
                }
                return sum
            }
        }
        return 0
    }

    // Multi-ring upright BRIEF tests (radii 6, 12, 18). Larger outer pairs
    // capture inter-glyph/widget context rather than single-stroke corners.
    private static let pattern: [(Int, Int, Int, Int)] = {
        var seed: UInt64 = 0x87a9_b10d_7df0
        func offset(_ radius: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 32) % UInt64(2 * radius + 1)) - radius
        }
        return (0..<128).map { i in
            let r = i.isMultiple(of: 3) ? 7 : 15
            return (offset(r), offset(r), offset(r), offset(r))
        }
    }()

    private static func landmarks(_ plane: ComparisonGray, quota: Int,
                                  originX: Float, originY: Float,
                                  xStep: Float, yStep: Float) -> [Landmark] {
        let w = plane.width, h = plane.height
        let margin = 16
        guard w > 2 * margin + 4, h > 2 * margin + 4, quota > 0 else { return [] }
        let ring = [-3*w, 1-3*w, 2-2*w, 3-w, 3, 3+w, 2+2*w, 1+3*w,
                    3*w, 3*w-1, 2*w-2, w-3, -3, -w-3, -2*w-2, -3*w-1]
        let tests = pattern.map { ($0.0 + w * $0.1, $0.2 + w * $0.3) }
        let cell = max(9, Int(sqrt(Double((w - 2 * margin) * (h - 2 * margin)) / Double(quota))))
        let cols = (w - 2 * margin + cell - 1) / cell
        let rows = (h - 2 * margin + cell - 1) / cell
        let blurred = plane.smoothed()
        return blurred.withUnsafeBufferPointer { buffer in
            guard let origin = buffer.baseAddress else { return [] }
            var corners = [Corner]()
            var filledCells = [Bool](repeating: false, count: rows * cols)
            for row in 0..<rows {
                if Task.isCancelled { return [] }
                let y0 = margin + row * cell
                for col in 0..<cols {
                    let x0 = margin + col * cell
                    var best = Corner()
                    for y in y0..<min(h - margin, y0 + cell) {
                        let line = origin + y * w
                        for x in x0..<min(w - margin, x0 + cell) {
                            let score = strength(line + x, w, ring)
                            if score > best.score { best = Corner(score: score, x: x, y: y) }
                        }
                    }
                    if best.score > 0 {
                        corners.append(best)
                        filledCells[row * cols + col] = true
                    }
                }
            }
            // Fallback for low-corner screenshots (smooth charts, photos, minimalist cards):
            // supplement empty cells with strong local 2D gradient peaks.
            if corners.count < max(12, quota / 3) {
                for row in 0..<rows {
                    if Task.isCancelled { return [] }
                    let y0 = margin + row * cell
                    for col in 0..<cols where !filledCells[row * cols + col] {
                        let x0 = margin + col * cell
                        var best = Corner()
                        for y in stride(from: y0 + 1, to: min(h - margin, y0 + cell), by: 2) {
                            let line = origin + y * w
                            for x in stride(from: x0 + 1, to: min(w - margin, x0 + cell), by: 2) {
                                let p = line + x
                                let gx = abs(Int(p[2]) - Int(p[-2]))
                                let gy = abs(Int(p[2 * w]) - Int(p[-2 * w]))
                                // Require curvature/2D gradient activity, not pure 1D straight lines.
                                let energy = gx + gy + min(gx, gy) * 2
                                guard energy >= 44, min(gx, gy) >= 8 else { continue }
                                if energy > best.score { best = Corner(score: energy, x: x, y: y) }
                            }
                        }
                        if best.score > 0 { corners.append(best) }
                    }
                }
            }

            var result = [Landmark]()
            for corner in corners.sorted(by: { $0.score > $1.score }).prefix(quota) {
                let base = origin + corner.y * w + corner.x
                var a: UInt64 = 0, b: UInt64 = 0
                for i in 0..<64 {
                    let t = tests[i], u = tests[i + 64]
                    a = (a << 1) | (Int(base[t.0]) > Int(base[t.1]) + 2 ? 1 : 0)
                    b = (b << 1) | (Int(base[u.0]) > Int(base[u.1]) + 2 ? 1 : 0)
                }
                guard (10...118).contains(a.nonzeroBitCount + b.nonzeroBitCount) else { continue }
                result.append(.init(x: originX + (Float(corner.x) + 0.5) * xStep,
                                    y: originY + (Float(corner.y) + 0.5) * yStep,
                                    pitch: min(16, max(1, (xStep + yStep) * 0.5)), a: a, b: b))
            }
            return result
        }
    }
}

/// A bounded grayscale working plane. Quartz draws in bottom-left coordinates
/// but the first row of the resulting bitmap corresponds to the source top.
struct ComparisonGray {
    let width: Int, height: Int
    let bytes: [UInt8]

    init?(_ image: CGImage, width: Int, height: Int, rect: CGRect? = nil) {
        let frame = rect ?? CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard width > 0, height > 0, width <= 3_100_000 / height,
              frame.width > 0, frame.height > 0 else { return nil }
        self.width = width
        self.height = height
        var values = [UInt8](repeating: 255, count: width * height)
        let ok = values.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
            else { return false }
            let sx = CGFloat(width) / frame.width, sy = CGFloat(height) / frame.height
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: -frame.minX * sx, y: (frame.maxY - CGFloat(image.height)) * sy,
                                           width: CGFloat(image.width) * sx, height: CGFloat(image.height) * sy))
            return true
        }
        guard ok else { return nil }
        self.bytes = values
    }

    private init(width: Int, height: Int, bytes: [UInt8]) {
        self.width = width
        self.height = height
        self.bytes = bytes
    }

    private func filter(_ w: Int, _ h: Int, smoothing: Bool) -> [UInt8]? {
        var output = [UInt8](repeating: 0, count: w * h)
        let error = bytes.withUnsafeBytes { src in
            output.withUnsafeMutableBytes { dst in
                var input = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: src.baseAddress),
                                          height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width)
                var filtered = vImage_Buffer(data: dst.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
                if !smoothing { return vImageScale_Planar8(&input, &filtered, nil, vImage_Flags(kvImageDoNotTile)) }
                return vImageBoxConvolve_Planar8(&input, &filtered, nil, 0, 0, 3, 3, 0,
                                                vImage_Flags(kvImageEdgeExtend | kvImageDoNotTile))
            }
        }
        return error == kvImageNoError ? output : nil
    }

    func smoothed() -> [UInt8] { filter(width, height, smoothing: true) ?? bytes }

    func scaled(width: Int, height: Int) -> Self? {
        guard let bytes = filter(width, height, smoothing: false) else { return nil }
        return Self(width: width, height: height, bytes: bytes)
    }
}

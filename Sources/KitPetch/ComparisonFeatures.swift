import Accelerate
import CoreGraphics
import Foundation

/// A compact, versioned index. Locations are in original image pixels, with
/// (0, 0) at the top left. No display thumbnail is used to extract landmarks.
struct ComparisonFeatures: Sendable {
    static let version = 1
    static let maximumPoints = 1_024
    let width: Int
    let height: Int
    let hash: UInt64
    let overview: [UInt8]
    let points: [Landmark]
    var bounds: CGRect { CGRect(x: 0, y: 0, width: width, height: height) }
    var informative: Bool { points.count >= 4 }

    struct Landmark: Sendable, Equatable {
        let x: Float, y: Float, pitch: Float
        let a: UInt64, b: UInt64
    }

    // Four independent 24-bit projections. Large uniform regions and the
    // same icon repeated down a list must not fill the index with votes.
    var keys: [UInt32] {
        var distinct = Set<UInt32>()
        distinct.reserveCapacity(points.count * 4)
        for point in points {
            for i in 0..<4 {
                let word = i < 2 ? point.a : point.b
                let key = UInt32(truncatingIfNeeded: word >> ((i % 2) * 32)) & 0x00ff_ffff
                guard (4...20).contains(key.nonzeroBitCount) else { continue }
                distinct.insert(key | UInt32(i) << 24)
            }
        }
        return distinct.sorted()
    }

    private static let overviewSide = 16
    private static let overviewCount = overviewSide * overviewSide
    private static let headerSize = 16 + overviewCount
    private static let pointSize = 28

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
        bytes.append(contentsOf: overview)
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
            guard w > 0, h > 0, n <= Self.maximumPoints,
                  raw.count == Self.headerSize + n * Self.pointSize else { return nil }
            let overview = Array(raw[cursor..<Self.headerSize])
            cursor = Self.headerSize
            var points = [Landmark]()
            points.reserveCapacity(n)
            for _ in 0..<n {
                let x = Float(bitPattern: get(UInt32.self)), y = Float(bitPattern: get(UInt32.self))
                let pitch = Float(bitPattern: get(UInt32.self))
                guard (0...Float(w)).contains(x), (0...Float(h)).contains(y),
                      (1...16).contains(pitch) else { return nil }
                points.append(Landmark(x: x, y: y, pitch: pitch, a: get(UInt64.self), b: get(UInt64.self)))
            }
            return ComparisonFeatures(width: w, height: h, overview: overview, points: points)
        }
        guard let parsed else { return nil }
        self = parsed
    }

    private init(width: Int, height: Int, overview: [UInt8], points: [Landmark]) {
        self.width = width
        self.height = height
        self.overview = overview
        self.points = points
        var hash: UInt64 = 0
        for y in 0..<8 {
            for x in 0..<8 {
                let i = y * 32 + x * 2
                let d = x.isMultiple(of: 2) ? 1 : 16
                let p = x.isMultiple(of: 2) ? 16 : 1
                let first = Int(overview[i]) + Int(overview[i+p])
                let second = Int(overview[i+d]) + Int(overview[i+d+p])
                hash = (hash << 1) | (first > second + 2 ? 1 : 0)
            }
        }
        self.hash = hash
    }

    static func extract(_ image: CGImage) -> ComparisonFeatures {
        let w = image.width, h = image.height
        let overview = ComparisonGray(image, width: overviewSide, height: overviewSide)?.bytes
            ?? [UInt8](repeating: 0, count: overviewCount)
        var points = [Landmark]()
        let area = Double(w) * Double(h)
        // A 4K frame starts at 1/2. Long captures keep their short-side
        // resolution; the budget is on area, never just the longest side.
        let levels = [1.0, 0.75, 0.5, 0.375, 0.25, 0.1875, 0.125, 0.09375, 0.0625]
        let scales = levels.filter { area * $0 * $0 <= 3_000_000 && Double(min(w, h)) * $0 >= 42 }
        let limit = min(maximumPoints, area > 9_000_000 ? 1_024 : area > 600_000 ? 896 : 576)
        var base: ComparisonGray?
        for (index, scale) in scales.prefix(6).enumerated() {
            if Task.isCancelled { break }
            let width = Int((Double(w) * scale).rounded()), height = Int((Double(h) * scale).rounded())
            guard let plane = base?.scaled(width: width, height: height)
                ?? ComparisonGray(image, width: width, height: height) else { break }
            if index == 0 { base = plane }
            let remaining = limit - points.count
            let quota = remaining / (min(scales.count, 6) - index)
            let level = landmarks(plane, quota: quota, xStep: Float(w) / Float(width), yStep: Float(h) / Float(height))
            points.append(contentsOf: level)
        }
        return ComparisonFeatures(width: w, height: h, overview: overview, points: points)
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

    // Fixed BRIEF-style tests. Orientation stays upright for screen captures.
    // Seeding the offsets keeps cached descriptors stable between launches.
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

    private static func landmarks(_ plane: ComparisonGray, quota: Int, xStep: Float, yStep: Float) -> [Landmark] {
        let w = plane.width, h = plane.height
        let ring = [-3*w, 1-3*w, 2-2*w, 3-w, 3, 3+w, 2+2*w, 1+3*w,
                    3*w, 3*w-1, 2*w-2, w-3, -3, -w-3, -2*w-2, -3*w-1]
        let tests = pattern.map { ($0.0 + w * $0.1, $0.2 + w * $0.3) }
        let margin = 16
        let cell = max(9, Int(sqrt(Double((w - 2 * margin) * (h - 2 * margin)) / Double(quota))))
        let cols = (w - 2 * margin + cell - 1) / cell
        let rows = (h - 2 * margin + cell - 1) / cell
        let blurred = plane.smoothed()
        return blurred.withUnsafeBufferPointer { buffer in
            guard let origin = buffer.baseAddress else { return [] }
            // Adjacent cells share the descriptor's 16 px halo. No quadrant
            // or toolbar can consume the entire budget of a long screenshot.
            var corners = [Corner]()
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
                    if best.score > 0 { corners.append(best) }
                }
            }
            var result = [Landmark]()
            for corner in corners.sorted(by: { $0.score > $1.score }).prefix(quota) {
                let base = origin + corner.y * w + corner.x
                var a: UInt64 = 0, b: UInt64 = 0
                for i in 0..<64 {
                    let t = tests[i], u = tests[i+64]
                    a = (a << 1) | (Int(base[t.0]) > Int(base[t.1]) + 2 ? 1 : 0)
                    b = (b << 1) | (Int(base[u.0]) > Int(base[u.1]) + 2 ? 1 : 0)
                }
                guard (10...118).contains(a.nonzeroBitCount + b.nonzeroBitCount) else { continue }
                result.append(.init(x: (Float(corner.x) + 0.5) * xStep, y: (Float(corner.y) + 0.5) * yStep,
                                    pitch: max(1, (xStep + yStep) * 0.5), a: a, b: b))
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

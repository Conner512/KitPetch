import AVFoundation
import ImageIO
import UniformTypeIdentifiers

struct RecordingError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

// One encoder per recording. Only the stream's serial output queue feeds it.
final class RecordingMovie {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private var last: CMSampleBuffer?
    private static let interval = CMTime(value: 1, timescale: 30)

    static func h264(width: Int, height: Int) -> AVAssetWriterInput {
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: RecordingVideoColor.h264,
            AVVideoCompressionPropertiesKey: [
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoMaxKeyFrameIntervalKey: 60,
                AVVideoAllowFrameReorderingKey: false,
                // Leave room for fine text and sharp edges during scrolling.
                AVVideoAverageBitRateKey: min(85_000_000, max(4_000_000, width * height * 10)),
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ]
        ]
        return AVAssetWriterInput(mediaType: .video, outputSettings: settings)
    }

    init(url: URL, fileType: AVFileType, input: AVAssetWriterInput) throws {
        writer = try AVAssetWriter(outputURL: url, fileType: fileType)
        self.input = input
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { throw RecordingError("无法使用所选视频格式。") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? RecordingError("无法创建视频。") }
        writer.startSession(atSourceTime: .zero)
    }

    @discardableResult
    func append(_ sample: CMSampleBuffer, at time: CMTime) throws -> Bool {
        guard writer.status == .writing else { throw writer.error ?? RecordingError("视频写入已中断。") }
        // Under pressure drop the incoming frame. Never retain a growing list of SCStream surfaces.
        guard input.isReadyForMoreMediaData else { return false }
        if let last, time <= last.presentationTimeStamp { return false }
        var timing = CMSampleTimingInfo(duration: Self.interval, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var adjusted: CMSampleBuffer?
        if sample !== last, let pixels = sample.imageBuffer,
           CVPixelBufferGetPixelFormatType(pixels) == kCVPixelFormatType_32BGRA {
            adjusted = try RecordingVideoColor.sample(pixels, timing: timing)
        } else {
            // Preserve compressed samples and avoid touching the surface
            // already submitted to the encoder when extending a static tail.
            let status = CMSampleBufferCreateCopyWithNewTiming(
                allocator: kCFAllocatorDefault, sampleBuffer: sample, sampleTimingEntryCount: 1,
                sampleTimingArray: &timing, sampleBufferOut: &adjusted
            )
            guard status == noErr else { throw RecordingError("无法调整视频帧时间。") }
        }
        guard let adjusted, input.append(adjusted) else {
            throw writer.error ?? RecordingError("视频帧编码失败。")
        }
        last = adjusted
        return true
    }

    func finish(at time: CMTime, completion: @escaping (Result<Void, Error>) -> Void) throws {
        guard let frame = last else { throw RecordingError("未收到可用的视频画面。") }
        let end = max(time, frame.presentationTimeStamp + Self.interval)
        // ScreenCaptureKit stops delivering complete frames on an unchanged desktop.
        if end - frame.presentationTimeStamp >= Self.interval + Self.interval {
            try append(frame, at: end - Self.interval)
        }
        last = nil
        guard writer.status == .writing else { throw writer.error ?? RecordingError("无法完成视频。") }
        writer.endSession(atSourceTime: end)
        input.markAsFinished()
        writer.finishWriting { [writer] in
            if writer.status == .completed {
                completion(.success(()))
            } else {
                completion(.failure(writer.error ?? RecordingError("无法保存视频。")))
            }
        }
    }

    func cancel() {
        last = nil
        if writer.status == .writing { writer.cancelWriting() }
    }
}

// Give each frame its own sRGB palette and stream its LZW blocks directly
// to disk. Only the compressed frame awaiting its duration is retained.
final class RecordingGIF {
    private let file: FileHandle
    private var pending: Data?
    private var startTick = 0
    private let width: Int
    private let height: Int

    init(url: URL, width: Int, height: Int) throws {
        guard min(width, height) > 0, max(width, height) <= RecordingSize.gifLongEdge else {
            throw RecordingError("GIF 画面尺寸超出范围。")
        }
        self.width = width
        self.height = height
        var header = Data("GIF89a".utf8)
        header.append(contentsOf: Self.bytes(width) + Self.bytes(height) + [0x70, 0, 0])
        header.append(contentsOf: [0x21, 0xff, 11])
        header.append(contentsOf: "NETSCAPE2.0".utf8)
        header.append(contentsOf: [3, 1, 0, 0, 0])
        try header.write(to: url, options: .withoutOverwriting)
        file = try FileHandle(forWritingTo: url)
        try file.seekToEnd()
    }

    private static func bytes(_ n: Int) -> [UInt8] {
        [UInt8(truncatingIfNeeded: n), UInt8(truncatingIfNeeded: n >> 8)]
    }

    @discardableResult
    func append(_ pixels: CVPixelBuffer, at time: CMTime, resumed: Bool = false) throws -> Bool {
        guard let tick = Int(exactly: (time.seconds * 100).rounded()), tick >= 0 else {
            throw RecordingError("GIF 画面时间无效。")
        }
        // Keep the first frame after a cut even if it arrived inside the
        // usual sampling interval. A static display may not send another.
        if pending != nil && !resumed && tick - startTick < 7 { return false }
        try flush(until: tick)
        guard CVPixelBufferGetWidth(pixels) == width, CVPixelBufferGetHeight(pixels) == height,
              CVPixelBufferGetPixelFormatType(pixels) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess else {
            throw RecordingError("无法读取 GIF 画面。")
        }
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let address = CVPixelBufferGetBaseAddress(pixels) else { throw RecordingError("无法读取 GIF 画面。") }
        pending = Self.encodeBGRA(address, width: width, height: height, stride: CVPixelBufferGetBytesPerRow(pixels))
        startTick = tick
        return true
    }

    // Export frames can be indexed, cropped or color managed. Render to the
    // same opaque sRGB layout as the screen capture without rescaling again.
    private static func encode(_ image: CGImage) throws -> Data {
        let w = image.width, h = image.height
        let bitmap = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        guard let color = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: color, bitmapInfo: bitmap),
              let base = ctx.data else { throw RecordingError("无法创建 GIF 画面。") }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return withExtendedLifetime(ctx) { encodeBGRA(base, width: w, height: h, stride: ctx.bytesPerRow) }
    }

    private struct Ink {
        var r: Int, g: Int, b: Int
        var count: Int
        subscript(_ channel: Int) -> Int { channel == 0 ? r : channel == 1 ? g : b }
    }

    // Index flat UI colors exactly. When needed, partition by the channel
    // with the greatest weighted variance. Never diffuse error into adjacent
    // pixels: a one-pixel character edge must stay in place between frames.
    private static func palette(_ colors: [Ink]) -> (table: [UInt8], lookup: [UInt8]) {
        struct Box {
            let members: [Int]
            let axis: Int
            let weight: Double
            let center: [UInt8]

            init(_ ids: [Int], _ colors: [Ink]) {
                members = ids
                var n = 0, totals = [0, 0, 0], squares = [0, 0, 0]
                for i in ids {
                    let c = colors[i]
                    n += c.count
                    for k in 0..<3 {
                        totals[k] += c[k] * c.count
                        squares[k] += c[k] * c[k] * c.count
                    }
                }
                center = totals.map { UInt8(($0 + n / 2) / n) }
                var score = -1.0, selected = 0
                for k in 0..<3 {
                    let variance = Double(squares[k]) - Double(totals[k]) * Double(totals[k]) / Double(n)
                    if variance > score { score = variance; selected = k }
                }
                axis = selected
                weight = ids.count == 1 ? -1 : score
            }
        }
        if colors.count <= 256 {
            return (colors.flatMap { [UInt8($0.r), UInt8($0.g), UInt8($0.b)] }, colors.indices.map(UInt8.init))
        }
        var boxes = [Box(Array(colors.indices), colors)]
        while boxes.count < 256 {
            guard let target = boxes.indices.max(by: { boxes[$0].weight < boxes[$1].weight }),
                  boxes[target].weight > 0 else { break }
            let box = boxes[target], k = box.axis, pivot = Int(box.center[k])
            let cut = max(pivot, box.members.reduce(255) { min($0, colors[$1][k]) } + 1)
            var group = box.members
            let split = group.partition { colors[$0][k] >= cut }
            guard split > 0 && split < group.count else { break }
            boxes[target] = Box(Array(group[..<split]), colors)
            boxes.append(Box(Array(group[split...]), colors))
        }
        var lookup = [UInt8](repeating: 0, count: colors.count)
        for (index, box) in boxes.enumerated() {
            for i in box.members { lookup[i] = UInt8(index) }
        }
        return (boxes.flatMap(\.center), lookup)
    }

    private static func encodeBGRA(_ base: UnsafeRawPointer, width: Int, height: Int, stride: Int) -> Data {
        let count = width * height
        var colors = [Ink]()
        var ids = [UInt16](repeating: 0, count: count)
        // Preserve exact colors until the palette overflows. Complex
        // frames then use a fixed 5/5/5 histogram plus 256 separate neutral
        // bins, so bright UI backgrounds aren't rounded up to pure white.
        for exact in [true, false] {
            colors.removeAll(keepingCapacity: true)
            var entries = [UInt32: Int]()
            var buckets = [Int](repeating: -1, count: exact ? 0 : 32_768 + 256)
            var previous = UInt32.max, last = 0, overflow = false
            pass: for y in 0..<height {
                let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt32.self)
                for x in 0..<width {
                    let rgb = row[x] & 0x00ff_ffff
                    let r = Int(rgb >> 16), g = Int(rgb >> 8 & 255), b = Int(rgb & 255)
                    if rgb != previous {
                        if exact {
                            last = entries[rgb] ?? colors.count
                            if last == 256 { overflow = true; break pass }
                            if last == colors.count { entries[rgb] = last }
                        } else {
                            let bucket = r == g && g == b ? 32_768 + r : ((r >> 3) << 10 | (g >> 3) << 5 | (b >> 3))
                            if buckets[bucket] < 0 { buckets[bucket] = colors.count }
                            last = buckets[bucket]
                        }
                        if last == colors.count { colors.append(Ink(r: 0, g: 0, b: 0, count: 0)) }
                        previous = rgb
                    }
                    colors[last].count += 1
                    colors[last].r += r
                    colors[last].g += g
                    colors[last].b += b
                    ids[y * width + x] = UInt16(last)
                }
            }
            if !overflow { break }
        }
        for i in colors.indices {
            let c = colors[i], n = c.count
            colors[i] = Ink(r: (c.r + n / 2) / n, g: (c.g + n / 2) / n, b: (c.b + n / 2) / n, count: n)
        }
        let (table, lookup) = palette(colors)
        let depth = max(1, Int.bitWidth - (table.count / 3 - 1).leadingZeroBitCount)
        var output = Data([0x2c, 0, 0, 0, 0] + bytes(width) + bytes(height) + [0x80 | UInt8(depth - 1)])
        output.append(contentsOf: table)
        output.append(Data(count: 3 * (1 << depth) - table.count))
        let bits = max(2, depth)
        output.append(UInt8(bits))
        let codes = compress(ids, lookup: lookup, bits: bits)
        var pos = 0
        while pos < codes.count {
            let n = min(255, codes.count - pos)
            output.append(UInt8(n))
            output.append(contentsOf: codes[pos..<(pos + n)])
            pos += n
        }
        output.append(0)
        return output
    }

    // GIF LZW stores variable-width codes least-significant bit first.
    // Reset the fixed 4096-code dictionary before it can grow beyond 12 bits.
    private static func compress(_ ids: [UInt16], lookup: [UInt8], bits: Int) -> [UInt8] {
        let clear = 1 << bits, end = clear + 1
        var width = bits + 1, next = end + 1
        var buffer = 0, used = 0, bytes = [UInt8]()
        var dictionary = [Int](repeating: -1, count: 8192)
        func emit(_ code: Int) {
            buffer |= code << used
            used += width
            while used >= 8 {
                bytes.append(UInt8(truncatingIfNeeded: buffer))
                buffer >>= 8
                used -= 8
            }
        }
        emit(clear)
        var prefix = Int(lookup[Int(ids[0])])
        for i in 1..<ids.count {
            let symbol = Int(lookup[Int(ids[i])])
            let key = prefix << 8 | symbol
            var slot = ((key &* 2_654_435_761) >> 19) & 8191
            while dictionary[slot] >= 0 && dictionary[slot] >> 12 != key { slot = (slot + 1) & 8191 }
            if dictionary[slot] >= 0 {
                prefix = dictionary[slot] & 4095
            } else {
                emit(prefix)
                if next == 1 << width && width < 12 { width += 1 }
                if next < 4096 {
                    dictionary[slot] = (key << 12) | next
                    next += 1
                } else {
                    emit(clear)
                    dictionary.withUnsafeMutableBufferPointer { $0.update(repeating: -1) }
                    width = bits + 1
                    next = end + 1
                }
                prefix = symbol
            }
        }
        emit(prefix)
        if next == 1 << width && width < 12 { width += 1 }
        emit(end)
        if used > 0 { bytes.append(UInt8(truncatingIfNeeded: buffer)) }
        return bytes
    }

    private func flush(until tick: Int) throws {
        guard let pending else { return }
        try write(pending, delay: min(65_535, max(2, tick - startTick)))
        self.pending = nil
    }

    // Already-timed exports must bypass live sampling and keep even a
    // single centisecond left by trimming the first or last frame.
    func writeFrame(_ image: CGImage, delayTicks: Int) throws {
        guard pending == nil, image.width == width, image.height == height,
              (1...65_535).contains(delayTicks) else { throw RecordingError("GIF 画面尺寸或时长无效。") }
        try write(Self.encode(image), delay: delayTicks)
    }

    private func write(_ block: Data, delay: Int) throws {
        let control: [UInt8] = [0x21, 0xf9, 4, 4] + Self.bytes(delay) + [0, 0]
        try file.write(contentsOf: Data(control))
        try file.write(contentsOf: block)
    }

    func finish(at time: CMTime) throws {
        guard pending != nil else { throw RecordingError("未收到可用的 GIF 画面。") }
        guard let end = Int(exactly: (time.seconds * 100).rounded()), end >= 0 else {
            throw RecordingError("GIF 结束时间无效。")
        }
        try flush(until: end)
        try finishWriting()
    }

    func finishWriting() throws {
        try file.write(contentsOf: Data([0x3b]))
        try file.close()
    }

    func cancel() { pending = nil; try? file.close() }
}

import AVFoundation
import ImageIO

/// A non-destructive view of a completed recording or a local preview snapshot.
/// Its owner retains the source until all previews and saves are finished.
struct RecordingClip: Sendable {
    let url: URL
    let format: RecordingFormat
    let duration: TimeInterval
    let poster: CGImage
    let hasPoster: Bool
    let size: CGSize
    var fullRange: ClosedRange<TimeInterval> { 0...duration }

    private let gif: ClipGIF?
    private let frames: ClipFrames

    private let external: HistoryMediaSource?

    static func localAsset(_ url: URL) -> AVURLAsset {
        AVURLAsset(url: url, options: [
            AVURLAssetPreferPreciseDurationAndTimingKey: true,
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
            AVURLAssetShouldSupportAliasDataReferencesKey: false
        ])
    }

    static func load(url: URL, format: RecordingFormat) async throws -> RecordingClip {
        try await load(url: url, format: format, external: nil)
    }

    /// Called only from an explicit play action, off the UI thread.
    static func localPreview(url: URL, format: RecordingFormat) async throws -> RecordingClip {
        let source = try HistoryMediaSource.snapshot(of: url, format: format)
        return try await load(url: source.url, format: format, external: source)
    }

    private static func load(url: URL, format: RecordingFormat, external: HistoryMediaSource?) async throws -> RecordingClip {
        try Task.checkCancellation()
        guard url.isFileURL else { throw RecordingError("只能预览本地录制。") }
        if format == .gif {
            if let external {
                let frames = try ClipFrames(externalGIF: url)
                let poster = try await frames.frame(at: 0)
                return RecordingClip(url: url, format: format, duration: frames.externalDuration,
                                     poster: poster, hasPoster: true,
                                     size: CGSize(width: poster.width, height: poster.height),
                                     gif: nil, frames: frames, external: external)
            }
            let gif = try ClipGIF(url)
            let frames = try ClipFrames(gif: gif)
            let poster = try await frames.frame(at: 0)
            return RecordingClip(url: url, format: format, duration: Double(gif.ticks) / 100,
                                 poster: poster, hasPoster: true,
                                 size: CGSize(width: poster.width, height: poster.height),
                                 gif: gif, frames: frames, external: nil)
        }
        let asset = Self.localAsset(url)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0, let track = try await asset.loadTracks(withMediaType: .video).first
        else { throw RecordingError("未读取到有效的视频画面。") }
        let (natural, transform) = try await track.load(.naturalSize, .preferredTransform)
        let geometry = try RecordingMovieFrame(naturalSize: natural, preferredTransform: transform)
        let descriptions = try await track.load(.formatDescriptions)
        let jpeg = descriptions.first?.mediaSubType.rawValue == kCMVideoCodecType_JPEG
        let frames = ClipFrames(asset: asset, jpeg: jpeg ? geometry : nil)
        let poster = try? await frames.frame(at: 0)
        try Task.checkCancellation()
        // Lack of a system video decoder must not prevent saving a valid recording.
        guard let image = poster ?? CGContext(data: nil, width: 16, height: 9, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
        else { throw RecordingError("无法初始化预览图。") }
        return RecordingClip(url: url, format: format, duration: duration, poster: image,
                             hasPoster: poster != nil, size: geometry.size, gif: nil, frames: frames, external: external)
    }

    func frame(at seconds: TimeInterval) async throws -> CGImage {
        guard seconds.isFinite else { throw RecordingError("无效的时间位置。") }
        return try await frames.frame(at: max(0, min(duration - 1.0 / 600, seconds)))
    }

    /// Only an explicit user confirmation in the save panel may allow replacement.
    /// Staging on the same volume permits atomic publication even for large movies.
    func export(range: ClosedRange<TimeInterval>, frameEdit: RecordingFrameEdit? = nil, to destination: URL,
                replacingExisting: Bool = false) async throws {
        try Task.checkCancellation()
        guard external == nil else { throw RecordingError("剪贴板文件仅供预览。") }
        let edit = frameEdit ?? RecordingFrameEdit(sourceSize: size)
        try edit.validate(for: size, format: format)
        guard range.lowerBound >= 0, range.upperBound <= duration, range.upperBound > range.lowerBound
        else { throw RecordingError("请选择有效的起止时间。") }
        guard destination.isFileURL, destination.pathExtension.lowercased() == format.rawValue,
              url.standardizedFileURL.resolvingSymlinksInPath() != destination.standardizedFileURL.resolvingSymlinksInPath()
        else { throw RecordingError("请选择新的 \(format.title) 文件路径。") }
        let files = FileManager.default
        let exists = files.fileExists(atPath: destination.path)
        if exists {
            guard replacingExisting, try destination.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
            else { throw RecordingError("文件已存在，请更换名称。") }
        }
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".KitPetch-export-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: staging) }
        let temp = staging.appendingPathComponent("clip." + format.rawValue)
        if range == fullRange && edit.isIdentity {
            try files.copyItem(at: url, to: temp)
        } else if let gif {
            if edit.isIdentity {
                try gif.write(range: range, to: temp)
            } else {
                try gif.write(range: range, edit: edit, to: temp)
            }
        } else {
            try await trimMovie(range, frameEdit: edit, to: temp)
        }
        try Task.checkCancellation()
        guard (try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > 0
        else { throw RecordingError("剪辑文件为空。") }
        if exists {
            // POSIX rename atomically replaces a single directory entry, never
            // the target of a symlink. On failure the old file remains intact.
            if rename(temp.path, destination.path) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } else {
            guard renamex_np(temp.path, destination.path, UInt32(RENAME_EXCL)) == 0
            else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }
}

/// Keep one ImageIO source for all playback requests. Serial access avoids
/// concurrent seeks/decoding when scrubbing and updating a floating card.
private actor ClipFrames {
    private let source: CGImageSource?
    private let gif: ClipGIF?
    private let movie: AVAssetImageGenerator?
    private let jpeg: (AVURLAsset, RecordingMovieFrame)?
    private var last: (Int, CGImage)?
    private let externalEnds: [TimeInterval]
    nonisolated var externalDuration: TimeInterval { externalEnds.last ?? 0 }

    // ImageIO also supports optimized GIFs with partial frames, transparency
    // and per-frame disposal. Do not feed these to the recording trim parser.
    init(externalGIF url: URL) throws {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetType(src) as String? == "com.compuserve.gif",
              (1...60_000).contains(CGImageSourceGetCount(src)) else { throw ClipGIF.invalid }
        var ends = [TimeInterval]()
        for index in 0..<CGImageSourceGetCount(src) {
            try Task.checkCancellation()
            let delay: TimeInterval = autoreleasepool {
                let metadata = CGImageSourceCopyPropertiesAtIndex(src, index, nil) as? [CFString: Any]
                let options = metadata?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
                return options?[kCGImagePropertyGIFUnclampedDelayTime] as? Double
                    ?? options?[kCGImagePropertyGIFDelayTime] as? Double ?? 0.1
            }
            ends.append((ends.last ?? 0) + (delay.isFinite && delay >= 0.01 ? delay : 0.1))
        }
        externalEnds = ends
        source = src
        gif = nil
        movie = nil
        jpeg = nil
    }

    init(gif: ClipGIF) throws {
        guard let src = CGImageSourceCreateWithData(gif.data as CFData, nil),
              CGImageSourceGetCount(src) == gif.frames.count else { throw ClipGIF.invalid }
        externalEnds = []
        self.source = src
        self.gif = gif
        movie = nil
        jpeg = nil
    }

    init(asset: AVURLAsset, jpeg: RecordingMovieFrame?) {
        externalEnds = []
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        // The movie geometry is bounded at load time. Keep the editor's
        // source pixels here, including when zooming in on a small crop.
        gen.maximumSize = .zero
        movie = gen
        self.jpeg = jpeg.map { (asset, $0) }
        source = nil
        gif = nil
    }

    func frame(at seconds: Double) async throws -> CGImage {
        try Task.checkCancellation()
        if let source {
            let index: Int
            if let gif { index = gif.index(at: seconds) }
            else {
                var low = 0, high = externalEnds.count
                while low < high {
                    let mid = (low + high) / 2
                    if seconds >= externalEnds[mid] { low = mid + 1 } else { high = mid }
                }
                index = min(low, externalEnds.count - 1)
            }
            if let last, last.0 == index { return last.1 }
            guard let image = CGImageSourceCreateImageAtIndex(source, index,
                [kCGImageSourceShouldCache: false] as CFDictionary) else { throw ClipGIF.invalid }
            last = (index, image)
            return image
        }
        guard let movie else { throw RecordingError("无法解码录制画面。") }
        let time = CMTime(seconds: seconds, preferredTimescale: 60_000)
        if let (asset, geometry) = jpeg, let frame = try? await jpegFrame(asset, geometry: geometry, at: time) {
            return frame
        }
        return try await movie.image(at: time).image
    }

    // The MOV fallback stores a complete JPEG per sample. Decode these directly
    // so the preview remains usable on machines without VideoToolbox.
    private func jpegFrame(_ asset: AVURLAsset, geometry: RecordingMovieFrame, at time: CMTime) async throws -> CGImage? {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return nil }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        reader.timeRange = CMTimeRange(start: time, duration: .positiveInfinity)
        guard reader.startReading() else { return nil }
        defer { reader.cancelReading() }
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard sample.totalSampleSize > 0 else { continue }
            return try geometry.jpegFrame(sample)
        }
        return nil
    }
}

/// The recorder writes independent full-canvas GIF frames. Time-only trims
/// keep their original palettes and LZW blocks. Spatial edits stream new frames.
private struct ClipGIF: Sendable {
    struct Frame: Sendable {
        let bytes: Range<Int>
        let delayOffset: Int
        let time: Range<Int>
    }
    static let invalid = RecordingError("无法读取录制的 GIF。")
    let data: Data
    let frames: [Frame]
    let ticks: Int

    init(_ url: URL) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count > 13, data.starts(with: "GIF".utf8) else { throw Self.invalid }
        func table(_ flags: UInt8) -> Int { flags & 0x80 == 0 ? 0 : 3 << (Int(flags & 7) + 1) }
        func word(_ offset: Int) -> Int { Int(data[offset]) | Int(data[offset + 1]) << 8 }
        var pos = 13 + table(data[10])
        func skipBlocks() throws {
            while pos < data.count {
                let n = Int(data[pos])
                pos += 1 + n
                if n == 0 { return }
            }
            throw Self.invalid
        }
        var control: Int?
        var frames = [Frame]()
        var ticks = 0
        while pos < data.count, data[pos] != 0x3b {
            try Task.checkCancellation()
            if data[pos] == 0x21, pos + 2 < data.count {
                if data[pos + 1] == 0xf9 {
                    guard data[pos + 2] == 4, pos + 8 <= data.count else { throw Self.invalid }
                    control = pos
                }
                pos += 2
                try skipBlocks()
            } else if data[pos] == 0x2c, pos + 11 <= data.count, let offset = control {
                guard word(pos + 1) == 0, word(pos + 3) == 0,
                      word(pos + 5) == word(6), word(pos + 7) == word(8)
                else { throw Self.invalid }
                let end = ticks + max(1, word(offset + 4))
                pos += 11 + table(data[pos + 9])
                try skipBlocks()
                frames.append(Frame(bytes: offset..<pos, delayOffset: offset + 4, time: ticks..<end))
                control = nil
                ticks = end
            } else { throw Self.invalid }
        }
        guard pos < data.count, !frames.isEmpty else { throw Self.invalid }
        self.data = data
        self.frames = frames
        self.ticks = ticks
    }

    func index(at seconds: Double) -> Int {
        let tick = Int((seconds * 100 + 1e-7).rounded(.down))
        var low = 0, high = frames.count
        while low < high {
            let mid = (low + high) / 2
            if tick >= frames[mid].time.upperBound { low = mid + 1 } else { high = mid }
        }
        return min(low, frames.count - 1)
    }

    private func selectedTicks(_ range: ClosedRange<Double>) -> Range<Int> {
        let start = min(ticks - 1, Int((range.lowerBound * 100).rounded()))
        let end = max(start + 1, Int((range.upperBound * 100).rounded()))
        return start..<end
    }

    func write(range: ClosedRange<Double>, edit: RecordingFrameEdit, to destination: URL) throws {
        let selection = selectedTicks(range)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == frames.count else { throw Self.invalid }
        let writer = try RecordingGIF(url: destination, width: Int(edit.outputSize.width),
                                      height: Int(edit.outputSize.height))
        do {
            for (index, frame) in frames.enumerated() where frame.time.overlaps(selection) {
                try Task.checkCancellation()
                try autoreleasepool {
                    guard let image = CGImageSourceCreateImageAtIndex(source, index,
                        [kCGImageSourceShouldCache: false] as CFDictionary) else { throw Self.invalid }
                    try writer.writeFrame(edit.render(image), delayTicks: frame.time.clamped(to: selection).count)
                }
            }
            try writer.finishWriting()
        } catch {
            writer.cancel()
            throw error
        }
    }

    func write(range: ClosedRange<Double>, to destination: URL) throws {
        let selection = selectedTicks(range)
        try data.prefix(frames[0].bytes.lowerBound).write(to: destination, options: .withoutOverwriting)
        let file = try FileHandle(forWritingTo: destination)
        defer { try? file.close() }
        try file.seekToEnd()
        for frame in frames where frame.time.overlaps(selection) {
            try Task.checkCancellation()
            let n = frame.time.clamped(to: selection).count
            var bytes = data.subdata(in: frame.bytes)
            bytes[frame.delayOffset - frame.bytes.lowerBound] = UInt8(truncatingIfNeeded: n)
            bytes[frame.delayOffset - frame.bytes.lowerBound + 1] = UInt8(truncatingIfNeeded: n >> 8)
            try file.write(contentsOf: bytes)
        }
        try file.write(contentsOf: Data([0x3b]))
        try file.close()
    }
}

private extension RecordingClip {
    func trimMovie(_ range: ClosedRange<Double>, frameEdit: RecordingFrameEdit, to destination: URL) async throws {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await asset.loadTracks(withMediaType: .video).first,
              let description = try await track.load(.formatDescriptions).first
        else { throw RecordingError("无法读取视频轨道。") }
        let time = CMTimeRange(start: CMTime(seconds: range.lowerBound, preferredTimescale: 60_000),
                               end: CMTime(seconds: range.upperBound, preferredTimescale: 60_000))
        guard time.duration > .zero else { throw RecordingError("所选视频时长太短。") }
        let type: AVFileType = format == .mov ? .mov : .mp4
        let (natural, transform) = try await track.load(.naturalSize, .preferredTransform)
        let geometry = try RecordingMovieFrame(naturalSize: natural, preferredTransform: transform)
        guard frameEdit.sourceSize == geometry.size else { throw RecordingError("原始视频尺寸已改变。") }
        // MJPEG and cuts beginning on a sync frame can be copied losslessly.
        // Do not rely on a passthrough edit list: it could retain earlier,
        // supposedly removed frames in the published file.
        if frameEdit.isIdentity || (type == .mov && description.mediaSubType.rawValue == kCMVideoCodecType_JPEG) {
            if try await writeSamples(asset: asset, track: track, description: description,
                                      range: time, fileType: type, destination: destination,
                                      jpegEdit: frameEdit.isIdentity ? nil : (geometry, frameEdit)) { return }
        }
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality),
              session.supportedFileTypes.contains(type)
        else { throw RecordingError("此系统无法重新编码所选片段，仍可保存原件。") }
        session.timeRange = time
        session.videoComposition = geometry.composition(for: track, duration: try await asset.load(.duration),
                                                      edit: frameEdit, source: description)
        session.outputURL = destination
        session.outputFileType = type
        await session.export()
        try Task.checkCancellation()
        guard session.status == .completed else {
            if let error = session.error, RecordingVideo.encoderUnavailable(error) {
                throw RecordingError("系统视频编码服务不可用，请稍后重试或保存录制原件。")
            }
            throw RecordingError("剪辑导出失败，仍可保存录制原件。")
        }
        let output = AVURLAsset(url: destination)
        guard let track = try await output.loadTracks(withMediaType: .video).first,
              try await track.load(.naturalSize) == frameEdit.outputSize else {
            throw RecordingError("编码器未输出指定的画面尺寸，请更换尺寸后重试。")
        }
    }

    // The recorder disables frame reordering. A sample on a static screen
    // can be visible for seconds: trim its duration, don't drop that image.
    func writeSamples(asset: AVAsset, track: AVAssetTrack, description: CMFormatDescription,
                      range: CMTimeRange, fileType: AVFileType, destination: URL,
                      jpegEdit: (RecordingMovieFrame, RecordingFrameEdit)?) async throws -> Bool {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return false }
        reader.add(output)
        reader.timeRange = CMTimeRange(start: range.start, duration: range.duration)
        guard reader.startReading() else { return false }
        defer { reader.cancelReading() }
        var writer: AVAssetWriter?
        let format = try jpegEdit.map { _, edit in
            try MotionJPEG.description(width: Int(edit.outputSize.width), height: Int(edit.outputSize.height))
        } ?? description
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        if jpegEdit == nil { input.transform = try await track.load(.preferredTransform) }
        defer { if writer?.status == .writing { writer?.cancelWriting() } }
        while let sample = autoreleasepool(invoking: { output.copyNextSampleBuffer() }) {
            try Task.checkCancellation()
            guard sample.totalSampleSize > 0, sample.presentationTimeStamp.isNumeric else { continue }
            let begin = sample.presentationTimeStamp
            let end = begin + sample.duration
            guard begin < range.end, end > range.start else { continue }
            if writer == nil {
                let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                    as? [[CFString: Any]]
                if attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool == true { return false }
                let stream = try AVAssetWriter(outputURL: destination, fileType: fileType)
                guard stream.canAdd(input) else { throw RecordingError("无法创建视频轨道。") }
                stream.add(input)
                guard stream.startWriting() else { throw stream.error ?? RecordingError("无法写入视频。") }
                stream.startSession(atSourceTime: .zero)
                writer = stream
            }
            guard let writer else { return false }
            var timing = CMSampleTimingInfo(duration: min(end, range.end) - max(begin, range.start),
                                            presentationTimeStamp: max(.zero, begin - range.start),
                                            decodeTimeStamp: .invalid)
            let trimmed: CMSampleBuffer
            if let (geometry, edit) = jpegEdit {
                // A system without a video encoder can still resize a fallback
                // MOV. Re-encode one JPEG at a time, keeping the original timing.
                trimmed = try autoreleasepool {
                    let frame = try edit.render(geometry.jpegFrame(sample))
                    return try MotionJPEG.sample(data: MotionJPEG.encode(frame), format: format, timing: timing)
                }
            } else {
                var adjusted: CMSampleBuffer?
                let status = CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault,
                    sampleBuffer: sample, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleBufferOut: &adjusted)
                guard status == noErr, let adjusted else { throw RecordingError("无法调整视频时间。") }
                trimmed = adjusted
            }
            let deadline = ProcessInfo.processInfo.systemUptime + 15
            while !input.isReadyForMoreMediaData && writer.status == .writing {
                try await Task.sleep(for: .milliseconds(5))
                guard ProcessInfo.processInfo.systemUptime < deadline else { throw RecordingError("视频写入超时。") }
            }
            guard writer.status == .writing, input.append(trimmed) else {
                throw writer.error ?? RecordingError("无法写入视频帧。")
            }
        }
        if reader.status == .failed { throw reader.error ?? RecordingError("读取视频失败。") }
        guard let writer else { return false }
        writer.endSession(atSourceTime: range.duration)
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? RecordingError("无法完成视频。") }
        return true
    }
}

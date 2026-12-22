import AppKit
import AVFoundation
import ScreenCaptureKit

struct RecordingSize: Equatable {
    static let gifLongEdge = 1920
    let width: Int
    let height: Int
    var pixels: CGSize { CGSize(width: width, height: height) }

    init(points: CGSize, scale: CGFloat, format: RecordingFormat) throws {
        let w = (points.width * scale).rounded(), h = (points.height * scale).rounded()
        guard scale.isFinite, scale >= 1, w.isFinite, h.isFinite, min(w, h) >= 16 else {
            throw RecordingError("录制区域太小，请重新选择。")
        }
        let factor = format == .gif
            ? min(1, CGFloat(Self.gifLongEdge) / max(w, h))
            : min(1, 4096 / max(w, h), 2304 / min(w, h))
        // At native resolution keep all complete chroma pairs. Padding up
        // by one pixel would make the capture service resample every glyph.
        let step: CGFloat = format == .gif ? 1 : 2
        let rule: FloatingPointRoundingRule = factor == 1 ? .down : .toNearestOrAwayFromZero
        width = Int((w * factor / step).rounded(rule) * step)
        height = Int((h * factor / step).rounded(rule) * step)
        guard min(width, height) >= 16 else { throw RecordingError("录制区域过窄，请重新选择。") }
    }

    func configuration(source: CGRect, scale: CGFloat, format: RecordingFormat) -> SCStreamConfiguration {
        var rect = source
        let original = CaptureGeometry.pixels(source.size, scale: scale)
        let native = original.width - pixels.width <= 1 && original.height - pixels.height <= 1
        // Crop at most one source pixel at the right/bottom. For a capture
        // above the codec limit downsample once from the entire selection.
        if native {
            rect.size = CGSize(width: pixels.width / scale, height: pixels.height / scale)
        }
        let config = SCStreamConfiguration()
        CaptureRaster.configure(config, pixels: pixels, source: rect, wideGamut: false, cursor: true)
        config.capturesAudio = false
        config.minimumFrameInterval = CMTime(value: 1, timescale: format == .gif ? 12 : 30)
        config.queueDepth = 5
        return config
    }
}

@MainActor
final class ScreenRecorder {
    private struct Session {
        let id: UUID
        let stream: SCStream
        let output: RecordingOutput
        let failure: (String) -> Void
    }

    private var session: Session?
    private var finalizing: Task<Void, Error>?
    var isFinalizing: Bool { finalizing != nil }
    var onFinalizing: (() -> Void)?
    var onSystemStop: (() -> Void)?

    func start(region: CaptureRegion, format: RecordingFormat, destination: URL,
               ink: RecordingInkOutput? = nil,
               onFailure: @escaping (String) -> Void) async throws {
        guard session == nil, !isFinalizing else { throw RecordingError("录制已开始。") }
        let scale = CaptureRaster.scale(filter: CGFloat(region.filter.pointPixelScale),
                                        backing: region.screen.backingScaleFactor)
        let size = try RecordingSize(points: region.rect.size, scale: scale, format: format)
        let source = CaptureGeometry.flipped(region.rect, height: region.screen.frame.height)
        let config = size.configuration(source: source, scale: scale, format: format)

        let id = UUID()
        let output = try RecordingOutput(size: size, format: format, destination: destination, ink: ink) { [weak self] event in
            Task { @MainActor in await self?.handle(event, id: id) }
        }
        let stream = SCStream(filter: region.filter, configuration: config, delegate: output)
        session = Session(id: id, stream: stream, output: output, failure: onFailure)
        do {
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: output.queue)
            try await stream.startCapture()
        } catch {
            if session?.id == id {
                session = nil
                await output.cancel()
            }
            throw error
        }
        guard session?.id == id else {
            try? await stream.stopCapture()
            throw CancellationError()
        }
        if Task.isCancelled {
            await cancel()
            throw CancellationError()
        }
    }

    // Keep the same stream and output writer across pauses. There is no
    // extra screen-permission request or transient second stream on resume.
    func setPaused(_ paused: Bool) {
        session?.output.setPaused(paused, at: ProcessInfo.processInfo.systemUptime)
    }

    func stop() async throws {
        if let finalizing { return try await finalizing.value }
        guard let current = session else { throw RecordingError("没有正在进行的录制。") }
        try await finalize(current, end: ProcessInfo.processInfo.systemUptime, stopStream: true)
    }

    private func finalize(_ current: Session, end: TimeInterval, stopStream: Bool) async throws {
        session = nil
        current.output.stopAcceptingFrames(end: end)
        let task = Task {
            if stopStream {
                do {
                    try await current.stream.stopCapture()
                } catch {
                    // A system stop may already have won the race with the local stop button.
                    if !RecordingOutput.isSystemStop(error) {
                        await current.output.cancel()
                        throw error
                    }
                }
            }
            try await current.output.finish(end: end)
        }
        finalizing = task
        onFinalizing?()
        defer { finalizing = nil }
        try await task.value
    }

    func cancel() async {
        guard let current = session else { return }
        session = nil
        try? await current.stream.stopCapture()
        await current.output.cancel()
    }

    private func handle(_ event: RecordingOutput.Event, id: UUID) async {
        guard let current = session, current.id == id else { return }
        switch event {
        case .systemStop(let end):
            do {
                try await finalize(current, end: end, stopStream: false)
                onSystemStop?()
            } catch { current.failure(error.localizedDescription) }
        case .failed(let message):
            session = nil
            try? await current.stream.stopCapture()
            await current.output.cancel()
            current.failure(message)
        }
    }
}

/// All mutations happen on the same serial queue as the stream callbacks.
/// The frame PTS supplies precise spacing. The monotonic host clock covers
/// periods with no changed frames, including a stop during a pause.
struct RecordingTimeline {
    private var first: (pts: CMTime, uptime: TimeInterval)?
    private var last: CMTime?
    private var pausedAt: TimeInterval?
    private var resumedAt: TimeInterval?
    private var gaps: TimeInterval = 0
    private var waitingForResumeFrame = false
    var isPaused: Bool { pausedAt != nil }

    mutating func setPaused(_ paused: Bool, at uptime: TimeInterval) {
        guard uptime.isFinite else { return }
        if paused {
            if pausedAt == nil { pausedAt = uptime }
        } else if let start = pausedAt, uptime >= start {
            if first != nil {
                gaps += uptime - start
                waitingForResumeFrame = true
            }
            pausedAt = nil
            resumedAt = uptime
        }
    }

    mutating func accept(_ pts: CMTime, displayedAt: TimeInterval?) -> (time: CMTime, resumed: Bool)? {
        guard pausedAt == nil, pts.isNumeric else { return nil }
        // If WindowServer omits its host timestamp, infer the capture time
        // from the PTS, not the callback time. Older buffers may arrive late.
        let uptime = displayedAt ?? first.map { $0.uptime + (pts - $0.pts).seconds }
            ?? ProcessInfo.processInfo.systemUptime
        guard uptime.isFinite else { return nil }
        if let resumedAt, uptime < resumedAt { return nil }
        if first == nil { first = (pts, uptime) }
        guard let first else { return nil }
        let time = pts - first.pts - CMTime(seconds: gaps, preferredTimescale: 1_000_000_000)
        guard time.isNumeric, time >= .zero else { return nil }
        if let last, time <= last { return nil }
        last = time
        defer { waitingForResumeFrame = false }
        return (time, waitingForResumeFrame)
    }

    func duration(endingAt end: TimeInterval) -> CMTime {
        guard let first else { return .zero }
        let active = max(0, min(pausedAt ?? end, end) - first.uptime - gaps)
        return CMTime(seconds: active, preferredTimescale: 600)
    }
}

// ScreenCaptureKit invokes the delegate independently of the serial frame queue.
// Once the stream has stopped, drain already delivered frames before closing.
final class RecordingOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    enum Event: Sendable {
        case systemStop(TimeInterval)
        case failed(String)
    }

    let queue = DispatchQueue(label: "KitPetch.RecordingOutput", qos: .userInitiated)
    private let onEvent: @Sendable (Event) -> Void
    private let folder: URL
    private let partial: URL
    private let destination: URL
    private let movie: RecordingVideo?
    private let gif: RecordingGIF?
    private let ink: RecordingInkOutput?
    private let compositor = RecordingInkCompositor()
    private let frameInterval: CMTime
    private var lastWritten: CMTime?
    private var timeline = RecordingTimeline()
    private var failure: Error?
    private var closed = false

    init(size: RecordingSize, format: RecordingFormat, destination: URL, ink: RecordingInkOutput? = nil,
         onEvent: @escaping @Sendable (Event) -> Void) throws {
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw RecordingError("同名文件已存在，请更换文件名。")
        }
        self.destination = destination
        self.ink = ink
        frameInterval = CMTime(value: 1, timescale: format == .gif ? 12 : 30)
        self.onEvent = onEvent
        folder = destination.deletingLastPathComponent().appendingPathComponent(".KitPetch-\(UUID().uuidString)", isDirectory: true)
        partial = folder.appendingPathComponent(destination.lastPathComponent)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            if format == .gif {
                gif = try RecordingGIF(url: partial, width: size.width, height: size.height)
                movie = nil
            } else {
                movie = try RecordingVideo(url: partial, size: size, format: format)
                gif = nil
            }
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        super.init()
        // No periodic timer while idle. If a real SC frame already painted
        // the latest drawing this one-shot callback will have nothing to do.
        ink?.connect { [weak self] in
            guard let self else { return }
            queue.asyncAfter(deadline: .now() + frameInterval.seconds) { [weak self] in
                self?.refreshInk(at: ProcessInfo.processInfo.systemUptime)
            }
        }
    }

    static func isSystemStop(_ error: Error) -> Bool {
        let error = error as NSError
        guard error.domain == SCStreamErrorDomain else { return false }
        if #available(macOS 15, *), error.code == SCStreamError.Code.systemStoppedStream.rawValue { return true }
        return error.code == SCStreamError.Code.userStopped.rawValue ||
            error.code == SCStreamError.Code.attemptToStopStreamState.rawValue
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        if Self.isSystemStop(error) {
            onEvent(.systemStop(ProcessInfo.processInfo.systemUptime))
        } else {
            onEvent(.failed(error.localizedDescription))
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        consume(sample)
    }

    func setPaused(_ paused: Bool, at uptime: TimeInterval) {
        queue.async { [self] in
            guard !closed else { return }
            if paused, !timeline.isPaused { refreshInk(at: uptime, closing: true) }
            timeline.setPaused(paused, at: uptime)
            if !paused { ink?.resume() }
        }
    }

    func stopAcceptingFrames(end: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        // Drain prior callbacks, but never encode the UI transition or frames
        // received while awaiting SCStream.stopCapture().
        ink?.freeze()
        queue.async { [self] in closeFrames(at: end) }
    }

    private func closeFrames(at end: TimeInterval) {
        guard !closed else { return }
        refreshInk(at: end, closing: true)
        closed = true
        ink?.disconnect()
    }

    func consume(_ sample: CMSampleBuffer) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !closed, failure == nil, sample.isValid, sample.dataReadiness == .ready,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw),
              status == .complete || status == .started, sample.imageBuffer != nil,
              sample.presentationTimeStamp.isNumeric else { return }
        let displayTicks = (attachments.first?[.displayTime] as? NSNumber)?.uint64Value ?? 0
        let uptime = displayTicks > 0 ? CMClockMakeHostTimeFromSystemUnits(displayTicks).seconds : nil
        guard let frame = timeline.accept(sample.presentationTimeStamp, displayedAt: uptime) else { return }
        let layer = ink?.take(sample)?.layer
        if let lastWritten, frame.time <= lastWritten {
            // SC may deliver slightly late after a synthesized frame. Keep
            // its fresh background but never feed a backwards time to GIF.
            ink?.retry()
            return
        }
        encode(sample, layer: layer, at: frame.time, resumed: frame.resumed)
    }

    // Synthesized frames use the same pause-adjusted clock, without
    // advancing SC's PTS watermark or accepting a delayed paused frame.
    func refreshInk(at uptime: TimeInterval, closing: Bool = false) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !closed, failure == nil, let ink else { return }
        guard !timeline.isPaused else { ink.deferRefresh(); return }
        guard let frame = ink.take(nil) else { return }
        let time = timeline.duration(endingAt: uptime) - (closing ? frameInterval : .zero)
        guard time >= .zero, lastWritten.map({ time > $0 }) ?? true else {
            ink.retry()
            return
        }
        encode(frame.sample, layer: frame.layer, at: time, resumed: false)
    }

    private func encode(_ clean: CMSampleBuffer, layer: RecordingInkOutput.Layer?, at time: CMTime, resumed: Bool) {
        do {
            try autoreleasepool {
                let sample: CMSampleBuffer
                if let layer {
                    let source = layer.needsSource ? ink?.sourceImage() : nil
                    sample = try compositor.composite(clean, layer: layer, source: source)
                } else {
                    sample = clean
                }
                let accepted: Bool
                if let gif, let pixels = sample.imageBuffer {
                    accepted = try gif.append(pixels, at: time, resumed: resumed)
                } else if let movie {
                    accepted = try movie.append(sample, at: time, resumed: resumed)
                } else {
                    throw RecordingError("无法获取录制画面。")
                }
                // A sampled GIF/MJPEG frame or a busy H.264 writer must
                // not strand the last mark (or its removal) on a still screen.
                if accepted { lastWritten = time }
                else { ink?.retry() }
            }
        } catch {
            failure = error
            onEvent(.failed(error.localizedDescription))
        }
    }

    func finish(end: TimeInterval) async throws {
        ink?.freeze()
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async { [self] in
                    closeFrames(at: end)
                    let time = timeline.duration(endingAt: end)
                    do {
                        if let failure { throw failure }
                        if let movie {
                            try movie.finish(at: time) { continuation.resume(with: $0) }
                        } else {
                            try gif?.finish(at: time)
                            continuation.resume()
                        }
                    } catch { continuation.resume(throwing: error) }
                }
            }
            // FileManager.moveItem refuses to replace a file created while recording.
            try FileManager.default.moveItem(at: movie?.url ?? partial, to: destination)
            try? FileManager.default.removeItem(at: folder)
        } catch {
            await cancel()
            throw error
        }
    }

    func cancel() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                closed = true
                ink?.disconnect()
                movie?.cancel()
                gif?.cancel()
                try? FileManager.default.removeItem(at: folder)
                continuation.resume()
            }
        }
    }
}

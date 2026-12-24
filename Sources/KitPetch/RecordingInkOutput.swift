import AVFoundation
import VideoToolbox

/// One per stream. Only the latest immutable drawing and one unmodified
/// ScreenCaptureKit sample cross the UI / encoder queue boundary. The drawing
/// callback never has to synchronously ask the main thread for a snapshot.
final class RecordingInkOutput: @unchecked Sendable {
    typealias Draw = @Sendable (CGContext, CGImage?) -> Void
    struct Layer: Sendable {
        let size: CGSize
        let needsSource: Bool
        let draw: Draw
    }

    private let lock = NSLock()
    private var layer: Layer?
    private var clean: CMSampleBuffer?
    private var image: CGImage?
    private var dirty = false
    private var scheduled = false
    private var frozen = false
    private var schedule: (@Sendable () -> Void)?

    func publish(size: CGSize, needsSource: Bool, draw: Draw?) {
        lock.withLock {
            guard !frozen, layer != nil || draw != nil else { return }
            layer = draw.map { Layer(size: size, needsSource: needsSource, draw: $0) }
            invalidate()
        }
    }

    func sourceImage() -> CGImage? {
        let (sample, cached) = lock.withLock { (clean, image) }
        if let cached { return cached }
        guard let sample, let pixels = sample.imageBuffer else { return nil }
        var cg: CGImage?
        guard VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &cg) == noErr else { return nil }
        lock.withLock {
            if sample === clean { image = cg }
        }
        return cg
    }

    func connect(_ schedule: @escaping @Sendable () -> Void) {
        lock.withLock {
            frozen = false
            self.schedule = schedule
        }
    }

    // The main thread can dismiss the overlay immediately after Stop while
    // the writer queue is still draining already delivered samples.
    func freeze() {
        lock.withLock { frozen = true }
    }

    func disconnect() {
        lock.withLock {
            frozen = true
            schedule = nil
            layer = nil
            image = nil
            clean = nil
            dirty = false
            scheduled = false
        }
    }

    /// When the desktop does not change SCStream can go completely idle.
    /// Coalesce mouse moves and fading animations into one pending refresh.
    private func invalidate() {
        dirty = true
        guard !scheduled, let schedule else { return }
        scheduled = true
        schedule()
    }

    func retry() {
        lock.withLock { invalidate() }
    }

    func deferRefresh() {
        lock.withLock { scheduled = false }
    }

    func resume() {
        lock.withLock { if dirty { invalidate() } }
    }

    /// A real frame supersedes a queued redraw. Never feed a composited
    /// frame back to the next draw (otherwise fading strokes leave trails).
    func take(_ sample: CMSampleBuffer?) -> (sample: CMSampleBuffer, layer: Layer?)? {
        lock.withLock {
            if let sample {
                clean = sample
                image = nil
            } else {
                scheduled = false
                guard dirty else { return nil }
            }
            guard let clean else { return nil }
            dirty = false
            return (clean, layer)
        }
    }
}

/// Serial recording queue only. Preserve the original sRGB bytes outside
/// annotations, including on scaled GIFs and Retina/odd-pixel selections.
final class RecordingInkCompositor {
    private var pool: CVPixelBufferPool?
    private let error = RecordingError("无法合成录屏批注。")

    private func destination(width: Int, height: Int) throws -> CVPixelBuffer {
        if pool == nil {
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                kCVPixelBufferCGBitmapContextCompatibilityKey: true
            ]
            guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess
            else { throw error }
        }
        var result: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &result) == kCVReturnSuccess,
              let result, CVPixelBufferGetWidth(result) == width, CVPixelBufferGetHeight(result) == height
        else { throw error }
        return result
    }

    func composite(_ sample: CMSampleBuffer, layer: RecordingInkOutput.Layer, source: CGImage?) throws -> CMSampleBuffer {
        guard let pixels = sample.imageBuffer, CVPixelBufferGetPixelFormatType(pixels) == kCVPixelFormatType_32BGRA,
              layer.size.width.isFinite, layer.size.height.isFinite, min(layer.size.width, layer.size.height) > 0,
              !layer.needsSource || source != nil else { throw error }
        let w = CVPixelBufferGetWidth(pixels), h = CVPixelBufferGetHeight(pixels)
        let dst = try destination(width: w, height: h)
        guard CVPixelBufferLockBaseAddress(dst, []) == kCVReturnSuccess else { throw error }
        defer { CVPixelBufferUnlockBaseAddress(dst, []) }
        let stride = CVPixelBufferGetBytesPerRow(dst)
        guard let base = CVPixelBufferGetBaseAddress(dst),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: base, width: w, height: h, bitsPerComponent: 8,
                    bytesPerRow: stride, space: space,
                    bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
        else { throw error }
        do {
            guard CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess else { throw error }
            defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
            guard let src = CVPixelBufferGetBaseAddress(pixels) else { throw error }
            let srcStride = CVPixelBufferGetBytesPerRow(pixels)
            for y in 0..<h {
                memcpy(base.advanced(by: y * stride), src.advanced(by: y * srcStride), w * 4)
            }
        }
        context.scaleBy(x: CGFloat(w) / layer.size.width, y: CGFloat(h) / layer.size.height)
        layer.draw(context, source)
        context.flush()
        let timing = CMSampleTimingInfo(duration: sample.duration, presentationTimeStamp: sample.presentationTimeStamp,
                                        decodeTimeStamp: .invalid)
        return try RecordingVideoColor.sample(dst, timing: timing)
    }
}

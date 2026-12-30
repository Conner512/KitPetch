import AppKit
import CoreVideo
import ScreenCaptureKit

struct ScrollViewport {
    let source: CGRect
    let center: CGPoint
    let pixels: CGSize
    let scale: CGFloat

    init?(selection: CGRect, display: CGRect, primaryTop: CGFloat, scale: CGFloat) {
        let bounds = CGRect(origin: .zero, size: display.size)
        guard scale.isFinite, scale >= 1, !selection.isEmpty,
              RegionGeometry(bounds: bounds, scale: scale).valid(selection) else { return nil }
        self.scale = scale
        pixels = CaptureGeometry.pixels(selection.size, scale: scale)
        guard max(pixels.width, pixels.height) <= CGFloat(ScrollStitcher.maxSide),
              pixels.width * pixels.height <= CGFloat(ScrollStitcher.maxPixels) else { return nil }
        source = CaptureGeometry.flipped(selection, height: display.height)
        // Event locations are global Quartz points, even on a Retina display.
        center = CGPoint(x: display.minX + source.midX, y: primaryTop - display.maxY + source.midY)
    }

    var globalSource: CGRect {
        CGRect(x: center.x - source.width / 2, y: center.y - source.height / 2,
               width: source.width, height: source.height)
    }

    var wheelDelta: Int32 { -Int32(min(160, (source.height / 5).rounded(.down))) }
}

/// Make progress only on verified overlap. A posted wheel event by itself is
/// not evidence that the destination acted on it.
struct ScrollProgress {
    enum Action: Equatable { case wait, scroll, finish(String?) }
    private(set) var automatic: Bool
    private(set) var blocked = false
    private var retryPending = false
    private(set) var hint: String
    private(set) var driver = ScrollDriver.pixels
    private var workingDriver: ScrollDriver?
    private var lastAppend: TimeInterval
    private var lastStep: TimeInterval
    private var unchanged = 0
    private var retried = false
    private(set) var unmatched = false
    private var shortStepsRemaining = 0
    private(set) var useShortStep = false
    private var steps = 0

    init(automatic: Bool, now: TimeInterval) {
        self.automatic = automatic
        hint = automatic ? "正在自动滚动" : "请缓慢向下滚动"
        lastAppend = now
        lastStep = now
    }

    mutating func block(_ reason: String) {
        guard automatic else { return }
        blocked = true
        hint = reason
    }

    mutating func resume(automatic: Bool, now: TimeInterval) {
        // Switching to manual is also available while an automatic step
        // is in flight. Starting automation still requires a blocked session.
        guard blocked || (self.automatic && !automatic) else { return }
        // A missed join is different from starting on a stationary page.
        // Require the old image to match again before sending smaller steps.
        shortStepsRemaining = automatic && unmatched ? 2 : 0
        self.automatic = automatic
        blocked = false
        retryPending = automatic
        unchanged = 0
        retried = false
        driver = workingDriver ?? .pixels
        lastStep = now
        lastAppend = now
        hint = automatic ? "正在重试自动滚动" : "请缓慢向下滚动"
    }

    private mutating func step(at now: TimeInterval) -> Action {
        guard steps < 180 else { return .finish("已达到自动滚动次数上限，请分段截取。") }
        steps += 1
        lastStep = now
        unchanged = 0
        useShortStep = shortStepsRemaining > 0
        if useShortStep { shortStepsRemaining -= 1 }
        return .scroll
    }

    mutating func advance(_ result: ScrollStitcher.Result?, count: Int, now: TimeInterval,
                          finishing: Bool) -> Action {
        if blocked { return finishing ? .finish(nil) : .wait }
        switch result {
        case .appended:
            if automatic && count > 1 {
                if !retryPending { workingDriver = driver }
                if unmatched { shortStepsRemaining = 2 }
            }
            unmatched = false
            retried = false
            lastAppend = now
            if automatic { hint = "正在自动滚动" }
            else if count > 1 { hint = "请缓慢向下滚动" }
        case .limit:
            return .finish("已达到长图尺寸上限，请分段截取。")
        case .noMatch:
            guard count > 0 else { return .finish("无法读取首屏，请调整区域重试。") }
            unmatched = true
            unchanged = 0
            hint = automatic ? "正在核对重叠内容…" : "请稍向上滚动，找回重叠区域"
        case .unchanged:
            if unmatched { hint = automatic ? "正在自动滚动" : "请缓慢向下滚动" }
            unmatched = false
            unchanged += 1
        case nil: unchanged = 0 // page is still settling
        }
        if finishing || now - lastAppend >= 120 {
            if unmatched { return .finish("末段未能匹配，仅保留已拼接的部分。") }
            return .finish(finishing ? nil : "两分钟没有新增内容，已结束滚动截图。")
        }
        guard automatic else { return .wait }
        if result == .appended || (retryPending && result == .unchanged) {
            retryPending = false
            return step(at: now)
        }

        let elapsed = now - lastStep
        if result == .unchanged, unchanged >= 2, elapsed >= 0.68 {
            // Two consistent frames, not a loading placeholder. First try the
            // next compatible delivery method; keep the one that actually moves.
            if count == 1 {
                switch driver {
                case .pixels: driver = .lines
                case .lines: driver = .verticalBar
                case .verticalBar:
                    block("页面未移动，可能已到底")
                    return .wait
                }
                hint = "正在重试自动滚动"
                return step(at: now)
            }
            // After prior success retry one missed input before declaring the end.
            if !retried {
                retried = true
                return step(at: now)
            }
            if elapsed >= 0.95 { return .finish(nil) }
        }
        if elapsed >= 2.4 {
            block(unmatched ? "稍向上滚动后重试" : "页面持续变化")
        }
        return .wait
    }
}

/// The clipboard always receives a lossless PNG. When another file format
/// is requested, prepare that representation from the same source pixels.
struct ScrollExport {
    let png: Data?
    let format: StillFormat
    let file: Data?
}

/// Keep expensive comparisons, stitching and final rendering serial and off the UI thread.
actor ScrollAssembler {
    private var stitcher = ScrollStitcher()
    private var previous: [UInt8]?
    private var waitingSince: TimeInterval?
    private var intermediates: [CGImage] = []
    private var stepStart: TimeInterval?
    private var lastPreview = -Double.infinity
    private var needsPreview = false

    // A new wheel event (including a retry) must not inherit the deadline
    // or the stability sample from an earlier idle or mismatched step.
    func beginStep(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        resetSampling()
        stepStart = now
    }

    func resetSampling() {
        stepStart = nil
        waitingSince = nil
        previous = nil
        intermediates.removeAll(keepingCapacity: true)
    }

    private func keepIntermediate(_ image: CGImage) {
        guard stepStart != nil, stitcher.count > 0, intermediates.count < 2 else { return }
        // Never hold a full sequence of ScreenCaptureKit surfaces. At 4K
        // the frame can exceed this budget by itself, so skip the fallback.
        let available = 24 * 1024 * 1024 - intermediates.reduce(0) { $0 + $1.bytesPerRow * $1.height }
        if image.bytesPerRow <= available / max(1, image.height) { intermediates.append(image) }
    }

    func append(_ image: CGImage, waitForStill: Bool,
                now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> (ScrollStitcher.Result?, Int, Int, CGImage?) {
        autoreleasepool {
            if waitForStill, let sample = thumbnail(image) {
                let reference = previous
                previous = sample
                if waitingSince == nil { waitingSince = now }
                // Small animations must not permanently block an otherwise
                // verifiable overlap. The stitcher still verifies the seam.
                let still = reference.map { Self.stable($0, sample, tolerance: stitcher.count == 0 ? 4 : 10) } == true
                let tooEarly = stepStart.map { now - $0 < 0.19 } ?? false
                if now - (waitingSince ?? now) < 0.65 && (!still || tooEarly) {
                    if !still { keepIntermediate(image) }
                    return (nil, stitcher.height, stitcher.count, nil)
                }
            }
            let result = stitcher.append(image, through: intermediates, automaticStep: stepStart != nil)
            if result == .appended {
                resetSampling()
                needsPreview = true
            } else if result == .noMatch || result == .limit {
                // Don't retry the same failed bridge on every idle sample.
                intermediates.removeAll(keepingCapacity: true)
            }
            var preview: CGImage?
            if needsPreview && (now - lastPreview >= 0.14 || !waitForStill && stitcher.count == 1) {
                let pixels = ScrollPreviewLayout.thumbnailPixels
                preview = stitcher.preview(maxWidth: pixels.width, maxHeight: pixels.height)
                needsPreview = preview == nil
                lastPreview = now
            }
            return (result, stitcher.height, stitcher.count, preview)
        }
    }

    func output() -> CGImage? { autoreleasepool { stitcher.output() } }

    // Release bridge samples, the matching profile and mutable storage
    // before compression. Only the provider for the final raster survives.
    func takeOutput() -> CGImage? {
        let image = output()
        resetSampling()
        stitcher = ScrollStitcher()
        needsPreview = false
        lastPreview = -Double.infinity
        return image
    }

    func encode(_ image: CGImage, scale: CGFloat, format: StillFormat) -> ScrollExport {
        let dpi = CGSize(width: scale * 72, height: scale * 72)
        let png = Task.isCancelled ? nil : autoreleasepool { StillFormat.pngData(image, dpi: dpi) }
        let file: Data?
        if format == .png || png == nil || Task.isCancelled {
            file = format == .png ? png : nil
        } else {
            file = autoreleasepool { format.encoded(fromPixels: image, dpi: dpi) }
        }
        return ScrollExport(png: png, format: format, file: file)
    }

    // Small animated elements and disappearing scrollbars shouldn't stall capture.
    private static func stable(_ a: [UInt8], _ b: [UInt8], tolerance: Int) -> Bool {
        var changed = 0
        for i in a.indices where abs(Int(a[i]) - Int(b[i])) > tolerance {
            changed += 1
            if changed > a.count / 50 { return false }
        }
        return true
    }

    private func thumbnail(_ image: CGImage) -> [UInt8]? {
        let w = 96, h = 64
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let data = context.data else { return nil }
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return withExtendedLifetime(context) {
            Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: w * h))
        }
    }
}

@MainActor
final class ScrollCapture: NSObject {
    private(set) var sourceBundleID: String?
    private var privacyWatch: ScrollExclusionWatch?
    var unverifiedApps: Set<String> { privacyWatch?.unverified ?? [] }
    private var task: Task<Void, Never>?
    private var completion: ((NSImage?, ScrollExport?, String?) -> Void)?
    private var finishing = false
    private var interrupted = false
    private var recovery: CaptureProgress.Recovery?
    private var pointer = ScrollPointer()

    func recover(_ choice: CaptureProgress.Recovery) {
        guard task != nil, !finishing, !interrupted else { return }
        recovery = choice
    }

    func start(region: CaptureRegion, automatic: Bool, exclusions: Set<String>,
               progress: @escaping (_ height: Int, _ count: Int, _ hint: String, _ preview: CGImage?, _ blocked: Bool) -> Void,
               prepareExport: @escaping () -> StillFormat?,
               completion: @escaping (_ image: NSImage?, _ prepared: ScrollExport?, _ error: String?) -> Void) {
        guard task == nil else { completion(nil, nil, "请先结束当前滚动截图。"); return }
        sourceBundleID = nil
        let screen = region.screen
        let native = CGFloat(region.filter.pointPixelScale)
        guard let top = NSScreen.screens.first?.frame.maxY,
              let viewport = ScrollViewport(selection: region.rect, display: screen.frame, primaryTop: top,
                                             scale: CaptureRaster.scale(filter: native, backing: screen.backingScaleFactor)) else {
            completion(nil, nil, "选区尺寸不适合滚动截图，请调整后重试。")
            return
        }
        privacyWatch = ScrollExclusionWatch(
            region: viewport.globalSource,
            excluding: exclusions, filteredProcesses: region.occlusionCheck?.filteredProcesses ?? [])
        self.completion = completion
        recovery = nil
        finishing = false
        interrupted = false
        NotificationCenter.default.addObserver(self, selector: #selector(invalidated),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        for event in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.willSleepNotification,
                      NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(invalidated),
                                                             name: event, object: nil)
        }
        task = Task { @MainActor [weak self] in
            // A direct click dismisses the picker and starts scrolling in the
            // same event. Let WindowServer retire its overlay before hit testing.
            do { try await Task.sleep(for: .milliseconds(85)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            guard !interrupted else { complete(nil, "桌面已变化，已取消滚动截图。"); return }
            var failure: String?
            let start = await ScrollStart.choose(automatic: automatic, lookup: {
                self.window(at: viewport.center)
            }, prepare: { target in
                guard let app = NSRunningApplication(processIdentifier: target.pid) else {
                    return "目标应用已关闭"
                }
                return await self.prepareAutomatic(viewport, target: target, app: app)
            }, recover: { reason in
                self.releasePointer()
                progress(0, 0, reason, nil, true)
                let result = await self.awaitRecovery { true }
                failure = result.warning
                if result.choice != nil { progress(0, 0, "正在重新识别窗口…", nil, false) }
                return result.choice
            })
            guard !Task.isCancelled else { return }
            guard !finishing, !interrupted else {
                complete(nil, interrupted ? "桌面已变化，已取消滚动截图。" : nil)
                return
            }
            guard let start, let app = NSRunningApplication(processIdentifier: start.target.pid) else {
                complete(nil, failure ?? "请将选区中心放在可滚动的应用窗口内。")
                return
            }
            sourceBundleID = app.bundleIdentifier
            await run(region: region, viewport: viewport, target: start.target, app: app,
                      automatic: start.automatic, progress: progress, prepareExport: prepareExport)
        }
    }

    private func awaitRecovery(isCurrent: () -> Bool) async
        -> (choice: CaptureProgress.Recovery?, warning: String?) {
        defer { recovery = nil }
        let since = ProcessInfo.processInfo.systemUptime
        while !interrupted && !finishing && !Task.isCancelled {
            guard isCurrent() else { return (nil, "目标窗口已改变，滚动截图已停止。") }
            if let recovery { return (recovery, nil) }
            if ProcessInfo.processInfo.systemUptime - since >= 120 {
                return (nil, "自动滚动暂停已超过两分钟。")
            }
            do { try await Task.sleep(for: .milliseconds(90)) } catch { break }
        }
        return (nil, nil)
    }

    func finish() { finishing = true }

    func cancel() { complete(nil, nil) }

    @objc private func invalidated() { interrupted = true }

    private func complete(_ image: NSImage?, _ message: String?, prepared: ScrollExport? = nil) {
        guard let callback = completion else { return }
        completion = nil
        releasePointer()
        task?.cancel()
        task = nil
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        callback(image, prepared, message)
    }

    private func window(at point: CGPoint) -> ScrollWindow? {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[String: Any]] else { return nil }
        privacyWatch?.observe(windows) { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
        let controls = CaptureWindowID.collect(NSApp.windows, matching: { $0.ignoresMouseEvents })
        guard let primaryTop = NSScreen.screens.first?.frame.maxY else { return nil }
        return ScrollWindow.resolve(at: point, primaryTop: primaryTop, in: windows, ownPID: getpid(),
            transparentControls: controls,
            hit: { NSWindow.windowNumber(at: $0, belowWindowWithWindowNumber: $1) },
            owner: { ScrollWindow.owner(of: $0) },
            accessibility: { ScrollAXWindow.hit(at: point) })
    }

    // A nonactivating picker may dismiss before the original app has been
    // made active again. Check the selected window at every suspension.
    private func activateTarget(_ app: NSRunningApplication, target: ScrollWindow, center: CGPoint) async -> Bool {
        let workspace = NSWorkspace.shared
        let initial = workspace.frontmostApplication?.processIdentifier
        let own = ProcessInfo.processInfo.processIdentifier
        for attempt in 0...12 {
            guard !Task.isCancelled, !interrupted, !finishing,
                  !app.isTerminated, target.sameTarget(as: window(at: center)) else { return false }
            let front = workspace.frontmostApplication?.processIdentifier
            if app.isActive, front == target.pid { return true }
            guard front == initial || front == own || front == target.pid else { return false }
            if attempt == 1 {
                if front == own { NSApp.yieldActivation(to: app) }
                _ = app.activate(options: [])
            }
            if attempt < 12 {
                do { try await Task.sleep(for: .milliseconds(55)) } catch { return false }
            }
        }
        return false
    }

    private var cursor: CGPoint? {
        if let point = CGEvent(source: nil)?.location { return point }
        guard let top = NSScreen.screens.first?.frame.maxY else { return nil }
        let point = NSEvent.mouseLocation
        return CGPoint(x: point.x, y: top - point.y)
    }

    private var inputFree: Bool {
        NSEvent.pressedMouseButtons == 0 &&
        NSEvent.modifierFlags.intersection([.control, .option, .shift, .command]).isEmpty
    }

    private func releasePointer() {
        let current = !interrupted && inputFree ? cursor : nil
        pointer.release(at: current) { CGWarpMouseCursorPosition($0) == .success }
    }

    private func ready(for target: ScrollWindow, at center: CGPoint, app: NSRunningApplication) -> Bool {
        !Task.isCancelled && !finishing && !interrupted && !app.isTerminated && app.isActive &&
            target.canScroll(frontPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                             visible: window(at: center), permitted: CGPreflightPostEventAccess())
    }

    // Called once per explicit automatic start, never in a frame or timer loop.
    private func prepareAutomatic(_ viewport: ScrollViewport, target: ScrollWindow,
                                  app: NSRunningApplication) async -> String? {
        guard target.isContentWindow else { return "选区中心未识别到可操作窗口" }
        guard CGPreflightPostEventAccess() else { return "缺少设备控制权限" }
        guard await activateTarget(app, target: target, center: viewport.center),
              ready(for: target, at: viewport.center, app: app) else { return "滚动区域未激活" }
        guard inputFree else { return "请松开按键后重试" }
        guard let current = cursor,
              pointer.place(at: viewport.center, from: current, warp: { CGWarpMouseCursorPosition($0) == .success })
        else { return "无法定位鼠标" }
        // Capture the baseline *after* hover styles and the picker have settled.
        try? await Task.sleep(for: .milliseconds(130))
        return nil
    }

    private func scroll(_ viewport: ScrollViewport, in target: ScrollWindow, app: NSRunningApplication,
                        driver: ScrollDriver, shortStep: Bool, pixelLimit: Int32) -> Bool {
        driver.send(viewport, to: target, shortStep: shortStep, pixelLimit: pixelLimit) {
            ready(for: target, at: viewport.center, app: app) && inputFree &&
            cursor.map { ScrollPointer.near($0, viewport.center) } == true
        }
    }

    // A suspended system capture must not strand the status panel after
    // display removal. Stop the consumer on timeout and ignore late replies.
    private struct FrameUnavailable: Error {}
    private func frame(filter: SCContentFilter, config: SCStreamConfiguration) async throws -> CGImage {
        let frames = AsyncThrowingStream<CGImage, Error> { writer in
            let timeout = Task {
                try await Task.sleep(for: .seconds(5))
                writer.finish(throwing: FrameUnavailable())
            }
            writer.onTermination = { _ in timeout.cancel() }
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) { image, error in
                if let image { writer.yield(image) }
                writer.finish(throwing: error)
            }
        }
        var reader = frames.makeAsyncIterator()
        guard let image = try await reader.next() else { throw FrameUnavailable() }
        return image
    }

    private func run(region: CaptureRegion, viewport: ScrollViewport, target: ScrollWindow,
                     app: NSRunningApplication, automatic: Bool,
                     progress: @escaping (Int, Int, String, CGImage?, Bool) -> Void,
                     prepareExport: () -> StillFormat?) async {
        let config = SCStreamConfiguration()
        let grid = StillCaptureGrid(size: viewport.source.size, area: viewport.source, scale: viewport.scale)
        grid.configure(config, wideGamut: region.screen.canRepresent(.p3))
        let visible = await ScrollAXWindow.visibleArea(at: viewport.center, in: target)
        guard !Task.isCancelled else { return }
        let coverage = visible.flatMap { ScrollCoverage(selection: viewport.globalSource, viewport: $0) }
        let startedAt = ProcessInfo.processInfo.systemUptime
        var assembler = ScrollAssembler()
        var plan = ScrollProgress(automatic: automatic, now: ProcessInfo.processInfo.systemUptime)
        var pace = ScrollPace(viewport: viewport)
        var measuringWheel = false
        var delay = 0
        var count = 0
        var lastHeight = 0
        var warning: String?
        // The initial hit and cursor placement were confirmed by ScrollStart.
        var prepare = false
        capture: while !Task.isCancelled {
            if interrupted { break }
            if prepare && !finishing {
                prepare = false
                if let reason = await prepareAutomatic(viewport, target: target, app: app) {
                    plan.block(reason)
                }
                guard !Task.isCancelled, !interrupted else { break }
            }
            if plan.blocked {
                releasePointer()
                measuringWheel = false
                await assembler.resetSampling()
                guard !Task.isCancelled else { return }
                progress(lastHeight, count, plan.hint, nil, true)
                let result = await awaitRecovery {
                    !app.isTerminated && target.sameTarget(as: self.window(at: viewport.center))
                }
                guard let choice = result.choice else {
                    warning = result.warning ?? (plan.unmatched ? "末段未能匹配，仅保留已拼接的部分。" : nil)
                    break
                }
                prepare = choice == .retry
                // A stationary first frame can be repositioned from the bottom.
                // A failed join must retain even the first frame to avoid losing
                // the top of the document when the user clicks Retry.
                if prepare && count <= 1 && !plan.unmatched {
                    assembler = ScrollAssembler()
                    lastHeight = 0
                    count = 0
                }
                plan.resume(automatic: prepare, now: ProcessInfo.processInfo.systemUptime)
                progress(lastHeight, count, plan.hint, nil, false)
                delay = 0
                continue
            }
            let image: CGImage
            let finalFrame: Bool
            do {
                try await Task.sleep(for: .milliseconds(delay))
                guard !interrupted else { break }
                guard !app.isTerminated, (!plan.automatic || app.isActive),
                      target.sameTarget(as: window(at: viewport.center)) else {
                    warning = "目标窗口已改变，滚动截图已停止。"
                    break
                }
                finalFrame = finishing
                let captured = try await frame(filter: region.filter, config: config)
                guard let pixels = grid.extract(captured) else {
                    warning = "采集尺寸已改变，滚动截图已停止。"
                    break
                }
                // A single unobstructed first frame cannot certify a long
                // capture. Check every sample until a difference is found.
                if let check = region.occlusionCheck, !check.candidates.contains(where: {
                    $0.caseInsensitiveCompare(sourceBundleID ?? "") == .orderedSame
                }) {
                    await check.inspect(pixels, grid: grid, wideGamut: region.screen.canRepresent(.p3))
                }
                image = pixels
            } catch is FrameUnavailable {
                warning = "未能及时读取屏幕，滚动截图已停止。"
                break
            } catch {
                warning = "无法继续截图，请检查录屏权限。"
                break
            }
            guard !Task.isCancelled else { return }
            guard !interrupted else { break }
            guard target.sameTarget(as: window(at: viewport.center)), !app.isTerminated,
                  (!plan.automatic || app.isActive) else {
                warning = "目标窗口已改变，滚动截图已停止。"
                break
            }
            // Wait for hover highlighting to settle before committing the first
            // automatic frame too. Manual scrolling still keeps intermediate frames.
            let (result, height, frames, preview) = await assembler.append(image,
                waitForStill: plan.automatic && !finalFrame)
            guard !Task.isCancelled else { return }
            if measuringWheel, result == .appended {
                pace.observe(distance: height - lastHeight, shortStep: plan.useShortStep, bridged: frames > count + 1)
                measuringWheel = false
            }
            count = frames
            lastHeight = height
            guard !interrupted else { break }
            // Consume the request after accepting this sample, before deciding
            // whether to send another wheel event. Keep the assembler and target.
            if recovery == .manual && plan.automatic {
                recovery = nil
                releasePointer()
                measuringWheel = false
                plan.resume(automatic: false, now: ProcessInfo.processInfo.systemUptime)
            }
            let action = plan.advance(result, count: count, now: ProcessInfo.processInfo.systemUptime,
                                      finishing: finalFrame)
            delay = plan.automatic && result == nil ? 75 : 115
            switch action {
            case .scroll:
                if !finishing {
                    if scroll(viewport, in: target, app: app, driver: plan.driver,
                              shortStep: plan.useShortStep, pixelLimit: pace.pixelLimit) {
                        measuringWheel = plan.driver == .pixels
                        await assembler.beginStep()
                        guard !Task.isCancelled else { return }
                        delay = 60
                    } else if !app.isActive || app.isTerminated || !target.sameTarget(as: window(at: viewport.center)) {
                        warning = "目标窗口已改变，滚动截图已停止。"
                        break capture
                    } else if !CGPreflightPostEventAccess() {
                        plan.block("缺少设备控制权限")
                    } else if !inputFree {
                        plan.block("请松开按键后重试")
                    } else if cursor.map({ ScrollPointer.near($0, viewport.center) }) != true {
                        plan.block("鼠标已移开")
                    } else {
                        plan.block("页面未移动，可能已到底")
                    }
                }
            case .wait: break
            case .finish(let message):
                warning = message
                break capture
            }
            let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
            let hint = coverage?.hint(plan, elapsed: elapsed) ?? plan.hint
            progress(height, count, hint, preview, plan.blocked)
        }
        guard !Task.isCancelled else { return }
        releasePointer()
        let output = await assembler.takeOutput()
        guard !Task.isCancelled else { return }
        if warning == nil, !interrupted, count > 1, coverage != nil,
           let final = await ScrollAXWindow.visibleArea(at: viewport.center, in: target),
           let crop = ScrollCoverage(selection: viewport.globalSource, viewport: final) {
            // A collapsing toolbar can change the usable height during
            // scrolling. Warn only for a gap still present at completion.
            warning = CaptureLabels()(crop.rawValue)
        }
        guard !Task.isCancelled else { return }
        guard let output else {
            complete(nil, interrupted ? "桌面或显示器已改变，滚动截图已停止。" : warning ?? "未能生成滚动截图。")
            return
        }
        var prepared: ScrollExport?
        if let format = prepareExport() {
            prepared = await assembler.encode(output, scale: viewport.scale, format: format)
        }
        guard !Task.isCancelled else { return }
        if interrupted { warning = "桌面或显示器已改变，滚动截图已停止。" }
        let size = CGSize(width: CGFloat(output.width) / viewport.scale,
                          height: CGFloat(output.height) / viewport.scale)
        if count == 1 {
            warning = (warning ?? "未检测到有效滚动。") + "仅保留首屏。"
        }
        complete(StillFormat.image(output, logicalSize: size), warning, prepared: prepared)
    }
}

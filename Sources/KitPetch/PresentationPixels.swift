import AppKit
import ScreenCaptureKit

/// Only the visible lens and mosaic rectangles are sampled. No stream, full
/// desktop buffer, file, pasteboard or frames in the undo stack.
@MainActor
final class PresentationPixels {
    struct Request: Equatable {
        let sequence: Int
        let area: CGRect
        let lens: Bool

        func source(in size: CGSize) -> CGRect {
            CGRect(x: area.minX, y: size.height - area.maxY, width: area.width, height: area.height)
        }

        // A drag keeps the same sequence even as its mosaic rectangle changes.
        // Keep the moving lens responsive, but never stretch an old mosaic tile
        // over a new area while waiting for a matching sample.
        func accepts(_ sample: Request) -> Bool {
            self == sample || (lens && sample.lens && sequence == sample.sequence)
        }
    }

    let allowed: () -> Bool
    private let sample: (Request) async -> CGImage?
    private var pending = [Request]()
    private var task: Task<Void, Never>?
    private var turn = 0
    private(set) var images = [Int: CGImage]()
    var onChange: (() -> Void)?

    init(allowed: @escaping () -> Bool, sample: @escaping (Request) async -> CGImage?) {
        self.allowed = allowed
        self.sample = sample
    }

    convenience init(screen: NSScreen, excluded: @escaping () -> Set<String>) {
        let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        let size = screen.frame.size
        self.init(allowed: { id != nil && CGPreflightScreenCaptureAccess() }) { request in
            guard let id, let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                  !Task.isCancelled, let display = content.displays.first(where: { $0.displayID == id }),
                  display.frame.size == size else { return nil }
            let area = request.source(in: size).integral
            let global = area.offsetBy(dx: display.frame.minX, dy: display.frame.minY)
            let rules = Set(excluded().map { $0.lowercased() })
            // Don't unmask a window underneath a protected app. Abstain if an
            // excluded surface intersects this sample, even if partly obscured.
            let own = CaptureWindowID.collect(NSApp.windows) { $0 is CaptureOverlayPanel && $0.isVisible }
            let overlays = content.windows.filter { own.contains($0.windowID) }
            guard overlays.contains(where: { $0.frame.contains(global) }),
                  !content.windows.contains(where: {
                      $0.frame.intersects(global) && rules.contains($0.owningApplication?.bundleIdentifier.lowercased() ?? "")
                  }) else { return nil }
            let filter = SCContentFilter(display: display, excludingWindows: overlays)
            let config = SCStreamConfiguration()
            // Downsample a mosaic before it even reaches the drawing layer.
            let scale: CGFloat = request.lens ? 2 : 1.0 / 12
            let pixels = CGSize(width: max(1, (area.width * scale).rounded()),
                                height: max(1, (area.height * scale).rounded()))
            CaptureRaster.configure(config, pixels: pixels, source: area, wideGamut: false, cursor: false)
            config.scalesToFit = true
            config.preservesAspectRatio = false
            guard CGPreflightScreenCaptureAccess(), !Task.isCancelled,
                  let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
                  !Task.isCancelled, rules == Set(excluded().map({ $0.lowercased() })) else { return nil }
            if !rules.isEmpty {
                guard let rows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]]
                else { return nil }
                var watch = ScrollExclusionWatch(region: global, excluding: rules, filteredProcesses: [])
                watch.observe(rows) { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
                guard watch.unverified.isEmpty else { return nil }
            }
            return image
        }
    }

    static func requests(_ snapshot: RecordingInkDrawing) -> [Request] {
        let masks = snapshot.marks.filter { $0.tool == .mosaic }.map(\.box)
        return snapshot.marks.reversed().compactMap { mark in
            let area: CGRect
            switch mark.tool {
            case .mosaic: area = mark.box.intersection(snapshot.bounds)
            case .magnifier:
                area = mark.lensSource(in: snapshot.bounds)
                guard !masks.contains(where: { $0.intersects(area.insetBy(dx: -1, dy: -1)) }) else { return nil }
            default: return nil
            }
            guard !area.isEmpty else { return nil }
            return Request(sequence: mark.sequence, area: area, lens: mark.tool == .magnifier)
        }
    }

    func update(_ snapshot: RecordingInkDrawing?) {
        guard snapshot != nil || task != nil else { return }
        let requests = snapshot.map(Self.requests) ?? []
        guard !requests.isEmpty, allowed() else { stop(); return }
        for old in pending where !requests.contains(where: { $0.accepts(old) }) {
            images.removeValue(forKey: old.sequence)
        }
        pending = requests
        guard task == nil else { return }
        task = Task { @MainActor [weak self] in
            while !Task.isCancelled, let self, !pending.isEmpty {
                guard allowed() else { stop(); onChange?(); return }
                let lens = pending[0].lens
                let request = pending[lens ? 0 : turn % pending.count]
                let image = await sample(request)
                guard !Task.isCancelled else { return }
                guard allowed() else { stop(); onChange?(); return }
                if pending.contains(where: { $0.accepts(request) }) {
                    images[request.sequence] = image
                    onChange?()
                }
                if !lens { turn &+= 1 }
                try? await Task.sleep(for: .milliseconds(lens ? 35 : max(60, 300 / pending.count)))
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        pending.removeAll()
        images.removeAll()
    }
}

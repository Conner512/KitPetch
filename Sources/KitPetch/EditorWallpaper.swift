import SwiftUI
import Combine

/// A new tap, a different background choice, or leaving the panel retires
/// the old request. A late reply cannot overwrite a later editing action.
@MainActor
final class EditorWallpaper: ObservableObject {
    @Published private(set) var loading = false
    @Published private(set) var unavailable = false
    private var task: Task<Void, Never>?

    func cancel() {
        task?.cancel()
        task = nil
        loading = false
        unavailable = false
    }

    @discardableResult
    func refresh(_ selection: Binding<ShotBackground>, automatic: Bool = false,
                 fetch: @escaping @MainActor () async -> ShotBackground?) -> Task<Void, Never> {
        let original = selection.wrappedValue
        cancel()
        loading = !automatic
        let next = Task { @MainActor [weak self] in
            if automatic {
                // Let a Space transition or a display move settle first.
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            let source = await fetch()
            guard !Task.isCancelled, let self else { return }
            self.loading = false
            self.task = nil
            var current = selection.wrappedValue
            guard current.style == original.style, current.imagePixels === original.imagePixels else { return }
            guard var source, source.style == .wallpaper, let pixels = source.imagePixels else {
                self.unavailable = true
                return
            }
            if current.style == .wallpaper {
                source.blur = current.blur
                if let old = current.imagePixels, old === pixels || (automatic && Self.samePreview(old, pixels)) { return }
            }
            current.useSource(from: source)
            selection.wrappedValue = current
        }
        task = next
        return next
    }

    // Do not create a new undo step or retain another 4K frame just because
    // the user switched applications and returned to the same picture.
    private static func samePreview(_ lhs: CGImage, _ rhs: CGImage) -> Bool {
        guard lhs.width == rhs.width, lhs.height == rhs.height else { return false }
        func sample(_ image: CGImage) -> Data? {
            guard let context = ShotBackground.bitmap(CGSize(width: 96, height: 64),
                                                       space: CGColorSpace(name: CGColorSpace.sRGB)),
                  let bytes = context.data else { return nil }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: 96, height: 64))
            return Data(bytes: bytes, count: context.bytesPerRow * context.height)
        }
        guard let a = sample(lhs), let b = sample(rhs) else { return false }
        return a == b
    }
}

/// Respond only to changes concerning the visible editor. No timer or
/// continuous screen stream runs while the user edits a screenshot.
struct EditorWallpaperEvents: NSViewRepresentable {
    let refresh: (NSScreen) -> Void

    final class Monitor: NSView {
        var refresh: ((NSScreen) -> Void)?
        private var subscriptions = Set<AnyCancellable>()

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            subscriptions.removeAll()
            guard let window else { return }
            let center = NotificationCenter.default
            let spaces = NSWorkspace.shared.notificationCenter
            Publishers.Merge3(center.publisher(for: NSWindow.didBecomeKeyNotification, object: window),
                              center.publisher(for: NSWindow.didChangeScreenNotification, object: window),
                              spaces.publisher(for: NSWorkspace.activeSpaceDidChangeNotification))
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self, let window = self.window, window.isVisible,
                          window.isKeyWindow, let screen = window.screen else { return }
                    self.refresh?(screen)
                }.store(in: &subscriptions)
        }
    }

    func makeNSView(context: Context) -> Monitor { Monitor(frame: .zero) }
    func updateNSView(_ view: Monitor, context: Context) { view.refresh = refresh }
}

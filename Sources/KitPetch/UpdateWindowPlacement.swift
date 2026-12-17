import AppKit
import Sparkle

/// Pin just the updater UI to the display containing Settings. Both the
/// checking panel and the release notes window have Sparkle controllers.
@MainActor
final class UpdateWindowPlacement: NSObject {
    private var settings: () -> NSWindow? = { nil }
    private let isUpdateWindow: @MainActor (NSWindow) -> Bool
    private weak var attached: NSWindow?
    private weak var detached: NSWindow?
    private weak var pending: NSWindow?
    private var showingModal = false
    private var observing = false

    init(ownsWindow: @escaping @MainActor (NSWindow) -> Bool = { window in
        guard let controller = window.windowController else { return false }
        return Bundle(for: type(of: controller)) == Bundle(for: SPUUpdater.self)
    }) {
        isUpdateWindow = ownsWindow
    }

    func observe(_ settings: @escaping () -> NSWindow?) {
        self.settings = settings
        guard !observing else { return }
        observing = true
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didChangeOcclusionStateNotification,
                     NSWindow.didResizeNotification, NSWindow.didMoveNotification,
                     NSWindow.willMoveNotification, NSWindow.willStartLiveResizeNotification,
                     NSWindow.willCloseNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(changed(_:)), name: name, object: nil)
        }
    }

    /// A check from Settings can bring an existing Sparkle session forward.
    func prepareForCheck() {
        guard anchor != nil else { return }
        for window in NSApp.windows where window.isVisible && isUpdateWindow(window) {
            place(window)
        }
    }

    /// Sparkle uses a plain NSAlert for "up to date" and network errors.
    /// Scope this exception to the driver's own modal run loop.
    func willShowModalAlert() {
        showingModal = true
        RunLoop.main.perform(inModes: [.modalPanel]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.showingModal, let modal = NSApp.modalWindow, modal.delegate is NSAlert else { return }
                self.place(modal)
            }
        }
    }

    func didShowModalAlert() { showingModal = false }

    private var anchor: NSWindow? {
        guard let window = settings(), window.isVisible, !window.isMiniaturized else { return nil }
        return window
    }

    @objc private func changed(_ note: Notification) {
        guard let window = note.object as? NSWindow else { return }
        if note.name == NSWindow.willCloseNotification {
            if window === pending { pending = nil }
            if window === attached { attached = nil }
            if window === detached { detached = nil }
            return
        }
        guard let settings = anchor else { return }
        if window === settings {
            if (note.name == NSWindow.didMoveNotification || note.name == NSWindow.didResizeNotification),
               let attached { place(attached) }
            return
        }
        if note.name == NSWindow.didMoveNotification { return }
        guard isUpdateWindow(window) ||
                (showingModal && window.delegate is NSAlert && NSApp.modalWindow === window) else { return }
        if note.name == NSWindow.willMoveNotification || note.name == NSWindow.willStartLiveResizeNotification {
            detached = window
            return
        }

        if window.isVisible {
            place(window)
        } else if note.name == NSWindow.didResizeNotification && window !== pending {
            // Sparkle lays out its nib in multiple passes before ordering front.
            pending = window
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.pending === window else { return }
                self.pending = nil
                self.place(window)
            }
        }
    }

    private func place(_ window: NSWindow) {
        guard let anchor, window !== anchor, window !== detached, window.isVisible, !window.isMiniaturized,
              window.sheetParent == nil, !window.inLiveResize, !window.frame.isEmpty else { return }
        attached = window
        let origin = Self.origin(size: window.frame.size, over: anchor.frame, visible: anchor.screen?.visibleFrame)
        if window.frame.origin != origin { window.setFrameOrigin(origin) }
    }

    static func origin(size: CGSize, over anchor: CGRect, visible: CGRect?) -> CGPoint {
        var x = (anchor.midX - size.width / 2).rounded()
        var y = (anchor.midY - size.height / 2).rounded()
        if let visible, !visible.isEmpty {
            x = max(visible.minX, min(x, visible.maxX - size.width))
            // If the window is taller than this display, keep its title bar reachable.
            y = min(visible.maxY - size.height, max(y, visible.minY))
        }
        return CGPoint(x: x, y: y)
    }
}

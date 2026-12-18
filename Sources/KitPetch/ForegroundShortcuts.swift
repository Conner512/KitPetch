import AppKit
import Combine

/// Cover AppKit's normal dispatch and the nested loop used by a tracked menu.
/// Only this application's events are inspected, before an editor or control
/// can consume a registered combination. Other keys stay in their original order.
@MainActor
final class ForegroundShortcuts {
    private weak var keys: HotKeys?
    private weak var menu: NSMenu?
    private var observations = Set<AnyCancellable>()
    private var tracking: CFRunLoopObserver?

    init(keys: HotKeys) {
        self.keys = keys
        if let token = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .systemDefined], handler: { [weak keys] event in
            keys?.consumeLocal(event) == true ? nil : event
        }) {
            AnyCancellable { NSEvent.removeMonitor(token) }.store(in: &observations)
        }
        for name in [NSMenu.didBeginTrackingNotification, NSMenu.didEndTrackingNotification] {
            NotificationCenter.default.publisher(for: name).sink { [weak self] note in
                self?.track(note.object as? NSMenu, active: name == NSMenu.didBeginTrackingNotification)
            }.store(in: &observations)
        }
    }

    func track(_ menu: NSMenu?, active: Bool) {
        if !active {
            guard let tracking else { return }
            CFRunLoopObserverInvalidate(tracking)
            self.tracking = nil
            self.menu = nil
            keys?.menuTrackingChanged(false)
            return
        }
        if self.menu == nil { self.menu = menu }
        guard tracking == nil else { return }
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeSources.rawValue, true, 0) {
            [weak self] _, _ in MainActor.assumeIsolated { self?.handleMenuKey() }
        }
        guard let observer else { return }
        tracking = observer
        keys?.menuTrackingChanged(true)
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, CFRunLoopMode(RunLoop.Mode.eventTracking.rawValue as CFString))
    }

    private func handleMenuKey() {
        // Never search past a mouse event while the pointer is tracking rows.
        guard let keys, let next = NSApp.nextEvent(matching: .any, until: nil, inMode: .eventTracking, dequeue: false),
              keys.localAction(for: next) != nil,
              let event = NSApp.nextEvent(matching: .keyDown, until: nil, inMode: .eventTracking, dequeue: true)
        else { return }
        keys.consumeLocal(event)
    }

    func dismissMenu() {
        menu?.cancelTrackingWithoutAnimation()
    }

    deinit {
        if let tracking { CFRunLoopObserverInvalidate(tracking) }
    }
}

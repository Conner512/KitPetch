import AppKit
import Combine

/// One lifetime per opening, including the slide in. As an accessory app we
/// may never become active or key, so a resign notification isn't guaranteed.
@MainActor
final class HistoryDismissal {
    private weak var owner: AppController?
    private weak var panel: NSPanel?
    private var observers = Set<AnyCancellable>()
    private weak var trackingMenu: NSMenu?

    init(owner: AppController, panel: NSPanel) {
        self.owner = owner
        self.panel = panel
        // SwiftUI menus and context menus track an NSMenu. The window level
        // alone is ambiguous: toasts and the capture palette also use .popUpMenu.
        for name in [NSMenu.didBeginTrackingNotification, NSMenu.didEndTrackingNotification] {
            NotificationCenter.default.publisher(for: name).sink { [weak self] note in
                guard let self, let menu = note.object as? NSMenu else { return }
                if name == NSMenu.didBeginTrackingNotification {
                    if self.trackingMenu == nil { self.trackingMenu = menu }
                } else if self.trackingMenu === menu { self.trackingMenu = nil }
            }.store(in: &observers)
        }
    }

    func watchClicks() {
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: { [weak self] _ in
            self?.outsideClick()
        }) {
            AnyCancellable { NSEvent.removeMonitor(global) }.store(in: &observers)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: clicks, handler: { [weak self] event in
            self?.localClick(in: event.window, at: event.locationInWindow)
            return event
        }) {
            AnyCancellable { NSEvent.removeMonitor(local) }.store(in: &observers)
        }
    }

    private var canDismiss: Bool {
        guard let owner, let panel, owner.panel === panel, owner.historyDismissal === self else { return false }
        return owner.presentationDepth == 0 && panel.attachedSheet == nil &&
            owner.quickLook?.attachedSheet == nil && NSApp.modalWindow == nil && trackingMenu == nil
    }

    private func belongsToHistory(_ window: NSWindow?) -> Bool {
        var ancestor = window
        while let current = ancestor {
            if current === panel || current === owner?.quickLook { return true }
            ancestor = current.parent ?? current.sheetParent
        }
        return false
    }

    func localClick(in window: NSWindow?, at point: NSPoint) {
        guard let owner, let panel else { return }
        if window === panel || window == nil {
            // During entry the viewport also covers empty space above the cards.
            let location = window == nil ? panel.convertPoint(fromScreen: point) : point
            if let host = owner.historyMotion.host(in: panel),
               host.bounds.intersection(host.visibleRect).contains(host.convert(location, from: nil)) { return }
        } else if belongsToHistory(window) { return }
        outsideClick()
    }

    func outsideClick() {
        guard canDismiss else { return }
        // Let AppKit dispatch the original click. A shortcut may already have
        // replaced the panel or a button may have opened a sheet by then.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.canDismiss else { return }
            self.owner?.closeHistory()
        }
    }

    func resignedKey() {
        guard canDismiss else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.canDismiss, self.panel?.isKeyWindow == false,
                  self.owner?.quickLook == nil, !self.belongsToHistory(NSApp.keyWindow) else { return }
            self.owner?.closeHistory()
        }
    }

    func deactivated() {
        if canDismiss { owner?.closeHistory() }
    }
}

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
    private var opening = false
    private weak var previousKey: NSWindow?
    private var dismissPending = false

    // App activation and the space transition may finish in either order.
    // Repair only this opening, never re-activate the app after an outside click.
    func beginFocus() {
        opening = true
        previousKey = NSApp.keyWindow
        for delay in [0.08, 0.32] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.activationFinished()
                if delay >= 0.32 { self?.opening = false }
            }
        }
    }

    func activationFinished() {
        guard opening, NSApp.isActive, let panel, panel.isVisible, panel.isOnActiveSpace,
              !dismissPending, canDismiss, owner?.quickLook == nil else { return }
        let current = NSApp.keyWindow
        if current == nil || current === previousKey || owner?.presentationSession?.hud.ink.isPassiveCanvas(current) == true {
            panel.makeKey()
        }
        if panel.isKeyWindow || NSApp.keyWindow?.canBecomeKey == true { opening = false }
    }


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
        // An event queued while the pen owned the screen can still name the
        // transparent canvas after switching to the pointer. Only treat it as
        // inside if its screen position hits the visible history content.
        let passiveCanvas = owner.presentationSession?.hud.ink.isPassiveCanvas(window) == true
        if window === panel || window == nil || passiveCanvas {
            // During entry the viewport also covers empty space above the cards.
            let location = window === panel ? point : panel.convertPoint(fromScreen: window?.convertPoint(toScreen: point) ?? point)
            if let host = owner.historyMotion.host(in: panel),
               host.bounds.intersection(host.visibleRect).contains(host.convert(location, from: nil)) {
                if !panel.isKeyWindow && panel.isVisible && canDismiss && !dismissPending && owner.quickLook == nil {
                    panel.makeKey()
                }
                return
            }
        } else if belongsToHistory(window) { return }
        outsideClick()
    }

    func outsideClick() {
        guard canDismiss else { return }
        opening = false
        dismissPending = true
        // Let AppKit dispatch the original click. A shortcut may already have
        // replaced the panel or a button may have opened a sheet by then.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.dismissPending = false
            if self.canDismiss { self.owner?.closeHistory() }
        }
    }

    func resignedKey() {
        opening = false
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

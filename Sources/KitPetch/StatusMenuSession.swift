import AppKit
import Combine

/// Only alive while the status menu is open. An accessory app may never
/// become active, so resigning active alone cannot catch an outside click.
@MainActor
final class StatusMenuSession {
    private weak var menu: NSMenu?
    private var observers = Set<AnyCancellable>()

    init(menu: NSMenu) {
        self.menu = menu
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: { [weak self] _ in
            self?.dismiss()
        }) {
            AnyCancellable { NSEvent.removeMonitor(global) }.store(in: &observers)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: clicks, handler: { [weak self] event in
            // Leave the status button and AppKit's own menu tracking alone.
            if let window = event.window, window.level < .mainMenu { self?.dismiss() }
            return event
        }) {
            AnyCancellable { NSEvent.removeMonitor(local) }.store(in: &observers)
        }
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .sink { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.processIdentifier != getpid() else { return }
                self?.dismiss()
            }.store(in: &observers)
        workspace.publisher(for: NSWorkspace.activeSpaceDidChangeNotification)
            .sink { [weak self] _ in self?.dismiss() }.store(in: &observers)
    }

    func dismiss() {
        guard let menu else { return }
        self.menu = nil
        observers.removeAll()
        menu.cancelTracking()
    }
}

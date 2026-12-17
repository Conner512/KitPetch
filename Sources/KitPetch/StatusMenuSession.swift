import AppKit
import Combine

@MainActor
enum StatusMenuLayout {
    static func apply(to menu: NSMenu, availableHeight: CGFloat, fullMenu: Bool) {
        let commands = menu.items.filter { !$0.isSeparatorItem }
        guard !commands.isEmpty else { return }
        // Budget for the menu edges, separators and unavailable shortcut notes.
        var reserved = 16 + 12 * CGFloat(menu.numberOfItems - commands.count)
        if #available(macOS 14.4, *) {
            reserved += 16 * CGFloat(commands.filter { $0.subtitle != nil }.count)
        }
        let rowBudget = floor((availableHeight - reserved) / CGFloat(commands.count))
        // AppKit adds six points around the image. Tighten that column's
        // vertical padding on short displays while keeping the type readable.
        let tile = NSSize(width: 20, height: min(24, max(18, rowBudget - 6)))
        menu.minimumWidth = fullMenu ? 280 : 216
        menu.font = .systemFont(ofSize: 14, weight: .regular)
        for item in commands {
            guard let glyph = item.image?.withSymbolConfiguration(.init(pointSize: 16, weight: .regular)) else { continue }
            // AppKit scales unwrapped symbols down to the menu's default icon
            // size. A template tile keeps consistent row height, tint, keyboard
            // navigation and native highlighting without custom menu views.
            let image = NSImage(size: tile, flipped: false) { rect in
                let scale = min(1, rect.width / glyph.size.width, min(rect.width, rect.height) / glyph.size.height)
                let size = CGSize(width: glyph.size.width * scale, height: glyph.size.height * scale)
                glyph.draw(in: CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2,
                                      width: size.width, height: size.height))
                return true
            }
            image.isTemplate = true
            item.image = image
        }
    }
}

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

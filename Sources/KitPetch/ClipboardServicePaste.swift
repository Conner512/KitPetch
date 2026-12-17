import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// A single use destination. The identity check covers the focused *control*,
/// not just the process. Tests substitute a destination that cannot emit keys.
@MainActor
protocol ClipboardPasteTarget {
    var name: String? { get }
    var hasConfirmedFocus: Bool { get }
    func restore() -> Bool
    func sendIfFocused(unchanged: () -> Bool) -> Bool
}

extension ClipboardPasteTarget { var hasConfirmedFocus: Bool { false } }

@MainActor
final class SystemPasteTarget: ClipboardPasteTarget {
    private let app: NSRunningApplication
    private let initial: Focus?
    private var observer: NSObjectProtocol?
    private var interrupted = false
    var name: String? { app.localizedName }
    var hasConfirmedFocus: Bool { initial != nil && !interrupted && !app.isTerminated }

    init?() {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != getpid(), !app.isTerminated else { return nil }
        self.app = app
        initial = Focus.capture(app)
        // Switching to a third application invalidates this panel's target,
        // even if the user switches back before selecting an item.
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                let active = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                if active?.processIdentifier != getpid() && active?.processIdentifier != self.app.processIdentifier {
                    self.interrupted = true
                }
            }
        }
    }

    deinit {
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }

    func restore() -> Bool {
        guard !interrupted, !app.isTerminated, let front = NSWorkspace.shared.frontmostApplication else { return false }
        if front.processIdentifier == app.processIdentifier { return true }
        guard front.processIdentifier == getpid() else { return false }
        NSApp.yieldActivation(to: app)
        return app.activate(options: [])
    }

    func sendIfFocused(unchanged: () -> Bool) -> Bool {
        guard !interrupted, let initial, let current = Focus.capture(app),
              CFEqual(initial.window, current.window), CFEqual(initial.field, current.field),
              let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false),
              !app.isTerminated, app.isActive,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
              unchanged() else { return false }
        down.flags = .maskCommand
        up.flags = .maskCommand
        // Never post globally or retry: posting is asynchronous and a target
        // rejecting the paste is indistinguishable from one consuming it.
        down.postToPid(app.processIdentifier)
        up.postToPid(app.processIdentifier)
        return true
    }

    private struct Focus {
        let window: AXUIElement
        let field: AXUIElement

        @MainActor
        static func capture(_ app: NSRunningApplication) -> Focus? {
            guard AXIsProcessTrusted(), CGPreflightPostEventAccess(), app.isActive, !app.isTerminated else { return nil }
            let pid = app.processIdentifier
            let application = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(application, 0.12)
            guard let window = child(application, kAXFocusedWindowAttribute, pid: pid),
                  let field = child(application, kAXFocusedUIElementAttribute, pid: pid),
                  let role = attribute(field, kAXRoleAttribute) as? String,
                  [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole].contains(role),
                  attribute(field, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
                  attribute(field, kAXFocusedAttribute) as? Bool == true,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
            return Focus(window: window, field: field)
        }

        private static func child(_ parent: AXUIElement, _ key: String, pid: pid_t) -> AXUIElement? {
            guard let value = attribute(parent, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            let child = value as! AXUIElement
            AXUIElementSetMessagingTimeout(child, 0.12)
            var owner: pid_t = 0
            guard AXUIElementGetPid(child, &owner) == .success, owner == pid else { return nil }
            return child
        }

        private static func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
            var result: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success else { return nil }
            return result
        }
    }
}

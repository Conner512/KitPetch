import AppKit
import ApplicationServices

/// Positive evidence for a candidate at the selected Quartz point. Public AX
/// does not expose a WindowServer ID, so the caller must still verify that ID.
struct ScrollAXWindow {
    let pid: pid_t
    let bounds: CGRect

    func matches(_ window: ScrollWindow) -> Bool {
        let other = window.bounds
        guard pid > 0, window.pid == pid, window.id != kCGNullWindowID,
              Self.valid(bounds), Self.valid(other) else { return false }
        // AX and WindowServer may round fractional display points differently.
        return abs(bounds.minX - other.minX) <= 1 && abs(bounds.minY - other.minY) <= 1 &&
            abs(bounds.width - other.width) <= 1 && abs(bounds.height - other.height) <= 1
    }

    private static func valid(_ rect: CGRect) -> Bool {
        rect.origin.x.isFinite && rect.origin.y.isFinite && !rect.isInfinite &&
        rect.size.width.isFinite && rect.size.height.isFinite &&
        rect.size.width > 0 && rect.size.height > 0
    }

    static func accepts(hitRole: String, hitSubrole: String?, windowRole: String,
                        windowSubrole: String?) -> Bool {
        guard windowRole == kAXWindowRole,
              windowSubrole == kAXStandardWindowSubrole || windowSubrole == kAXFloatingWindowSubrole
        else { return false }
        // Transient surfaces can report the window underneath them as AXWindow.
        for role in [hitRole, hitSubrole].compactMap({ $0 }) {
            if role.hasPrefix("AXMenu") || role.hasPrefix("AXDesktop") || role.hasPrefix("AXDock") {
                return false
            }
            switch role {
            case "", kAXApplicationRole, kAXSystemWideRole, kAXSheetRole, kAXDrawerRole,
                 kAXPopoverRole, kAXHelpTagRole, "AXToolTip", "AXTooltip", kAXSystemDialogSubrole,
                 kAXSystemFloatingWindowSubrole, kAXSecureTextFieldSubrole, kAXPopUpButtonRole:
                return false
            default: break
            }
        }
        return true
    }

    /// Pure hit test. Never request access or read titles, labels, or content.
    @MainActor static func hit(at point: CGPoint) -> ScrollAXWindow? {
        let x = Float(point.x), y = Float(point.y)
        guard x.isFinite, y.isFinite, AXIsProcessTrusted() else { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.08
        let system = AXUIElementCreateSystemWide()
        var hit: AXUIElement?
        // The system-wide object's timeout applies process-wide. Restore the
        // default immediately after the single synchronous hit test.
        do {
            guard AXUIElementSetMessagingTimeout(system, 0.08) == .success else { return nil }
            defer { AXUIElementSetMessagingTimeout(system, 0) }
            guard AXUIElementCopyElementAtPosition(system, x, y, &hit) == .success else { return nil }
        }
        func attributes(_ element: AXUIElement, _ names: [String]) -> [AnyObject]? {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0, AXUIElementSetMessagingTimeout(element, Float(remaining)) == .success
            else { return nil }
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &values) == .success,
                  let result = values as? [AnyObject], result.count == names.count else { return nil }
            return result
        }
        var pid: pid_t = 0
        guard let hit, AXUIElementGetPid(hit, &pid) == .success, pid > 0, pid != getpid(),
              let attrs = attributes(hit, [kAXRoleAttribute, kAXSubroleAttribute, kAXWindowAttribute,
                                           kAXTopLevelUIElementAttribute]),
              let role = attrs[0] as? String else { return nil }
        let window: AXUIElement
        if role == kAXWindowRole {
            window = hit
        } else {
            guard CFGetTypeID(attrs[2]) == AXUIElementGetTypeID() else { return nil }
            window = attrs[2] as! AXUIElement
            // A child of a sheet or drawer can name its owner's AXWindow.
            if CFGetTypeID(attrs[3]) == AXUIElementGetTypeID(), !CFEqual(attrs[3], window) { return nil }
        }
        var owner: pid_t = 0
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXUIElementGetPid(window, &owner) == .success, owner == pid,
              let data = attributes(window, [kAXRoleAttribute, kAXSubroleAttribute,
                                             kAXPositionAttribute, kAXSizeAttribute]),
              let windowRole = data[0] as? String,
              accepts(hitRole: role, hitSubrole: attrs[1] as? String, windowRole: windowRole,
                      windowSubrole: data[1] as? String),
              CFGetTypeID(data[2]) == AXValueGetTypeID(), CFGetTypeID(data[3]) == AXValueGetTypeID(),
              AXValueGetValue(data[2] as! AXValue, .cgPoint, &origin),
              AXValueGetValue(data[3] as! AXValue, .cgSize, &size) else { return nil }
        let bounds = CGRect(origin: origin, size: size)
        guard valid(bounds), bounds.contains(point) else { return nil }
        return ScrollAXWindow(pid: pid, bounds: bounds)
    }
}

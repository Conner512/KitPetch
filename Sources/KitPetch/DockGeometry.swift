import AppKit
import ApplicationServices

/// Quartz and accessibility report points from the top of the primary display.
/// AppKit reports points from its bottom, even on an external display.
enum DockGeometry {
    @MainActor static func panelFrame(on screen: NSScreen, height: CGFloat) -> CGRect {
        let frame = screen.frame, visible = screen.visibleFrame
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? frame.maxY
        var dock: CGRect?
        if let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock")
            .first(where: { !$0.isTerminated })?.processIdentifier {
            dock = bottomDock(windows(pid: pid), on: frame, visible: visible, primaryTop: primaryTop)
            // Some macOS releases expose only a full-display tracking surface.
            // Query geometry only, never item names, and never ask for permission.
            if dock == nil && AXIsProcessTrusted() {
                dock = accessibleDock(pid: pid, frame: frame, visible: visible, primaryTop: primaryTop)
            }
        }
        return panelFrame(visible: visible, dock: dock, height: height)
    }

    static func panelFrame(visible: CGRect, dock: CGRect?, height: CGFloat) -> CGRect {
        let gap = min(10, max(0, (visible.height - height) / 2))
        let fallback = min(1080, max(560, (visible.width * 0.72).rounded()), max(0, visible.width - 24))
        let width = min(visible.width, max(220, dock?.width ?? fallback))
        let x = (dock?.midX ?? visible.midX) - width / 2
        let h = min(visible.height, height)
        // An auto-hidden Dock can be on screen without reserving any space.
        let edge = max(visible.minY, dock?.maxY ?? visible.minY)
        return CGRect(x: min(visible.maxX - width, max(visible.minX, x)),
                      y: min(visible.maxY - h, edge + gap), width: width, height: h)
    }

    private static func windows(pid: pid_t) -> [CGRect] {
        guard let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        let level = CGWindowLevelForKey(.dockWindow)
        return list.compactMap { row in
            guard (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (row[kCGWindowLayer as String] as? NSNumber)?.int32Value == level,
                  (row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue != 0,
                  let bounds = row[kCGWindowBounds as String] as? NSDictionary
            else { return nil }
            return CGRect(dictionaryRepresentation: bounds as CFDictionary)
        }
    }

    /// Exclude wallpaper, full-screen tracking windows, side docks, labels,
    /// and windows on other displays. Prefer the bar closest to the reserved inset.
    static func bottomDock(_ quartzRects: [CGRect], on screen: CGRect, visible: CGRect,
                           primaryTop: CGFloat) -> CGRect? {
        let inset = max(0, visible.minY - screen.minY)
        let candidates = quartzRects.compactMap { raw -> CGRect? in
            let rect = CGRect(x: raw.minX, y: primaryTop - raw.maxY, width: raw.width, height: raw.height)
            guard rect.width >= 100, rect.width > rect.height * 1.5,
                  rect.height >= 16, rect.height <= min(192, screen.height * 0.4),
                  rect.width < screen.width, rect.minX >= screen.minX - 1, rect.maxX <= screen.maxX + 1,
                  abs(rect.minY - screen.minY) <= 18, rect.maxY >= screen.minY + 16,
                  inset < 16 || abs(rect.maxY - visible.minY) <= max(24, inset * 0.6)
            else { return nil }
            return rect
        }
        return candidates.min { a, b in
            func score(_ rect: CGRect) -> CGFloat {
                abs(rect.midX - screen.midX) + (inset < 16 ? 0 : abs(rect.maxY - visible.minY))
            }
            return score(a) < score(b)
        }
    }

    private static func accessibleDock(pid: pid_t, frame: CGRect, visible: CGRect,
                                       primaryTop: CGFloat) -> CGRect? {
        // Bound IPC on the hotkey path. An unresponsive Dock should not stall paste.
        let deadline = ProcessInfo.processInfo.systemUptime + 0.045
        func attributes(_ element: AXUIElement, _ names: [String]) -> [AnyObject]? {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return nil }
            AXUIElementSetMessagingTimeout(element, Float(remaining))
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &values) == .success,
                  let result = values as? [AnyObject], result.count == names.count else { return nil }
            return result
        }
        func rectangle(_ attrs: [AnyObject]) -> CGRect? {
            guard CFGetTypeID(attrs[0]) == AXValueGetTypeID(),
                  CFGetTypeID(attrs[1]) == AXValueGetTypeID() else { return nil }
            var origin = CGPoint.zero, size = CGSize.zero
            guard AXValueGetValue(attrs[0] as! AXValue, .cgPoint, &origin),
                  AXValueGetValue(attrs[1] as! AXValue, .cgSize, &size) else { return nil }
            return CGRect(origin: origin, size: size)
        }
        let app = AXUIElementCreateApplication(pid)
        let geometry = [kAXPositionAttribute, kAXSizeAttribute]
        guard let groups = attributes(app, [kAXChildrenAttribute])?.first as? [AXUIElement] else { return nil }
        for group in groups {
            guard let attrs = attributes(group, geometry + [kAXRoleAttribute, kAXChildrenAttribute]),
                  attrs[2] as? String == kAXListRole else { continue }
            if let bounds = rectangle(attrs),
               let dock = bottomDock([bounds], on: frame, visible: visible, primaryTop: primaryTop) { return dock }
            // Older Dock versions can report a screen-sized list. Its two end
            // items still delimit the row; estimate the outer rim from the inset.
            guard let items = attrs[3] as? [AXUIElement], let first = items.first, let last = items.last,
                  let left = attributes(first, geometry).flatMap(rectangle),
                  let right = attributes(last, geometry).flatMap(rectangle),
                  !left.isEmpty, !right.isEmpty, abs(left.midY - right.midY) < 16 else { continue }
            let row = left.union(right)
            let rim = max(0, min(12, (visible.minY - frame.minY - row.height) / 2))
            if let dock = bottomDock([row.insetBy(dx: -rim, dy: -rim)],
                                     on: frame, visible: visible, primaryTop: primaryTop) { return dock }
        }
        return nil
    }
}

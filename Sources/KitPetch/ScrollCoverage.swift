import ApplicationServices
import Foundation

/// The capture remains the user's selection. This is an advisory only:
/// neither the viewport probe nor a warning may widen the sampled area.
enum ScrollCoverage: String, CaseIterable {
    case bottom = "scrollCropBottom"
    case top = "scrollCropTop"
    case both = "scrollCropVertical"
    case sides = "scrollCropSides"

    init?(selection: CGRect, viewport: CGRect) {
        guard selection.size.width > 0, selection.size.height > 0,
              viewport.size.width > 0, viewport.size.height > 0, !selection.isInfinite, !viewport.isInfinite,
              viewport.contains(CGPoint(x: selection.midX, y: selection.midY)) else { return nil }
        // AX and WindowServer report global top-left points, including on
        // displays to the left of or above the main screen. Ignore borders
        // and intentional omission of a standard vertical scrollbar.
        let top = selection.minY - viewport.minY > 2
        let bottom = viewport.maxY - selection.maxY > 2
        if top && bottom { self = .both }
        else if bottom { self = .bottom }
        else if top { self = .top }
        else if selection.minX - viewport.minX > 16 || viewport.maxX - selection.maxX > 16 { self = .sides }
        else { return nil }
    }

    func hint(_ plan: ScrollProgress, elapsed: TimeInterval) -> String {
        guard elapsed < 4, !plan.blocked, !plan.unmatched,
              plan.hint == "正在自动滚动" || plan.hint == "请缓慢向下滚动" else { return plan.hint }
        return rawValue
    }
}

extension ScrollAXWindow {
    // A browser can expose the whole AXWebArea document, extending far
    // beyond its window. Never interpret that rectangle as the viewport.
    // Prefer the innermost scroll area, clipping to enclosing scroll areas.
    static func isContainer(role: String, frame: CGRect, window: CGRect, verticalBar: Bool) -> Bool {
        if role == "AXWebArea" { return window.insetBy(dx: -1, dy: -1).contains(frame) }
        return role == kAXScrollAreaRole || verticalBar
    }

    static func visibleArea(at point: CGPoint, window: CGRect, containers: [CGRect]) -> CGRect? {
        guard !containers.isEmpty, window.contains(point) else { return nil }
        var visible = window
        for rect in containers {
            guard rect.width.isFinite, rect.height.isFinite, rect.size.width >= 16, rect.size.height >= 16,
                  !rect.isInfinite, rect.contains(point) else { return nil }
            visible = visible.intersection(rect)
        }
        return visible.width >= 16 && visible.height >= 16 ? visible : nil
    }

    /// One bounded, read-only probe on the generic executor. No system-wide
    /// timeout changes, permission prompts or reads of names/text/values.
    static func visibleArea(at point: CGPoint, in target: ScrollWindow) async -> CGRect? {
        guard target.isContentWindow, target.pid != getpid(), target.bounds.contains(point),
              AXIsProcessTrusted(), !Task.isCancelled else { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.12
        let app = AXUIElementCreateApplication(target.pid)
        var hit: AXUIElement?
        guard AXUIElementSetMessagingTimeout(app, 0.05) == .success,
              AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success,
              var node = hit else { return nil }

        func read(_ node: AXUIElement, _ names: [String]) -> [AnyObject]? {
            var pid: pid_t = 0
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            var values: CFArray?
            guard !Task.isCancelled, remaining > 0,
                  AXUIElementSetMessagingTimeout(node, Float(remaining)) == .success,
                  AXUIElementGetPid(node, &pid) == .success, pid == target.pid,
                  AXUIElementCopyMultipleAttributeValues(node, names as CFArray, [], &values) == .success,
                  let array = values as? [AnyObject], array.count == names.count else { return nil }
            return array
        }
        func frame(_ values: [AnyObject]) -> CGRect? {
            var origin = CGPoint.zero, size = CGSize.zero
            guard CFGetTypeID(values[0]) == AXValueGetTypeID(), CFGetTypeID(values[1]) == AXValueGetTypeID(),
                  AXValueGetValue(values[0] as! AXValue, .cgPoint, &origin),
                  AXValueGetValue(values[1] as! AXValue, .cgSize, &size) else { return nil }
            return CGRect(origin: origin, size: size)
        }
        var areas: [CGRect] = []
        let fields = [kAXPositionAttribute, kAXSizeAttribute, kAXRoleAttribute, kAXSubroleAttribute,
                      kAXParentAttribute, kAXVerticalScrollBarAttribute]
        for _ in 0..<24 {
            guard let data = read(node, fields), let role = data[2] as? String else { return nil }
            if role == kAXWindowRole {
                guard let bounds = frame(data), ScrollAXWindow(pid: target.pid, bounds: bounds).matches(target),
                      accepts(hitRole: role, hitSubrole: nil, windowRole: role, windowSubrole: data[3] as? String)
                else { return nil }
                return visibleArea(at: point, window: target.bounds, containers: areas)
            }
            guard accepts(hitRole: role, hitSubrole: data[3] as? String,
                          windowRole: kAXWindowRole, windowSubrole: kAXStandardWindowSubrole) else { return nil }
            let bar = CFGetTypeID(data[5]) == AXUIElementGetTypeID()
            if role == kAXScrollAreaRole || role == "AXWebArea" || bar {
                guard let rect = frame(data) else { return nil }
                if isContainer(role: role, frame: rect, window: target.bounds, verticalBar: bar) { areas.append(rect) }
            }
            guard CFGetTypeID(data[4]) == AXUIElementGetTypeID() else { return nil }
            node = data[4] as! AXUIElement
        }
        return nil
    }
}

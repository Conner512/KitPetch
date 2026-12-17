import AppKit
import ApplicationServices

/// Quartz routes a wheel event to the view under the real cursor.
/// Move it only once, on an explicit automatic start or retry. A later
/// movement belongs to the user. Never pull it back, click or simulate keys.
struct ScrollPointer {
    private var parked: CGPoint?
    private var previous: CGPoint?

    static func near(_ a: CGPoint, _ b: CGPoint) -> Bool {
        abs(a.x - b.x) <= 2 && abs(a.y - b.y) <= 2
    }

    mutating func place(at point: CGPoint, from current: CGPoint,
                        warp: (CGPoint) -> Bool) -> Bool {
        guard parked == nil else { return false }
        if Self.near(point, current) { return true }
        guard warp(point) else { return false }
        previous = current
        parked = point
        return true
    }

    mutating func release(at current: CGPoint?, warp: (CGPoint) -> Bool) {
        defer { previous = nil; parked = nil }
        guard let current, let parked, let previous, Self.near(current, parked) else { return }
        _ = warp(previous)
    }
}

/// Pixel wheel events use points. The measured displacement in the stitched
/// image uses backing pixels, and apps can apply their own acceleration.
struct ScrollPace {
    private let maximum: Int32
    private let height: Int
    private(set) var pixelLimit: Int32

    init(viewport: ScrollViewport) {
        maximum = abs(viewport.wheelDelta)
        height = Int(viewport.pixels.height)
        // The first wheel event is also the gain probe. An application
        // amplifying it sevenfold should still leave over half a view.
        pixelLimit = max(1, maximum / 3)
    }

    // Start conservatively and grow only on confirmed joins. A large jump
    // or a join that needed an intermediate frame slows the very next input.
    mutating func observe(distance: Int, shortStep: Bool, bridged: Bool) {
        guard distance > 0 else { return }
        let input = min(pixelLimit, shortStep ? maximum / 2 : maximum)
        if distance * 4 > height || bridged {
            let target = Int(input) * height / (6 * distance)
            pixelLimit = max(1, min(input / 2, Int32(target)))
        } else if !shortStep && distance * 6 < height {
            pixelLimit = min(maximum, input + max(1, input / 3))
        }
    }
}

enum ScrollDriver: CaseIterable {
    case pixels, lines, verticalBar

    func delta(for viewport: ScrollViewport, shortStep: Bool = false, pixelLimit: Int32 = .max) -> Int32 {
        switch self {
        case .pixels:
            return max(-max(1, pixelLimit), shortStep ? viewport.wheelDelta / 2 : viewport.wheelDelta)
        // Some controls only consume discrete notches. Start with small
        // steps so an application-specific line height cannot skip a page.
        case .lines: return shortStep ? -1 : -max(1, min(4, Int32(viewport.source.height / 100)))
        case .verticalBar: return 0
        }
    }

    // Standard controls expose the scroll range as a fraction of the document.
    // Use a conservative step, and cap it at the actual end of the document.
    static func nextPosition(current: Double, min lower: Double, max upper: Double,
                             shortStep: Bool = false) -> Double? {
        guard lower.isFinite, upper.isFinite, current.isFinite, lower < upper,
              current >= lower, current < upper, (upper - lower).isFinite else { return nil }
        let next = min(upper, current + (upper - lower) / (shortStep ? 200 : 100))
        return next > current ? next : nil
    }

    @MainActor
    func wheelEvent(for viewport: ScrollViewport, shortStep: Bool = false, pixelLimit: Int32 = .max) -> CGEvent? {
        guard self != .verticalBar else { return nil }
        // A nil source is supported by Core Graphics and may be the only
        // option in a restricted session. The permission guard still applies.
        let source = CGEventSource(stateID: .privateState)
        source?.localEventsSuppressionInterval = 0
        let distance = delta(for: viewport, shortStep: shortStep, pixelLimit: pixelLimit)
        guard let event = CGEvent(scrollWheelEvent2Source: source, units: self == .pixels ? .pixel : .line,
                                  wheelCount: 1, wheel1: distance, wheel2: 0, wheel3: 0)
        else { return nil }
        event.flags = []
        event.location = viewport.center
        if self == .pixels {
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(distance))
        }
        return event
    }

    @MainActor
    func send(_ viewport: ScrollViewport, to target: ScrollWindow, shortStep: Bool = false, pixelLimit: Int32 = .max,
              post: (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) },
              verified: () -> Bool) -> Bool {
        guard target.isContentWindow, target.pid != getpid(), target.bounds.contains(viewport.center),
              verified() else { return false }
        if self == .verticalBar {
            guard let bar = ScrollBarTarget.find(at: viewport.center, in: target), verified() else { return false }
            return ScrollBarTarget.advance(bar, shortStep: shortStep, verified: verified)
        }
        // Use standard system routing, not per-process delivery with forged
        // window hints. Recheck the cursor and the host window before every step.
        guard let event = wheelEvent(for: viewport, shortStep: shortStep, pixelLimit: pixelLimit),
              verified() else { return false }
        post(event)
        return true
    }
}

/// For an application that ignores both wheel variants, use only its vertical
/// scrollbar at the selected point. Never issue AXIncrement to the hit control.
private enum ScrollBarTarget {
    static func find(at center: CGPoint, in target: ScrollWindow) -> AXUIElement? {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(target.pid)
        let deadline = ProcessInfo.processInfo.systemUptime + 0.15
        AXUIElementSetMessagingTimeout(app, 0.05)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(center.x), Float(center.y), &hit) == .success,
              var node = hit, owned(node, by: target.pid),
              let window = child(node, kAXWindowAttribute, target.pid),
              hasBounds(window, target.bounds) else { return nil }
        // Stop at the first scroll container or the window. Never climb to
        // an outer document after finding a nested vertical scroll area.
        for _ in 0..<18 {
            guard ProcessInfo.processInfo.systemUptime < deadline, !CFEqual(node, window) else { return nil }
            if let bar = child(node, kAXVerticalScrollBarAttribute, target.pid) {
                guard attribute(bar, kAXRoleAttribute) as? String == kAXScrollBarRole,
                      let owner = child(bar, kAXWindowAttribute, target.pid), CFEqual(owner, window)
                else { return nil }
                return bar
            }
            guard let parent = child(node, kAXParentAttribute, target.pid) else { return nil }
            node = parent
        }
        return nil
    }

    static func advance(_ bar: AXUIElement, shortStep: Bool, verified: () -> Bool) -> Bool {
        // Only ever adjust a vertical AXScrollBar belonging to the matched
        // window. Some scrollbars expose a writable value but no AXIncrement.
        var writable = DarwinBoolean(false)
        if AXUIElementIsAttributeSettable(bar, kAXValueAttribute as CFString, &writable) == .success, writable.boolValue,
           let low = (attribute(bar, kAXMinValueAttribute) as? NSNumber)?.doubleValue,
           let high = (attribute(bar, kAXMaxValueAttribute) as? NSNumber)?.doubleValue,
           let value = (attribute(bar, kAXValueAttribute) as? NSNumber)?.doubleValue,
           let next = ScrollDriver.nextPosition(current: value, min: low, max: high, shortStep: shortStep) {
            guard verified() else { return false }
            return AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: next)) == .success
        }
        guard verified() else { return false }
        return AXUIElementPerformAction(bar, kAXIncrementAction as CFString) == .success
    }

    private static func owned(_ element: AXUIElement, by pid: pid_t) -> Bool {
        var owner: pid_t = 0
        AXUIElementSetMessagingTimeout(element, 0.05)
        return AXUIElementGetPid(element, &owner) == .success && owner == pid
    }

    private static func attribute(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(node, key as CFString, &value) == .success ? value : nil
    }

    private static func child(_ node: AXUIElement, _ key: String, _ pid: pid_t) -> AXUIElement? {
        guard let result = attribute(node, key), CFGetTypeID(result) == AXUIElementGetTypeID() else { return nil }
        let element = result as! AXUIElement
        return owned(element, by: pid) ? element : nil
    }

    private static func hasBounds(_ node: AXUIElement, _ expected: CGRect) -> Bool {
        var origin = CGPoint.zero, size = CGSize.zero
        guard let p = attribute(node, kAXPositionAttribute), CFGetTypeID(p) == AXValueGetTypeID(),
              let s = attribute(node, kAXSizeAttribute), CFGetTypeID(s) == AXValueGetTypeID(),
              AXValueGetValue(p as! AXValue, .cgPoint, &origin),
              AXValueGetValue(s as! AXValue, .cgSize, &size) else { return false }
        return abs(origin.x - expected.minX) <= 1 && abs(origin.y - expected.minY) <= 1 &&
            abs(size.width - expected.width) <= 1 && abs(size.height - expected.height) <= 1
    }
}

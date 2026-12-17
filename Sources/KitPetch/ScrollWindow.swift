import AppKit

/// A window rectangle is not necessarily a mouse target. In particular, the
/// frontmost rectangle can be a click-through tracking or decoration window.
struct ScrollWindow: Equatable {
    enum Owner { case regular, accessory, system }
    private enum Evidence { case unresolved, hit, accessibility }

    let id: CGWindowID
    let pid: pid_t
    let layer: Int
    let bounds: CGRect
    private var evidence = Evidence.unresolved

    init(id: CGWindowID, pid: pid_t, layer: Int, bounds: CGRect) {
        self.id = id
        self.pid = pid
        self.layer = layer
        self.bounds = bounds
    }

    /// Focus changes can reorder or re-level a window without changing the
    /// captured document. A different window, process or frame is never a match.
    func sameTarget(as other: Self?) -> Bool {
        guard let other else { return false }
        return id == other.id && pid == other.pid && bounds == other.bounds
    }

    var isContentWindow: Bool {
        guard id != 0, pid > 0, !bounds.isEmpty, layer >= 0,
              layer < NSWindow.Level.popUpMenu.rawValue else { return false }
        switch evidence {
        case .unresolved: return false
        case .accessibility: return true
        case .hit: return layer < Int(CGWindowLevelForKey(.dockWindow))
        }
    }

    func canScroll(frontPID: pid_t?, visible: Self?, permitted: Bool) -> Bool {
        permitted && isContentWindow && frontPID == pid && sameTarget(as: visible) && visible?.isContentWindow == true
    }

    private static func parse(_ row: [String: Any], at point: CGPoint) -> Self? {
        guard let id = CaptureWindowID.fromInfo(row),
              let rawPID = row[kCGWindowOwnerPID as String] as? NSNumber,
              let pid = pid_t(exactly: rawPID), pid > 0,
              let rawLayer = row[kCGWindowLayer as String] as? NSNumber,
              let layer = Int(exactly: rawLayer),
              (row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue != 0,
              let dict = row[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: dict as CFDictionary),
              frame.width.isFinite, frame.height.isFinite, frame.contains(point) else { return nil }
        return Self(id: id, pid: pid, layer: layer, bounds: frame)
    }

    /// Geometric candidate for manual capture when native hit testing is
    /// unavailable. No search through a malformed or interactive window.
    static func front(at point: CGPoint, in windows: [[String: Any]], ownPID: pid_t,
                      transparentControls: Set<CGWindowID>) -> Self? {
        for row in windows {
            guard (row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue != 0,
                  let dict = row[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict as CFDictionary),
                  rect.contains(point) else { continue }
            guard let window = parse(row, at: point) else { return nil }
            if window.pid != ownPID { return window }
            if !transparentControls.contains(window.id) { return nil }
        }
        return nil
    }

    /// AppKit reports the actual hit in bottom-left screen points. Match
    /// that exact ID in the Quartz snapshot (top-left points). Do not just
    /// find the next normal layer behind an interactive or unknown window.
    static func resolve(at point: CGPoint, primaryTop: CGFloat, in windows: [[String: Any]],
                        ownPID: pid_t, transparentControls: Set<CGWindowID>,
                        hit: (CGPoint, Int) -> Int, owner: (pid_t) -> Owner,
                        accessibility: () -> ScrollAXWindow?) -> Self? {
        let location = CGPoint(x: point.x, y: primaryTop - point.y)
        guard location.x.isFinite, location.y.isFinite else { return nil }
        var below = 0
        var skipped = Set<CGWindowID>()
        while true {
            let number = hit(location, below)
            if number == 0 {
                // If the system cannot give an ID, a matching accessibility
                // window may confirm the front rectangle. Otherwise only allow
                // manual capture. Never infer an app from the foreground PID.
                guard var candidate = front(at: point, in: windows, ownPID: ownPID,
                                            transparentControls: transparentControls) else { return nil }
                if owner(candidate.pid) != .system && accessibility()?.matches(candidate) == true {
                    candidate.evidence = .accessibility
                }
                return candidate
            }
            guard let id = CaptureWindowID.checked(number),
                  let row = windows.first(where: { CaptureWindowID.fromInfo($0) == id }),
                  var target = parse(row, at: point) else { return nil }
            if target.pid == ownPID {
                guard transparentControls.contains(id), skipped.insert(id).inserted else { return nil }
                below = number
                continue
            }
            let kind = owner(target.pid)
            guard kind != .system, target.layer >= 0, target.layer < NSWindow.Level.popUpMenu.rawValue else {
                return target
            }
            if target.layer < Int(CGWindowLevelForKey(.dockWindow)) &&
                (kind == .regular || target.layer <= NSWindow.Level.floating.rawValue) {
                target.evidence = .hit
            } else if accessibility()?.matches(target) == true {
                // A raised document can share a window level with system UI.
                // Only accept it with independent, positive window evidence.
                target.evidence = .accessibility
            }
            return target
        }
    }

    @MainActor
    static func owner(of pid: pid_t) -> Owner {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return .system }
        switch app.bundleIdentifier {
        case "com.apple.dock", "com.apple.WindowManager", "com.apple.systemuiserver",
             "com.apple.controlcenter", "com.apple.notificationcenterui", "com.apple.loginwindow":
            return .system
        default: break
        }
        switch app.activationPolicy {
        case .regular: return .regular
        case .accessory: return .accessory
        default: return .system
        }
    }
}

/// No frames exist yet. Each explicit retry or change to manual resolves
/// the selected point again. Once started, the capture loop owns a fixed
/// target and cannot drift onto another document.
@MainActor
enum ScrollStart {
    static func choose(automatic: Bool, lookup: () -> ScrollWindow?,
                       prepare: (ScrollWindow) async -> String?,
                       recover: (String) async -> CaptureProgress.Recovery?) async
        -> (target: ScrollWindow, automatic: Bool)? {
        var useAutomatic = automatic
        while !Task.isCancelled {
            let reason: String
            if let target = lookup() {
                if !useAutomatic { return (target, false) }
                if !target.isContentWindow {
                    reason = "选区中心未识别到可操作窗口"
                } else if let problem = await prepare(target) {
                    reason = problem
                } else {
                    return Task.isCancelled ? nil : (target, true)
                }
            } else {
                guard useAutomatic else { return nil }
                reason = "请将正文放在选区中央"
            }
            guard !Task.isCancelled, let choice = await recover(reason) else { return nil }
            useAutomatic = choice == .retry
        }
        return nil
    }
}

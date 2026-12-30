import AppKit
import ScreenCaptureKit

/// Desktop icon surfaces belong to Finder. Never exclude a whole Finder
/// process, which would remove ordinary document windows and expose apps
/// underneath. Desktop wallpaper and Dock surfaces have separate owners.
struct DesktopIconMask {
    let display: CGRect
    let excluded: Set<CGWindowID>

    static func isIcon(layer: Int, finder: Bool) -> Bool {
        layer == Int(CGWindowLevelForKey(.desktopIconWindow)) || (finder && layer < 0)
    }

    // Cross-check ScreenCaptureKit's list against WindowServer before
    // the first frame and at handoff. Missing metadata and a replaced
    // Finder desktop must not silently produce an unfiltered image.
    func validate(rows: [[String: Any]]?, finder: Set<pid_t>) throws {
        guard let rows, !rows.isEmpty, !display.isEmpty else { throw CaptureVisibility.Failure.desktop }
        for row in rows {
            guard let rawLevel = row[kCGWindowLayer as String] as? NSNumber,
                  let layer = Int(exactly: rawLevel) else { throw CaptureVisibility.Failure.desktop }
            guard layer < 0 else { continue }
            guard let rawPID = row[kCGWindowOwnerPID as String] as? NSNumber,
                  let owner = pid_t(exactly: rawPID) else { throw CaptureVisibility.Failure.desktop }
            guard Self.isIcon(layer: layer, finder: finder.contains(owner)),
                  (row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue != 0 else { continue }
            guard let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else {
                throw CaptureVisibility.Failure.desktop
            }
            if frame.intersection(display).isEmpty { continue }
            guard let id = CaptureWindowID.fromInfo(row), excluded.contains(id) else {
                throw CaptureVisibility.Failure.desktop
            }
        }
    }

    @MainActor func validate() throws {
        let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder")
        let rows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
        try validate(rows: rows as? [[String: Any]], finder: Set(finder.map(\.processIdentifier)))
    }
}

/// Excluding an application reverses the meaning of its window exceptions.
/// Do not accidentally add a preview back when the app is already excluded.
struct CaptureWindowExceptions {
    let previews: Set<CGWindowID>
    let desktop: DesktopIconMask?
    let keptAppWindows: Set<CGWindowID>?

    func contains(_ id: CGWindowID, ownWindow: Bool) -> Bool {
        if previews.contains(id) { return keptAppWindows == nil }
        if ownWindow, let keptAppWindows { return keptAppWindows.contains(id) }
        return desktop?.excluded.contains(id) == true
    }
}

extension AppController {
    var captureVisibility: CaptureVisibility {
        CaptureVisibility(panels: panels, showDesktopIcons: prefs.showDesktopIconsDuringCapture,
                          assistantWindows: assistant?.windowIDs ?? [],
                          paletteWindows: capturePalette.lastWindowIDs,
                          currentExclusions: { [weak self] in self?.prefs.excluded ?? [] },
                          currentDesktopIcons: { [weak self] in self?.prefs.showDesktopIconsDuringCapture ?? false })
    }
}

/// A snapshot of one capture's preferences. The app's capture lifecycle
/// owns preview suspension across simultaneous recordings and stills. The
/// desktop exclusion belongs to the content filter, with no OS state to undo.
@MainActor
struct CaptureVisibility {
    enum Failure: LocalizedError {
        case previews, desktop, controls

        var errorDescription: String? {
            switch self {
            case .previews: "未能隐藏预览浮窗，已取消拍摄。请重新尝试。"
            case .desktop: "无法确认桌面图标已隐藏，已取消拍摄。请检查桌面后重试。"
            case .controls: "未能排除 KitPetch 控件，请重新选择区域。"
            }
        }
    }

    let panels: ImagePanels
    private(set) var showDesktopIcons: Bool
    // The launcher is already ordered out. Exclude its windows from the
    // captured frame too, even if ScreenCaptureKit reports a stale snapshot.
    var assistantWindows: Set<CGWindowID> = []
    // Snapshot both windows before the picker opens. ScreenCaptureKit may
    // still list the dismissed panel or the hover hint on the first frame.
    var paletteWindows: Set<CGWindowID> = []
    var controlWindows: Set<CGWindowID> { assistantWindows.union(paletteWindows) }
    // A delayed selection allows interacting with Settings before acquisition.
    var currentExclusions: () -> Set<String> = { [] }
    var currentDesktopIcons: () -> Bool = { true }

    // Never loosen an earlier privacy choice while the user is preparing
    // the desktop. Immediate captures and recordings retain their snapshot.
    func forDelayedAcquisition() -> Self {
        var result = self
        result.showDesktopIcons = showDesktopIcons && currentDesktopIcons()
        return result
    }

    /// A single-window filter never contains the desktop or its icons.
    func checkWindow(_ id: CGWindowID) throws {
        guard !controlWindows.contains(id) else { throw Failure.controls }
        guard try !panels.hiddenPreviews().contains(id) else { throw Failure.previews }
    }

    struct Mask {
        let filter: SCContentFilter
        let desktop: DesktopIconMask?
        let excludedApps: [SCRunningApplication]
        let exceptions: [SCWindow]
    }

    func mask(display: SCDisplay, content: SCShareableContent, excludeControls: Bool) throws -> Mask {
        let hidden = try panels.hiddenPreviews().union(controlWindows)
        let desktop: DesktopIconMask?
        if showDesktopIcons {
            desktop = nil
        } else {
            let icons = content.windows.filter {
                DesktopIconMask.isIcon(layer: $0.windowLayer,
                                       finder: $0.owningApplication?.bundleIdentifier == "com.apple.finder")
                    && !$0.frame.intersection(display.frame).isEmpty
            }
            desktop = DesktopIconMask(display: display.frame, excluded: Set(icons.map(\.windowID)))
            try desktop?.validate()
        }

        let pid = ProcessInfo.processInfo.processIdentifier
        var excluded: [SCRunningApplication] = []
        var visible: Set<CGWindowID>?
        if excludeControls {
            // Future HUDs, toolbar windows and scroll preview are covered
            // by process. Keep already visible pins and editors in shot.
            guard let app = content.applications.first(where: { $0.processID == pid }) ??
                content.windows.compactMap(\.owningApplication).first(where: { $0.processID == pid })
            else { throw Failure.controls }
            excluded.append(app)
            // Never add back a countdown panel, its veil or a transient toast.
            visible = CaptureWindowID.collect(NSApp.windows) { $0.isVisible && !($0 is CaptureOverlayPanel) }
        }
        let windows = CaptureWindowExceptions(previews: hidden, desktop: desktop, keptAppWindows: visible)
        let exceptions = content.windows.filter {
            windows.contains($0.windowID, ownWindow: $0.owningApplication?.processID == pid)
        }
        let filter = excluded.isEmpty
            ? SCContentFilter(display: display, excludingWindows: exceptions)
            : SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: exceptions)
        return Mask(filter: filter, desktop: desktop, excludedApps: excluded, exceptions: exceptions)
    }
}

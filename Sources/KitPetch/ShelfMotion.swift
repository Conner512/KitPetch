import AppKit
import QuartzCore

enum ShelfPage: String, Equatable { case folded, files, music }

struct ShelfGeometry: Equatable {
    var screen: CGRect
    var cutout: CGFloat
    var inset: CGFloat
    var menuHeight: CGFloat
    private var centerOffset: CGFloat = 0

    @MainActor init(_ display: NSScreen) {
        self.init(screen: display.frame, leftArea: display.auxiliaryTopLeftArea,
                  rightArea: display.auxiliaryTopRightArea, inset: display.safeAreaInsets.top,
                  menuHeight: Self.menuBand(frame: display.frame, visible: display.visibleFrame,
                                            statusItem: max(NSStatusBar.system.thickness, display.safeAreaInsets.top)))
    }

    /// All measurements are in the current screen's logical points. The
    /// menu bar can be taller than the cutout, or hidden altogether.
    init(screen: CGRect, leftArea: CGRect?, rightArea: CGRect?, inset: CGFloat, menuHeight: CGFloat) {
        self.init(screen: screen, menuHeight: menuHeight)
        guard let leftArea, let rightArea, !leftArea.isEmpty, !rightArea.isEmpty,
              inset.isFinite, inset > 0, inset < screen.height else { return }
        // Use lengths so an external display's global origin cannot be
        // mistaken for a notch if the other area is absent.
        let width = screen.width - leftArea.width - rightArea.width
        guard width > 0, width <= widthLimit else { return }
        self.cutout = width
        self.inset = inset
        centerOffset = (leftArea.width - rightArea.width) / 2
    }

    init(screen: CGRect, cutout: CGFloat = 0, inset: CGFloat = 0, menuHeight: CGFloat = 30) {
        self.screen = screen
        self.cutout = cutout
        self.inset = inset
        self.menuHeight = menuHeight
    }

    var hasNotch: Bool { inset > 0 && cutout > 0 }
    // The cover and page switch occupy the areas beside the camera.
    // Only the text between them needs to clear the sensor.
    var extraHeight: CGFloat { hasNotch ? max(0, inset - 38) : 0 }
    static let expandedShoulder: CGFloat = 20
    // A status item may be only 22 pt high inside a 30 pt menu bar.
    // Prefer the band reserved on this screen. Full-screen and auto-hide
    // can report zero, so don't shrink the capsule when a Space changes.
    static func menuBand(frame: CGRect, visible: CGRect, statusItem: CGFloat) -> CGFloat {
        let height = frame.maxY - visible.maxY
        return (22...64).contains(height) ? height : max(30, statusItem)
    }

    var widthLimit: CGFloat { max(0, screen.width - 16) }

    private func compactShoulder(active: Bool, hovering: Bool) -> CGFloat {
        guard hasNotch else { return 0 }
        return active ? 8 : hovering ? 5 : 0
    }

    func size(_ page: ShelfPage, playing: Bool, count: Int, hovering: Bool = false) -> CGSize {
        let width, height: CGFloat
        switch page {
        case .folded:
            let active = playing || count > 0
            if hasNotch {
                // One indicator on each side, including the 8 pt upper curves.
                // Audio and tray activity never stack extra rows or margins.
                let body = cutout + (active ? 68 : 0) + (hovering ? 12 : 0)
                width = body + 2 * compactShoulder(active: active, hovering: hovering)
            } else {
                let idleWidth = (menuHeight * 1.3).rounded() * 2
                width = (active ? max(idleWidth + 12, 108) : idleWidth) + (hovering ? 8 : 0)
            }
            height = menuHeight + (hovering ? 3 : 0)
        case .files, .music:
            // At a 38 pt menu bar the player is 380 × 179 pt, including
            // its header. Reserve the outer 20 pt on each side for the flare.
            width = max(380, cutout + 152) + 2 * Self.expandedShoulder
            height = (page == .files ? 216 : 179) + extraHeight
        }
        return CGSize(width: min(width, widthLimit), height: min(height, screen.height))
    }

    /// Anchor to the physical top edge throughout the animation.
    func frame(_ size: CGSize) -> CGRect {
        let x = screen.midX + centerOffset - size.width / 2
        let origin = hasNotch ? min(max(screen.minX, x), screen.maxX - size.width) : floor(x)
        return CGRect(x: origin, y: screen.maxY - size.height,
                      width: size.width, height: size.height)
    }

    func pose(_ page: ShelfPage, playing: Bool, count: Int, hovering: Bool = false) -> ShelfPose {
        let size = size(page, playing: playing, count: count, hovering: hovering)
        // A notch meets the top edge with tighter lower corners than a pill.
        let foldedRadius = hasNotch ? min(13, size.height / 3) : size.height / 2
        let wings = compactShoulder(active: playing || count > 0, hovering: hovering)
        return ShelfPose(size: size, radius: page == .folded ? foldedRadius : 41,
                         shoulder: page == .folded ? wings : Self.expandedShoulder,
                         expansion: page == .folded ? 0 : 1, music: page == .music ? 1 : 0,
                         elevation: page != .folded ? 1 : hovering ? 0.7 : 0)
    }
}

/// One presentation value drives the actual window, its mask and both pages.
/// Capturing this value when retargeting keeps a fast reversal continuous.
struct ShelfPose: Equatable {
    var size: CGSize
    var radius: CGFloat
    var shoulder: CGFloat
    var expansion: CGFloat
    var music: CGFloat
    var elevation: CGFloat

    var reveal: CGFloat {
        let t = max(0, min(1, (expansion - 0.43) / 0.55))
        return t * t * (3 - 2 * t)
    }

    var compactOpacity: CGFloat { max(0, 1 - expansion * 2.4) }
}

struct ShelfMotion {
    let from: ShelfPose
    let to: ShelfPose
    let widthLimit: CGFloat
    let duration: TimeInterval
    private let kind: Kind
    private enum Kind { case open, close, swap, nudge, instant }

    init(from: ShelfPose, to: ShelfPose, geometry: ShelfGeometry, reduced: Bool = false) {
        self.from = from
        self.to = to
        widthLimit = geometry.widthLimit
        if reduced || from == to { kind = .instant; duration = 0 }
        else if to.expansion == 0 && from.expansion > 0 { kind = .close; duration = 0.41 }
        else if to.expansion == 1 && from.expansion < 1 { kind = .open; duration = 0.48 }
        else if to.expansion == 1 { kind = .swap; duration = 0.34 }
        else { kind = .nudge; duration = 0.23 }
    }

    func sample(_ elapsed: TimeInterval) -> ShelfPose {
        guard elapsed < duration else { return to }
        guard elapsed > 0 else { return from }
        // Underdamped expansion, a single shallow overshoot, then settle.
        // A critically damped return avoids undershooting the tiny pill.
        let t = elapsed
        let p: CGFloat
        switch kind {
        case .open:
            p = 1 - exp(-12.6 * t) * (cos(14 * t) + 0.9 * sin(14 * t))
        case .close:
            p = 1 - (1 + 20 * t) * exp(-20 * t)
        case .swap:
            p = 1 - (1 + 24 * t) * exp(-24 * t)
        case .nudge:
            p = 1 - (1 + 34 * t) * exp(-34 * t)
        case .instant:
            return to
        }
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * p }
        // Keep the outgoing page mounted while closing. Opening from idle
        // doesn't cross-fade through an unrelated page.
        let music = to.expansion == 0 ? from.music
            : from.expansion == 0 ? to.music : min(1, max(0, mix(from.music, to.music)))
        return ShelfPose(size: CGSize(width: min(widthLimit, mix(from.size.width, to.size.width)),
                                      height: mix(from.size.height, to.size.height)),
                         radius: mix(from.radius, to.radius),
                         shoulder: mix(from.shoulder, to.shoulder),
                         expansion: min(1, max(0, mix(from.expansion, to.expansion))),
                         music: music, elevation: min(1, mix(from.elevation, to.elevation)))
    }
}

/// The island and its neighbouring presentation indicator use the same
/// display clock, damping and interruption behaviour, with separate anchors.
@MainActor
final class ShelfAnimator {
    private var flight: (motion: ShelfMotion, began: CFTimeInterval, link: CADisplayLink,
                         apply: (ShelfPose) -> Void)?

    func windowSize(_ pose: ShelfPose) -> CGSize {
        flight == nil ? pose.size : CGSize(width: ceil(pose.size.width / 2) * 2, height: ceil(pose.size.height))
    }

    func move(_ panel: NSWindow, from current: ShelfPose, to target: ShelfPose,
              geometry: ShelfGeometry, apply: @escaping (ShelfPose) -> Void) {
        guard flight?.motion.to != target else { return }
        stop()
        let motion = ShelfMotion(from: current, to: target, geometry: geometry,
                                 reduced: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        guard motion.duration > 0 else { apply(target); return }
        let link = panel.screen?.displayLink(target: self, selector: #selector(tick(_:)))
            ?? panel.displayLink(target: self, selector: #selector(tick(_:)))
        flight = (motion, CACurrentMediaTime(), link, apply)
        link.add(to: .main, forMode: .common)
        DispatchQueue.main.asyncAfter(deadline: .now() + motion.duration + 0.08) { [weak self, weak link] in
            guard let self, let link, flight?.link === link else { return }
            stop()
            apply(target)
        }
    }

    func stop() {
        flight?.link.invalidate()
        flight = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let flight, flight.link === link else { return }
        let elapsed = link.targetTimestamp - flight.began
        if elapsed >= flight.motion.duration { stop() }
        flight.apply(flight.motion.sample(elapsed))
    }
}

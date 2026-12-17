import AppKit
import QuartzCore

/// Coordinates are in AppKit screen points. The viewport never spans the
/// lower display, even if another monitor directly touches this one.
struct HistorySlide {
    let target: CGRect
    let viewport: CGRect

    init(target: CGRect, screenBottom: CGFloat) {
        self.target = target
        let bottom = min(screenBottom, target.minY)
        viewport = CGRect(x: target.minX, y: bottom, width: target.width, height: target.maxY - bottom)
    }

    func content(at fraction: CGFloat) -> CGRect {
        let top = viewport.height * min(1, max(0, fraction))
        return CGRect(x: 0, y: top - target.height, width: target.width, height: target.height)
    }

    // The same curve in reverse: ease out on entry, ease in on dismissal.
    static func fraction(at elapsed: CGFloat, closing: Bool, start: CGFloat) -> CGFloat {
        let t = min(1, max(0, elapsed))
        let remaining = closing ? t : 1 - t
        let value = 1 - remaining * remaining * remaining
        return closing ? start * value : value
    }
}

@MainActor
final class HistoryMotion: NSObject {
    private final class Viewport: NSView {
        var fadeOnly = false
    }

    private struct Flight {
        let panel: NSPanel
        let host: NSView
        let slide: HistorySlide
        let link: CADisplayLink
        let closing: Bool
        let fadeOnly: Bool
        let start: CGFloat
        let began: CFTimeInterval
        let duration: TimeInterval
    }

    private var flight: Flight?

    func host(in panel: NSPanel) -> NSView? {
        if let viewport = panel.contentView as? Viewport { return viewport.subviews.first }
        return panel.contentView
    }

    /// The preview window anchors to the settled panel, even if Space was
    /// pressed before the first frames of the entry animation completed.
    func settle(_ panel: NSPanel) {
        if flight?.panel === panel, flight?.closing == false { finish() }
    }

    func present(_ panel: NSPanel, on screen: NSScreen, focus: () -> Void) {
        present(panel, from: screen.frame.minY, focus: focus)
    }

    func present(_ panel: NSPanel, from screenBottom: CGFloat, focus: () -> Void) {
        if let previous = stop(), previous.panel !== panel { dispose(previous.panel) }
        panel.animationBehavior = .none
        panel.ignoresMouseEvents = false
        guard let host = host(in: panel) else { focus(); return }

        // Use the same interruptible flight for Reduce Motion, but keep the
        // viewport at its final coordinates and animate only opacity.
        let fade = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let slide = HistorySlide(target: panel.frame, screenBottom: fade ? panel.frame.minY : screenBottom)
        let viewport = Viewport(frame: CGRect(origin: .zero, size: slide.viewport.size))
        viewport.fadeOnly = fade
        viewport.autoresizesSubviews = false
        viewport.clipsToBounds = true
        viewport.wantsLayer = true
        viewport.layer?.masksToBounds = true
        panel.hasShadow = false
        panel.contentView = viewport
        panel.setFrame(slide.viewport, display: false)
        host.autoresizingMask = []
        host.frame = slide.content(at: fade ? 1 : 0)
        host.alphaValue = fade ? 0 : 1
        viewport.addSubview(host)
        host.layoutSubtreeIfNeeded()
        start(panel, host: host, slide: slide, fadeOnly: fade, closing: false, at: 0)
        // Activation and keyboard focus happen once, never on a display tick.
        focus()
    }

    func dismiss(_ panel: NSPanel?, animated: Bool = true) {
        if !animated {
            if let prior = stop(), prior.panel !== panel { dispose(prior.panel) }
            if let panel { dispose(panel) }
            return
        }
        guard let panel else { return }
        if let moving = flight, moving.panel !== panel { dispose(panel); return }
        if flight?.closing == true { return }
        let prior = stop()
        guard panel.isVisible, let screen = panel.screen,
              let viewport = panel.contentView as? Viewport, let host = viewport.subviews.first
        else { dispose(panel); return }
        let fade = viewport.fadeOnly
        let slide = prior?.slide ?? HistorySlide(target: panel.frame,
                                                screenBottom: fade ? panel.frame.minY : screen.frame.minY)
        let progress = fade ? host.alphaValue : host.frame.maxY / max(1, slide.viewport.height)
        let fraction: CGFloat = prior == nil ? 1 : min(1, max(0, progress))
        guard fraction > 0 else { dispose(panel); return }
        panel.ignoresMouseEvents = true
        panel.hasShadow = false
        panel.makeFirstResponder(nil)
        panel.setFrame(slide.viewport, display: false)
        host.frame = slide.content(at: fade ? 1 : fraction)
        start(panel, host: host, slide: slide, fadeOnly: fade, closing: true, at: fraction)
    }

    private func start(_ panel: NSPanel, host: NSView, slide: HistorySlide,
                       fadeOnly: Bool, closing: Bool, at fraction: CGFloat) {
        // An initially transparent window can be classified as occluded.
        // Drive it from its display until it contains visible pixels.
        let link = panel.screen?.displayLink(target: self, selector: #selector(tick(_:)))
            ?? panel.displayLink(target: self, selector: #selector(tick(_:)))
        let seconds = fadeOnly ? 0.12 : (closing ? 0.17 * max(0.4, fraction) : 0.235)
        flight = Flight(panel: panel, host: host, slide: slide, link: link, closing: closing,
                        fadeOnly: fadeOnly, start: fraction, began: CACurrentMediaTime(), duration: seconds)
        link.add(to: .main, forMode: .common)
        // A removed or sleeping display can stop producing frames.
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 0.08) { [weak self, weak link] in
            if let link, self?.flight?.link === link { self?.finish() }
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let flight, flight.link === link else { return }
        let elapsed = (link.targetTimestamp - flight.began) / flight.duration
        guard elapsed < 1 else { finish(); return }
        let amount = HistorySlide.fraction(at: elapsed, closing: flight.closing, start: flight.start)
        if flight.fadeOnly { flight.host.alphaValue = amount }
        else { flight.host.setFrameOrigin(flight.slide.content(at: amount).origin) }
    }

    private func stop() -> Flight? {
        let prior = flight
        flight = nil
        prior?.link.invalidate()
        return prior
    }

    private func finish() {
        guard let item = stop() else { return }
        if item.closing { dispose(item.panel); return }
        item.panel.setFrame(item.slide.target, display: false)
        item.host.alphaValue = 1
        item.host.setFrameOrigin(.zero)
        item.panel.hasShadow = true
    }

    private func dispose(_ panel: NSPanel) {
        panel.orderOut(nil)
        panel.contentView = nil
        panel.close()
    }
}

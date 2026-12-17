import SwiftUI
import AppKit

/// Reserve enough room for the final long image before showing the first
/// frame. A growing document keeps the same top edge and never switches sides.
struct ScrollPreviewLayout {
    // The floating preview and its 2× thumbnail share one size budget.
    private static let maximum = CGSize(width: 252, height: 480)
    static let thumbnailPixels = (width: Int(maximum.width * 2), height: Int(maximum.height * 2))

    static func slot(around selection: CGRect, visible: CGRect, avoiding controls: CGRect) -> CGRect? {
        let safe = visible.insetBy(dx: 10, dy: 10)
        let blocked = controls.insetBy(dx: -10, dy: -10)
        let target = selection.insetBy(dx: -12, dy: -12)
        let center = CGRect(x: selection.midX - 18, y: selection.midY - 18, width: 36, height: 36)

        func spaces(in rect: CGRect, excluding obstacle: CGRect) -> [CGRect] {
            guard rect.intersects(obstacle) else { return [rect] }
            return [
                CGRect(x: obstacle.maxX, y: rect.minY, width: max(0, rect.maxX - obstacle.maxX), height: rect.height),
                CGRect(x: rect.minX, y: rect.minY, width: max(0, obstacle.minX - rect.minX), height: rect.height),
                CGRect(x: rect.minX, y: obstacle.maxY, width: rect.width, height: max(0, rect.maxY - obstacle.maxY)),
                CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: max(0, obstacle.minY - rect.minY))
            ]
        }

        // When the selected area fills the screen, allow a corner overlay
        // while keeping the wheel target and the controls completely clear.
        for exclusion in [target, center] {
            var best: CGRect?
            var largest: CGFloat = 0
            for zone in spaces(in: safe, excluding: exclusion).flatMap({ spaces(in: $0, excluding: blocked) }) {
                let width = min(maximum.width, floor(zone.width)), height = min(maximum.height, floor(zone.height))
                guard width >= 92, height >= 50, width * height > largest else { continue }
                let x = zone.minX >= target.maxX ? zone.minX : zone.maxX - width
                let y = max(zone.minY, min(zone.maxY - height, selection.maxY - height))
                best = CGRect(x: x, y: y, width: width, height: height)
                largest = width * height
            }
            if let best { return best }
        }
        return nil
    }

    static func frame(in slot: CGRect, image: CGImage) -> CGRect {
        // Resize the panel itself as the document grows. With a tall page
        // even the side margins disappear, keeping other windows visible.
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let scale = min(slot.width / w, slot.height / h)
        let width = max(1, (w * scale).rounded())
        let height = max(1, (h * scale).rounded())
        return CGRect(x: slot.minX + floor((slot.width - width) / 2),
                      y: slot.maxY - height, width: width, height: height)
    }
}

struct ScrollPreviewCard: View {
    let image: CGImage
    let size: CGSize
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let shortSide = min(size.width, size.height)
        let shape = RoundedRectangle(cornerRadius: min(11, shortSide * 0.12), style: .continuous)
        Image(decorative: image, scale: 1)
            .resizable().interpolation(.high)
            .frame(width: size.width, height: size.height)
            .clipShape(shape)
            .overlay {
                if shortSide > 8 {
                    shape.strokeBorder(.primary.opacity(0.14), lineWidth: 1 / max(1, displayScale))
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("滚动截图预览")
    }
}

@MainActor
final class ScrollPreview {
    private var slot: CGRect?
    private var panel: NSPanel?
    private var host: NSHostingView<ScrollPreviewCard>?

    func present(_ region: CaptureRegion) {
        close()
        let area = region.rect.offsetBy(dx: region.screen.frame.minX, dy: region.screen.frame.minY)
        let visible = region.screen.visibleFrame
        let bar = CaptureHUD.frame(around: area, visible: visible)
        slot = ScrollPreviewLayout.slot(around: area, visible: visible, avoiding: bar)
    }

    func update(image: CGImage, height: Int, count: Int) {
        guard let slot, count > 0, height > 0 else { return }
        let frame = ScrollPreviewLayout.frame(in: slot, image: image)
        let card = ScrollPreviewCard(image: image, size: frame.size)
        if let panel, let host {
            host.rootView = card
            if panel.frame != frame {
                panel.setFrame(frame, display: true)
                panel.invalidateShadow()
            }
            return
        }
        // Created after the SCContentFilter snapshot. The app exclusion keeps
        // this overlay out of the stitched result even on a full-screen capture.
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue - 1)
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        panel.isExcludedFromWindowsMenu = true
        panel.isRestorable = false
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.hasShadow = true
        panel.backgroundColor = .clear
        panel.animationBehavior = .none
        let host = NSHostingView(rootView: card)
        host.sizingOptions = []
        panel.contentView = host
        panel.setFrame(frame, display: false)
        self.host = host
        self.panel = panel
        panel.orderFrontRegardless()
    }

    func close() {
        slot = nil
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel?.close()
        panel = nil
        host = nil
    }
}

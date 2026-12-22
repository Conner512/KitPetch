import AppKit
import QuartzCore
import SwiftUI

/// The hidden window can be repositioned by AppKit while a display is offline.
/// Remember the actual frame at the moment of collapse, in desktop coordinates.
struct AssistantPinPosition {
    let frame: CGRect
    let display: CGDirectDisplayID?
    let visible: CGRect?

    func restored(in bounds: CGRect) -> CGRect {
        guard !bounds.isEmpty, !frame.isEmpty else { return frame }
        if visible == bounds { return frame }
        // Keep the relative origin when the display moves or is disconnected.
        let origin = visible?.origin ?? bounds.origin
        let x = frame.minX - origin.x + bounds.minX
        let y = frame.minY - origin.y + bounds.minY
        let scale = min(1, bounds.width / frame.width, bounds.height / frame.height)
        // A panoramic or very tall image still needs room for all four controls.
        let width = min(bounds.width, max(120, (frame.width * scale).rounded(.down)))
        let height = min(bounds.height, max(44, (frame.height * scale).rounded(.down)))
        return CGRect(x: min(bounds.maxX - width, max(bounds.minX, x)),
                      y: min(bounds.maxY - height, max(bounds.minY, y)), width: width, height: height)
    }
}

/// Use a window's token, not its history record. Multiple pins can share a record.
struct AssistantPin: Identifiable {
    let id: UUID
    let position: AssistantPinPosition
    let thumbnail: NSImage
    let size: CGSize

    @MainActor init(id: UUID, position: AssistantPinPosition, image: NSImage) {
        self.id = id
        self.position = position
        thumbnail = ImagePanels.thumbnail(image, backingScale: 1)
        size = image.size
    }

    func title(_ number: Int) -> String {
        "贴图 \(number) · \(Int(size.width)) × \(Int(size.height))"
    }
}

/// Keep the real window and its SwiftUI state intact. Animate just the image,
/// never the hover controls. The flight can be cancelled on capture or restore.
final class AssistantPinFlight: NSPanel {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    init(image: NSImage, from frame: CGRect, to point: CGPoint) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isRestorable = false
        isOpaque = false
        backgroundColor = .clear
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        animationBehavior = .none
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let view = NSImageView(frame: CGRect(origin: .zero, size: frame.size))
        view.image = image
        view.imageScaling = .scaleProportionallyUpOrDown
        view.wantsLayer = true
        view.layer?.masksToBounds = true
        view.layer?.cornerRadius = 10
        contentView = view
        orderFrontRegardless()

        let scale = 22 / max(frame.width, frame.height)
        let size = CGSize(width: max(1, frame.width * scale), height: max(1, frame.height * scale))
        let target = NSRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                            width: size.width, height: size.height)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            animator().setFrame(target, display: true)
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.8, 0, 0.9, 0)
            animator().alphaValue = 0
        } completionHandler: { [weak self] in
            self?.orderOut(nil)
            self?.contentView = nil
        }
    }
}

struct AssistantPinStrip: View {
    let pins: [AssistantPin]
    let restore: (UUID) -> Void
    @ViewState private var leading: UUID?
    @ViewState private var hovered: UUID?

    private var paged: Bool { pins.count > 4 }
    private var slots: Int { paged ? 3 : pins.count }
    private var first: Int { pins.firstIndex { $0.id == leading } ?? 0 }
    private var rowWidth: CGFloat { CGFloat(slots * 78 - 8) }

    var size: CGSize {
        pins.isEmpty ? .zero : CGSize(width: rowWidth + 18 + (paged ? 64 : 0), height: 82)
    }

    var body: some View {
        HStack(spacing: 8) {
            if paged { step(-1) }
            ScrollView(.horizontal) {
                LazyHStack(spacing: 8) {
                    ForEach(pins) { pin in
                        tile(pin)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollPosition(id: $leading, anchor: .leading)
            .scrollIndicators(.hidden)
            .scrollTargetBehavior(.viewAligned)
            .scrollBounceBehavior(.basedOnSize)
            .frame(width: rowWidth, height: 62)
            if paged { step(1) }
        }
        .frame(width: size.width, height: size.height)
        .background(KPGlass(radius: 20))
        .buttonStyle(.plain)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("已收起的贴图")
    }

    private func step(_ delta: Int) -> some View {
        Button {
            let index = min(max(first + delta * slots, 0), pins.count - slots)
            leading = pins[index].id
        } label: {
            Image(systemName: delta < 0 ? "chevron.left" : "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 24, height: 54).contentShape(Rectangle())
        }
        .disabled(delta < 0 ? first == 0 : first + slots >= pins.count)
        .accessibilityLabel(delta < 0 ? "上一组贴图" : "下一组贴图")
    }

    private func tile(_ pin: AssistantPin) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let title = "恢复" + pin.title(1 + (pins.firstIndex { $0.id == pin.id } ?? 0))
        return Button { restore(pin.id) } label: {
            Image(nsImage: pin.thumbnail).resizable().interpolation(.high).scaledToFit()
                .frame(width: 70, height: 60)
                .background(KP.card, in: shape)
                .clipShape(shape)
                .overlay(shape.strokeBorder(hovered == pin.id ? KP.accent : KP.line,
                                            lineWidth: hovered == pin.id ? 2 : 1))
                .contentShape(Rectangle())
        }
        .accessibilityLabel(title).help(title)
        .onHover { inside in hovered = inside ? pin.id : nil }
    }
}

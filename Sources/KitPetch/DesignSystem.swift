import SwiftUI
import AppKit

// Keep the app icon for system identification and the installer. SwiftPM
// renders the source artwork in development when it has no application bundle.
@MainActor
enum KitPetchBrand {
    static let artwork: NSImage = {
        if let url = Bundle.main.url(forResource: "KitPetch", withExtension: "icns"),
           let image = NSImage(contentsOf: url) { return image }
        #if DEBUG
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        if let compiled = NSImage(contentsOf: project.appendingPathComponent(".build/KitPetch.icns")) {
            return compiled
        }
        let icon = project.appendingPathComponent("Resources/KitPetch.png")
        if let image = NSImage(contentsOf: icon) { return image }
        #endif
        return NSApp.applicationIconImage
    }()

    /// The two corner marks are common to the full artwork and its 18 pt
    /// menu template. Keep them fixed so a state change doesn't shift the icon.
    static func statusIcon(paused: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            NSColor.black.setFill()
            NSColor.black.setStroke()
            let frame = NSBezierPath()
            frame.lineWidth = 1.85
            frame.lineCapStyle = .round
            frame.lineJoinStyle = .round
            frame.move(to: .init(x: 7, y: 1.5))
            frame.line(to: .init(x: 3.25, y: 1.5))
            frame.curve(to: .init(x: 1.5, y: 3.25),
                        controlPoint1: .init(x: 2.1, y: 1.5), controlPoint2: .init(x: 1.5, y: 2.1))
            frame.line(to: .init(x: 1.5, y: 7))
            frame.move(to: .init(x: 11, y: 16.5))
            frame.line(to: .init(x: 14.75, y: 16.5))
            frame.curve(to: .init(x: 16.5, y: 14.75),
                        controlPoint1: .init(x: 15.9, y: 16.5), controlPoint2: .init(x: 16.5, y: 15.9))
            frame.line(to: .init(x: 16.5, y: 11))
            frame.stroke()

            if paused {
                for x in [5.25, 10.25] {
                    NSBezierPath(roundedRect: .init(x: x, y: 4.75, width: 2.5, height: 8.5),
                                 xRadius: 0.75, yRadius: 0.75).fill()
                }
            } else {
                // Knock the sky out of the miniature photograph. AppKit
                // tints the remaining alpha mask for both light and dark bars.
                let photo = NSBezierPath(roundedRect: .init(x: 4, y: 5, width: 10, height: 8),
                                         xRadius: 1.65, yRadius: 1.65)
                photo.windingRule = .evenOdd
                photo.move(to: .init(x: 5.3, y: 10.35))
                photo.line(to: .init(x: 5.3, y: 6.7))
                photo.curve(to: .init(x: 5.7, y: 6.3), controlPoint1: .init(x: 5.3, y: 6.3),
                            controlPoint2: .init(x: 5.3, y: 6.3))
                photo.line(to: .init(x: 12.3, y: 6.3))
                photo.curve(to: .init(x: 12.7, y: 6.7), controlPoint1: .init(x: 12.7, y: 6.3),
                            controlPoint2: .init(x: 12.7, y: 6.3))
                photo.line(to: .init(x: 12.7, y: 10.8))
                photo.line(to: .init(x: 11.0, y: 9.45))
                photo.line(to: .init(x: 9.65, y: 10.35))
                photo.line(to: .init(x: 7.4, y: 8.25))
                photo.close()
                photo.fill()
                NSBezierPath(ovalIn: NSRect(x: 10.2, y: 7.05, width: 1.65, height: 1.65)).fill()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = paused ? "KitPetch，记录已暂停" : "KitPetch"
        return image
    }
}

enum KPAction { case edit, save, pin }

struct KPActionIcon: View {
    let action: KPAction
    let size: CGFloat
    init(_ action: KPAction, size: CGFloat) { self.action = action; self.size = size }
    var body: some View {
        Group {
            switch action {
            case .edit:
                Image(systemName: "pencil").resizable().scaledToFit()
            case .save:
                Image(systemName: "square.and.arrow.down").resizable().scaledToFit()
            case .pin:
                UprightPin().stroke(style: StrokeStyle(lineWidth: max(1.22, size * 0.085),
                                                        lineCap: .round, lineJoin: .round))
            }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

private struct UprightPin: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: .init(x: 5, y: 1.3))
        p.addLine(to: .init(x: 15, y: 1.3))
        p.addQuadCurve(to: .init(x: 15, y: 3.8), control: .init(x: 17.1, y: 2.5))
        p.addLine(to: .init(x: 14, y: 4.4))
        p.addLine(to: .init(x: 14.35, y: 10))
        p.addCurve(to: .init(x: 17.1, y: 14.3), control1: .init(x: 14.4, y: 12.2), control2: .init(x: 17.1, y: 11.4))
        p.addLine(to: .init(x: 2.9, y: 14.3))
        p.addCurve(to: .init(x: 5.65, y: 10), control1: .init(x: 2.9, y: 11.4), control2: .init(x: 5.6, y: 12.2))
        p.addLine(to: .init(x: 6, y: 4.4))
        p.addLine(to: .init(x: 5, y: 3.8))
        p.addQuadCurve(to: .init(x: 5, y: 1.3), control: .init(x: 2.9, y: 2.5))
        p.closeSubpath()
        p.move(to: .init(x: 10, y: 14.3))
        p.addLine(to: .init(x: 10, y: 20.7))
        let scale = min(rect.width / 20, rect.height / 22)
        return p.applying(CGAffineTransform(translationX: rect.midX - 10 * scale, y: rect.midY - 11 * scale)
            .scaledBy(x: scale, y: scale))
    }
}

/// A behind-window material is essential for borderless floating panels.
struct KPBackdrop: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.material = material
        view.state = .active
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
    }
}

struct KPGlass: View {
    let radius: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduced
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        Group {
            if reduced || contrast == .increased {
                shape.fill(KP.glass)
                    .overlay(shape.strokeBorder(contrast == .increased ? KP.muted : KP.line, lineWidth: 1))
            } else if #available(macOS 26, *) {
                // A small amount of backing color keeps controls distinct
                // when the window server suspends dynamic compositing.
                shape.fill(KP.glass.opacity(0.32))
                    .glassEffect(.regular, in: shape)
            } else {
                KPBackdrop(material: .popover)
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct KPGroup<Content: View>: View {
    let content: Content
    @Environment(\.colorSchemeContrast) private var contrast
    init(@ViewBuilder content: () -> Content) { self.content = content() }
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        VStack(alignment: .leading, spacing: 0) { content }
            .padding(.horizontal, 18).frame(maxWidth: .infinity, alignment: .leading)
            .background(KP.card, in: shape)
            .overlay(shape.strokeBorder(contrast == .increased ? KP.muted : KP.line.opacity(0.72), lineWidth: 0.8)
                .allowsHitTesting(false))
    }
}

struct KPDivider: View {
    @Environment(\.displayScale) private var scale
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        (contrast == .increased ? KP.muted : KP.line).frame(height: 1 / max(1, scale)).accessibilityHidden(true)
    }
}

struct KPKeyCap: View {
    let label: String
    init(_ label: String) { self.label = label }
    var body: some View {
        Text(verbatim: label)
            .font(.system(size: 13, weight: .medium, design: .rounded)).tracking(1.0)
            .lineLimit(1).fixedSize().foregroundStyle(.primary)
            .padding(.horizontal, 10).frame(minWidth: 81, minHeight: 25)
            .background(KP.keyFace, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(KP.line, lineWidth: 0.7))
            .shadow(color: .black.opacity(0.04), radius: 0.5, y: 0.7)
    }
}

struct KPPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorSchemeContrast) private var contrast
    func makeBody(configuration: Configuration) -> some View {
        let shape = Capsule()
        configuration.label
            .fontWeight(.medium).foregroundStyle(.white)
            .padding(.horizontal, 17).padding(.vertical, 8)
            .background((contrast == .increased ? Color(nsColor: .init(srgbRed: 0, green: 0.30, blue: 0.72, alpha: 1)) : KP.selection), in: shape)
            .overlay(shape.fill(.black.opacity(configuration.isPressed ? 0.18 : 0)).allowsHitTesting(false))
            .contentShape(shape).opacity(enabled ? 1 : 0.5)
    }
}

/// Keep the state legible in an inactive floating window, too. A native
/// toggle supplies the corresponding accessibility role and checked value.
struct KPSettingSwitch: ToggleStyle {
    var showsLabel = false
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            HStack(spacing: 9) {
                if showsLabel { configuration.label }
                Capsule().fill(configuration.isOn ? KP.selection : KP.muted.opacity(0.30))
                    .frame(width: 43, height: 24)
                    .overlay {
                        if differentiate {
                            Image(systemName: configuration.isOn ? "line.vertical" : "circle")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(configuration.isOn ? Color.white : KP.muted)
                                .offset(x: configuration.isOn ? -10 : 10)
                        }
                    }
                    .overlay(Capsule().strokeBorder(contrast == .increased ? Color.primary : Color.black.opacity(0.06)))
                    .overlay {
                        Circle().fill(.white).frame(width: 20, height: 20)
                            .shadow(color: .black.opacity(0.18), radius: 1.5, y: 1)
                            .offset(x: configuration.isOn ? 9.5 : -9.5)
                    }
                    .animation(reducedMotion ? nil : .easeOut(duration: 0.13), value: configuration.isOn)
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain).opacity(enabled ? 1 : 0.55)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch)
        }
    }
}

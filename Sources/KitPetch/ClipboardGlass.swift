import SwiftUI

/// The system owns the appearance of regular glass. Do not put a second
/// blur or a user-defined tint on top of the window material.
struct ClipboardGlass: ViewModifier {
    let solid: Bool
    static let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)

    @ViewBuilder func body(content: Content) -> some View {
        if solid {
            content.background(KP.glass, in: Self.shape)
                .overlay(Self.shape.strokeBorder(KP.muted, lineWidth: 1).allowsHitTesting(false))
        } else if #available(macOS 26, *) {
            content.glassEffect(.regular, in: Self.shape)
        } else {
            content.background(KPBackdrop(material: .popover))
        }
    }

    static func needsSolidBackground(reduceTransparency: Bool, increasedContrast: Bool) -> Bool {
        reduceTransparency || increasedContrast
    }
}

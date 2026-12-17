import SwiftUI
@testable import KitPetch

/// Actual production controls and preview cards with synthetic images. The
/// background is only for evaluating the transparency of the editing card.
struct EditorProof: View {
    let original: NSImage
    let edited: NSImage

    var body: some View {
        VStack(spacing: 22) {
            VStack(spacing: 10) {
                ForEach(EditorMaskMode.allCases, id: \.self) { mode in
                    EditorMaskOptions(mode: .constant(mode), ink: .constant(.black),
                                      block: .constant(14), blurRadius: .constant(9))
                }
            }
            HStack(spacing: 14) {
                sample("编辑前", image: original)
                sample("编辑中", image: original, editing: true)
                sample("完成后", image: edited)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LinearGradient(colors: [Color(red: 0.90, green: 0.95, blue: 1),
                                           Color(red: 0.78, green: 0.87, blue: 1),
                                           Color(red: 0.75, green: 0.77, blue: 0.97)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
    }

    private func sample(_ title: String, image: NSImage, editing: Bool = false) -> some View {
        VStack(spacing: 10) {
            Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(.primary)
            CaptureCard(image: image, copyStatus: .recorded, editing: editing,
                        action: { _ in }, dismiss: {})
                .frame(width: CapturePreviewLayout.size.width, height: CapturePreviewLayout.size.height)
                .shadow(color: .indigo.opacity(0.20), radius: 9, y: 5)
        }.frame(width: 282)
    }
}

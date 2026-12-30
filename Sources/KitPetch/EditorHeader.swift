import SwiftUI

enum EditorMetrics {
    static func isCompact(_ size: CGSize) -> Bool { size.height < 620 }
    static func headerHeight(compact: Bool) -> CGFloat { compact ? 50 : 64 }
}

extension NSWindow {
    /// Keep native window controls and the accessible title. The app supplies
    /// the visible heading inside its own toolbar.
    func integrateContentWithTitlebar() {
        styleMask.insert(.fullSizeContentView)
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        titlebarSeparatorStyle = .none
    }
}

/// Both editors reserve the same space for the window buttons, keep pixel
/// dimensions centered on the window and anchor output actions to the right.
struct KPEditorHeader<Leading: View, Secondary: View>: View {
    let size: CGSize
    let compact: Bool
    let canExport: Bool
    let save: () -> Void
    let done: () -> Void
    let image: Bool
    var editingText = false
    @Environment(\.locale) private var locale
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let secondary: () -> Secondary

    var body: some View {
        GeometryReader { frame in
            let t = BackgroundText(locale)
            let narrow = frame.size.width < 730
            let commandWidth: CGFloat = narrow ? 64 : 76
            let commandHeight: CGFloat = compact ? 30 : 34
            let inset: CGFloat = narrow ? 14 : 18
            ZStack {
                HStack(spacing: 8) {
                    leading()
                    Spacer(minLength: 0)
                    secondary()
                        .buttonStyle(CommandStyle(width: commandWidth, height: commandHeight))
                    Button(image ? t("另存为…") : "另存为…", action: save)
                        .buttonStyle(CommandStyle(width: narrow ? 82 : 89, height: commandHeight))
                        .keyboardShortcut("s", modifiers: .command)
                        .help(image ? t("另存为…") + "  ⌘S" : "另存为…  ⌘S")
                        .disabled(!canExport)
                    Button(image ? t("完成") : "完成", action: done)
                        .buttonStyle(CommandStyle(width: commandWidth, height: commandHeight, primary: true))
                        .keyboardShortcut(editingText ? nil : (image ? KeyboardShortcut(.return, modifiers: .command) : .defaultAction))
                        .help(image ? (editingText ? t("完成文字并复制图片") : t("完成并复制") + "  ⌘↩") : "应用剪辑并返回浮窗  ↩")
                        .disabled(!canExport)
                }
                .padding(.leading, 96)
                .padding(.trailing, inset)
                Text(verbatim: "\(Int(size.width)) × \(Int(size.height)) px")
                    .font(.system(size: narrow ? 13 : 14, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(KP.muted)
                    .allowsHitTesting(false)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(DragArea())
        }
        .frame(height: EditorMetrics.headerHeight(compact: compact))
    }

    private struct CommandStyle: ButtonStyle {
        let width: CGFloat
        let height: CGFloat
        var primary = false
        @Environment(\.isEnabled) private var enabled
        @Environment(\.colorSchemeContrast) private var contrast

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .font(.system(size: 13, weight: primary ? .semibold : .medium))
                .foregroundStyle(primary ? Color.white : Color.primary)
                .frame(width: width, height: height)
                .background(primary ? KP.selection : Color.primary.opacity(0.08), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(contrast == .increased ? 0.6 : 0)))
                .contentShape(Capsule())
                .opacity(enabled ? (configuration.isPressed ? 0.68 : 1) : 0.42)
        }
    }

    private struct DragArea: NSViewRepresentable {
        final class Handle: NSView {
            override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
        }
        func makeNSView(context: Context) -> Handle { Handle(frame: .zero) }
        func updateNSView(_ view: Handle, context: Context) {}
    }
}

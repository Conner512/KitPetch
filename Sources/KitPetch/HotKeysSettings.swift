import SwiftUI

@MainActor
struct ShortcutSettings: View {
    @ObservedObject var keys: HotKeys

    @ViewState private var lastEdited: ShortcutAction?

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsStyle.groupSpacing) {
            HStack {
                Text("点按组合键重新录入，按 Esc 取消。")
                    .font(SettingsStyle.note).foregroundStyle(KP.muted)
                Spacer()
                Button("恢复默认") {
                    lastEdited = nil
                    keys.reset()
                }
            }
            actions("截图与录制", ShortcutAction.captureCommands)
            actions("剪贴板", [.history, .plainText])
            actions("贴图", ShortcutAction.pinCommands)

            if let message = (lastEdited == nil ? keys.feedback : nil) ?? keys.issue {
                warning(message)
            }

            Text("按住至少两个修饰键（⌃ ⌥ ⇧ ⌘），再按字母或数字。按美式键盘位置显示。")
                .font(SettingsStyle.note).foregroundStyle(KP.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
            if let window = note.object as? NSWindow { keys.lostFocus(window) }
        }
        .onDisappear { keys.cancelRecording() }
    }

    private func actions(_ title: String, _ items: [ShortcutAction]) -> some View {
        SettingsGroup(title) {
            ForEach(items, id: \.self) { action in
                if action != items.first { KPDivider() }
                row(action)
                if lastEdited == action, let feedback = keys.feedback {
                    warning(feedback).padding(.bottom, 12)
                }
            }
        }
    }

    private func warning(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle")
            .font(SettingsStyle.note).foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func row(_ action: ShortcutAction) -> some View {
        let active = keys.recording == action
        let unavailable = keys.failures.contains(action)
        return HStack(spacing: 10) {
            Text(action.title).fontWeight(.medium)
                .help(action == .plainText ? "粘贴当前剪贴板中的文字并去掉格式。" : action.title)
            Spacer()
            if unavailable {
                Text("未启用").font(SettingsStyle.note).foregroundStyle(KP.accent)
            }
            if keys.canReset(action) && !active {
                let clear = action.standard == nil
                Button {
                    lastEdited = action
                    keys.reset(action)
                } label: {
                    Image(systemName: clear ? "xmark.circle.fill" : "arrow.counterclockwise")
                        .foregroundStyle(KP.muted).frame(width: 22, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(keys.recording != nil)
                .help(clear ? "清除快捷键" : "恢复默认快捷键 \(action.standard?.label ?? "")")
                .accessibilityLabel(clear ? "清除\(action.title)快捷键" : "恢复\(action.title)默认快捷键")
            }
            Button {
                lastEdited = action
                keys.record(action)
            } label: {
                KPKeyCap(active ? "按下组合键…" : keys.label(action))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(active ? KP.accent : .clear, lineWidth: 1.5))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(active ? "取消录入" : "修改\(action.title)快捷键")
            .accessibilityValue(keys.label(action))
            .help(active ? "取消录入" : "点按修改")
        }
        .frame(minHeight: SettingsStyle.rowHeight)
    }

}

extension ShortcutAction {
    var icon: String {
        switch self {
        case .area: return "viewfinder"
        case .window: return "macwindow"
        case .screen: return "display"
        case .scroll: return CaptureTool.scroll.icon
        case .video: return CaptureTool.video.icon
        case .presentation: return "person.and.background.dotted"
        case .screenText: return "text.viewfinder"
        case .history: return "list.clipboard"
        case .restorePreview: return "clock.arrow.circlepath"
        case .collapsePins: return "tray.and.arrow.down"
        case .restorePins: return "tray.and.arrow.up"
        case .allInOne: return "square.grid.2x2"
        case .plainText: return "doc.plaintext"
        }
    }
}

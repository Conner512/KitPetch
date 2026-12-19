import SwiftUI

typealias ViewState<Value> = State<Value>

struct WelcomeView: View {
    static let preferredSize = CGSize(width: 564, height: 490)
    let start: (Bool, Bool) -> Void
    @ViewState private var history = Preferences().history
    @ViewState private var login = false

    private var historyExplanation: String {
        history
            ? "文字、图片和录制副本保存在本机，其他文件只记路径。历史默认保留 \(Preferences.defaultRetentionDays) 天，可在设置中调整。达到容量上限时先清理最早的记录。"
            : "仍可复制和粘贴截图。以后开启历史时，只会记录开启后新复制的内容。"
    }

    var body: some View {
        ViewThatFits(in: .vertical) {
            form
            ScrollView { form }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(KP.background).tint(KP.accent)
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("选择初始设置")
                .font(.system(size: 25, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            Text("以后可以在设置中随时更改。")
                .font(.system(size: 15)).foregroundStyle(KP.muted)
                .padding(.top, 7).padding(.bottom, 22)
            KPGroup {
                preference("记录剪贴板历史", $history)
                KPDivider()
                preference("登录时启动", $login)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(historyExplanation)
                Text("首次截图、录制或直接粘贴时再申请权限。可在设置中排除指定应用。")
            }
            .font(.system(size: 13.5)).lineSpacing(3).foregroundStyle(KP.muted)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 77, alignment: .topLeading)
            .padding(.horizontal, 2).padding(.top, 17)
            KPDivider().padding(.vertical, 16)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 22) { shortcuts }
                VStack(alignment: .leading, spacing: 8) { shortcuts }
            }
            HStack {
                Spacer()
                Button("开始使用") { start(history, login) }
                    .font(.system(size: 15, weight: .semibold))
                    .buttonStyle(KPPrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
            }.padding(.top, 26)
        }
        .padding(.horizontal, 32).padding(.vertical, 22)
    }

    private func preference(_ name: String, _ value: Binding<Bool>) -> some View {
        Toggle(isOn: value) {
            Text(name).font(.system(size: 15.5, weight: .medium))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(KPSettingSwitch(showsLabel: true))
        .frame(minHeight: 56)
    }

    @ViewBuilder private var shortcuts: some View {
        shortcut(.allInOne, ShortcutAction.allInOne.title)
        shortcut(.history, "剪贴板")
    }

    private func shortcut(_ action: ShortcutAction, _ title: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: action.icon).frame(width: 20).accessibilityHidden(true)
            Text(title).font(.system(size: 14, weight: .medium)).fixedSize()
            Spacer(minLength: 8)
            if let chord = action.standard { KPKeyCap(chord.label) }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

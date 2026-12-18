import SwiftUI

@MainActor
struct UpdateSettingsPane: View {
    @ObservedObject var updates: AppUpdates
    let version: String

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsStyle.groupSpacing) {
            KPGroup {
                application
                KPDivider()
                availability
            }
            SettingsGroup("更新设置") {
                HStack(spacing: 12) {
                    Text("自动检查更新").fontWeight(.medium).fixedSize()
                    Spacer(minLength: 0)
                    UpdateScheduleControls(updates: updates)
                }
                .frame(height: SettingsStyle.rowHeight)
                KPDivider()
                BetaUpdateRow(isOn: Binding(get: { updates.betaEnabled }, set: updates.setBetaEnabled),
                              isLocked: updates.channelLocked)
            }
        }
    }

    private var application: some View {
        HStack(spacing: 12) {
            Image(nsImage: KitPetchBrand.artwork).resizable().scaledToFit()
                .frame(width: 56, height: 56).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("KitPetch").font(.system(size: 18, weight: .semibold))
                HStack(spacing: 7) {
                    Text("当前版本 \(version)").font(SettingsStyle.note).monospacedDigit().lineLimit(1)
                    Button { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) } label: {
                        Image(systemName: "folder").font(.system(size: 13))
                            .frame(width: 22, height: 22).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).help("在访达中显示").accessibilityLabel("在访达中显示")
                }
                .foregroundStyle(KP.muted)
            }
            Spacer(minLength: 0)
            Button { NSWorkspace.shared.open(AppUpdates.releases) } label: {
                HStack(spacing: 5) {
                    Text("查看发布记录")
                    Image(systemName: "arrow.up.right").font(.system(size: 11, weight: .medium))
                        .accessibilityHidden(true)
                }
                .font(SettingsStyle.note).foregroundStyle(KP.accent)
            }
            .buttonStyle(.plain).fixedSize().help("在 GitHub 中查看发布记录")
        }
        .frame(height: 86)
    }

    // Keep the same controls and frames throughout a Sparkle session. In
    // particular, the Beta switch only changes enabled state during a check.
    private var availability: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Text("在线更新").fontWeight(.medium)
                    Circle().fill(.red).frame(width: 8, height: 8)
                        .opacity(updates.reminder ? 1 : 0).accessibilityHidden(true)
                }
                Text(verbatim: status).font(SettingsStyle.note).monospacedDigit()
                    .foregroundStyle(KP.muted).lineLimit(1).truncationMode(.tail)
                    .help(status)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            Button { updates.check() } label: {
                Text(updates.reminder ? "查看新版本…" : "检查更新…")
                    .lineLimit(1).frame(width: 88, height: 19)
            }
            .buttonStyle(KPPrimaryButtonStyle())
            .disabled(!updates.canCheck)
        }
        .frame(height: 66)
    }

    private var status: String {
        if let reason = updates.unavailable { return reason }
        if let offer = updates.offer { return "有可用更新 · \(offer.version)（构建 \(offer.build)）" }
        if let date = updates.lastCheck {
            return "上次检查于 " + date.formatted(date: .abbreviated, time: .shortened)
        }
        return "尚未检查更新"
    }
}

struct BetaUpdateRow: View {
    @Binding var isOn: Bool
    let isLocked: Bool

    var body: some View {
        HStack(spacing: 12) {
            Text("接收 Beta 版本").fontWeight(.medium)
            Spacer(minLength: 0)
            Toggle("接收 Beta 版本", isOn: $isOn)
                .toggleStyle(KPSettingSwitch())
                .disabled(isLocked)
                .help("开启后从 GitHub 的 beta 分支检查更新，关闭后恢复到 main 分支。切换不会降级。")
        }
        .frame(height: SettingsStyle.rowHeight)
    }
}

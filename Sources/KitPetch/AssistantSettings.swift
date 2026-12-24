import SwiftUI

/// Both controls use whole percentages. The 67% stop is exactly 1 ÷ 1.5.
struct AssistantScaleInput {
    var draft: String?

    static func scale(forPercent percent: Double) -> Double {
        let range = AssistantPreferences.scaleRange
        let rounded = percent.rounded()
        if rounded <= (range.lowerBound * 100).rounded() { return range.lowerBound }
        return min(rounded / 100, range.upperBound)
    }

    func text(for scale: Double) -> String {
        draft ?? "\(Int((scale * 100).rounded()))%"
    }

    // Keep incomplete input local until Return or focus loss. Clearing the
    // draft also restores the current percentage when the input is invalid.
    mutating func commit() -> Double? {
        defer { draft = nil }
        guard var value = draft?.folding(options: .widthInsensitive, locale: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if value.last == "%" {
            value.removeLast()
            value = value.trimmingCharacters(in: .whitespaces)
        }
        guard value.allSatisfy({ ($0.isASCII && $0.isNumber) || $0 == "." }),
              let percent = Double(value), percent.isFinite else { return nil }
        return Self.scale(forPercent: percent)
    }
}

@MainActor
struct AssistantSettings: View {
    @Binding var preferences: AssistantPreferences
    @ViewState private var editing = 0
    @ViewState private var pending: PendingChange?
    @ViewState private var scaleInput = AssistantScaleInput()
    @FocusState private var scaleFocused: Bool

    private struct PendingChange {
        let level: Int
        let index: Int
        let replacement: AssistantAction?
    }

    private var level: Int { preferences.pages.indices.contains(editing) ? editing : 0 }
    private var items: [AssistantAction] { preferences.pages[level] }

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsStyle.groupSpacing) {
            KPGroup {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("显示助手").fontWeight(.medium)
                        Text("拖动圆点可自由放置。贴边时，菜单向屏幕内侧展开。")
                            .font(SettingsStyle.note).foregroundStyle(KP.muted)
                    }
                    Spacer()
                    Toggle("显示助手", isOn: $preferences.enabled).toggleStyle(KPSettingSwitch())
                }.frame(minHeight: SettingsStyle.detailHeight)
                KPDivider()
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("圆点颜色").fontWeight(.medium)
                        Text("仅影响收起时的圆点。")
                            .font(SettingsStyle.note).foregroundStyle(KP.muted)
                    }
                    Spacer()
                    Picker("圆点颜色", selection: $preferences.dotAppearance) {
                        ForEach(Appearance.allCases, id: \.self) { style in Text(style.rawValue).tag(style) }
                    }.pickerStyle(.segmented).settingsPicker(width: 284)
                }.frame(minHeight: SettingsStyle.detailHeight)
                KPDivider()
                scaleRow
                KPDivider()
                HStack {
                    Text("再次展开时").fontWeight(.medium)
                    Spacer()
                    Picker("再次展开时", selection: $preferences.remember) {
                        Text("停在上次使用的层级").tag(true)
                        Text("回到首页").tag(false)
                    }.pickerStyle(.segmented).settingsPicker(width: 284)
                }.frame(minHeight: SettingsStyle.rowHeight)
            }
            VStack(alignment: .leading, spacing: 10) {
                menuHeader
                KPGroup {
                    ForEach(Array(items.enumerated()), id: \.offset) { index, action in
                        if index != 0 { KPDivider() }
                        row(action, at: index)
                    }
                }
                Text(items.contains(.more)
                     ? "点击「编辑下一层」设置子菜单。使用助手时，点击圆心的箭头返回上一层。"
                     : "每层可放 1–6 项。添加「更多」就能创建下一层菜单。")
                    .font(SettingsStyle.note).foregroundStyle(KP.muted).padding(.horizontal, 4)
            }
        }
        .onChange(of: preferences.pages.count) { _, count in
            if editing >= count { editing = 0 }
        }
        .alert("移除「更多」及下级菜单？", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), presenting: pending) { change in
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) { apply(change) }
        } message: { _ in
            Text("下一层及后续所有层级的菜单配置都会删除。")
        }
    }

    private func applyScale(_ scale: Double?) {
        scaleInput.draft = nil
        scaleFocused = false
        if let scale, scale != preferences.scale { preferences.scale = scale }
    }

    private func commitScale() {
        applyScale(scaleInput.commit())
    }

    private var scaleRow: some View {
        let amount = Binding<Double>(get: { preferences.scale }, set: { value in
            applyScale(AssistantScaleInput.scale(forPercent: value * 100))
        })
        let text = Binding<String>(get: { scaleInput.text(for: preferences.scale) },
                                   set: { scaleInput.draft = $0 })
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("整体比例").fontWeight(.medium)
                Text("同步调整圆点和菜单大小。")
                    .font(SettingsStyle.note).foregroundStyle(KP.muted)
            }
            Spacer(minLength: 0)
            Slider(value: amount, in: AssistantPreferences.scaleRange)
                .frame(width: 168)
                .accessibilityLabel("助手整体比例")
                .accessibilityValue(preferences.scale.formatted(.percent.precision(.fractionLength(0))))
            TextField("100%", text: text)
                .textFieldStyle(.roundedBorder).monospacedDigit().multilineTextAlignment(.center)
                .frame(width: 68).focused($scaleFocused)
                .accessibilityLabel("助手比例百分比")
                .help("输入 67 到 150 的百分比，按回车应用，按 Esc 取消。")
                .onSubmit(commitScale)
                .onExitCommand { applyScale(nil) }
                .onChange(of: scaleFocused) { _, focused in
                    if !focused { commitScale() }
                }
                .onDisappear(perform: commitScale)
            Button("恢复默认") { applyScale(1) }
                .controlSize(.small)
                .accessibilityLabel("将助手比例恢复为 100%")
                .disabled(preferences.scale == 1 && scaleInput.draft == nil)
        }.frame(minHeight: SettingsStyle.detailHeight)
    }

    private var menuHeader: some View {
        HStack(spacing: 10) {
            if level > 0 {
                Button { editing = level - 1 } label: {
                    Label("上一层", systemImage: "chevron.left")
                }.buttonStyle(.borderless)
                Divider().frame(height: 14)
            }
            Text(level == 0 ? "首页菜单" : "第 \(level + 1) 层菜单")
                .font(SettingsStyle.section).foregroundStyle(KP.muted).accessibilityAddTraits(.isHeader)
            Text("\(items.count) / \(AssistantPreferences.capacity)")
                .font(SettingsStyle.note).monospacedDigit().foregroundStyle(KP.muted)
            Spacer()
            Menu {
                candidates(replacing: nil)
            } label: {
                Label("添加功能", systemImage: "plus")
            }
            .fixedSize().disabled(items.count >= AssistantPreferences.capacity)
        }.padding(.horizontal, 4)
    }

    private func row(_ action: AssistantAction, at index: Int) -> some View {
        HStack(spacing: 10) {
            Text("\(index + 1)").font(SettingsStyle.note).monospacedDigit().foregroundStyle(KP.muted)
            Menu {
                candidates(replacing: index)
            } label: {
                Label(action.title, systemImage: action.icon)
            }
            .menuStyle(.borderlessButton).fixedSize()
            .help("替换功能").accessibilityLabel("替换\(action.title)")
            Spacer(minLength: 0)
            if action == .more {
                Button { editing = level + 1 } label: {
                    HStack(spacing: 4) {
                        Text("编辑下一层")
                        Image(systemName: "chevron.right").font(.caption)
                    }
                }.buttonStyle(.borderless)
            }
            HStack(spacing: 2) {
                control("chevron.up", "上移\(action.title)", disabled: index == 0) {
                    preferences.move(from: index, to: index - 1, in: level)
                }
                control("chevron.down", "下移\(action.title)", disabled: index == items.count - 1) {
                    preferences.move(from: index, to: index + 1, in: level)
                }
                control("minus.circle", "移除\(action.title)", disabled: items.count == 1) {
                    change(index, to: nil)
                }
            }
        }.frame(minHeight: 48)
    }

    private func control(_ icon: String, _ label: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 14, weight: .medium))
                .frame(width: 32, height: 32).contentShape(Rectangle())
        }
        .buttonStyle(.borderless).foregroundStyle(KP.muted)
        .help(label).accessibilityLabel(label).disabled(disabled).opacity(disabled ? 0.3 : 1)
    }

    private func candidates(replacing index: Int?) -> some View {
        ForEach(AssistantAction.allCases, id: \.self) { action in
            let current = index.map { items.indices.contains($0) && items[$0] == action } ?? false
            Button {
                if let index { change(index, to: action) }
                else { preferences.add(action, at: level) }
            } label: {
                Label(action.title, systemImage: current ? "checkmark" : action.icon)
            }.disabled(items.contains(action))
        }
    }

    private func change(_ index: Int, to replacement: AssistantAction?) {
        guard items.indices.contains(index) else { return }
        let change = PendingChange(level: level, index: index, replacement: replacement)
        if items[index] == .more { pending = change }
        else { apply(change) }
    }

    private func apply(_ change: PendingChange) {
        guard level == change.level, items.indices.contains(change.index) else { return }
        if let action = change.replacement {
            preferences.replace(at: change.index, in: level, with: action)
        } else {
            preferences.remove(at: change.index, in: level)
        }
    }
}

import SwiftUI

@MainActor
struct ClipboardSettings: View {
    @ObservedObject var controller: AppController
    @ObservedObject var keys: HotKeys
    @ObservedObject var store: HistoryStore
    let clipboardNote: String?

    private var prefs: Preferences { controller.prefs }

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsStyle.groupSpacing) {
            SettingsGroup("记录与粘贴") {
                historyRow
                KPDivider()
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("图片自动取字").fontWeight(.medium)
                        Text("在本机识别图片中的文字，保留剪贴板原图。").clipboardNoteStyle()
                    }
                    Spacer()
                    Toggle("图片自动取字", isOn: $controller.prefs.recognizeImages)
                        .toggleStyle(KPSettingSwitch())
                }.padding(.vertical, 8).frame(minHeight: SettingsStyle.detailHeight)
                KPDivider()
                HStack {
                    Text("粘贴方式").fontWeight(.medium)
                    Spacer()
                    Picker("粘贴方式", selection: $controller.prefs.pasteDestination) {
                        Text("到当前活动应用").tag(PasteDestination.activeApp)
                        Text("仅复制到剪贴板").tag(PasteDestination.clipboard)
                    }
                    .pickerStyle(.menu).settingsPicker(width: 184)
                    .help(prefs.pasteDestination == .activeApp
                          ? "文字和图片粘贴到原输入位置。文件只复制，请到目标位置按 ⌘V。"
                          : "仅复制所选内容，之后按 ⌘V 手动粘贴。")
                }.frame(minHeight: SettingsStyle.rowHeight)
            }
            .overlay(alignment: .topTrailing) {
                Button { controller.section = .hotkeys } label: {
                    Label("快捷键", systemImage: "keyboard")
                        .font(SettingsStyle.note).foregroundStyle(KP.muted).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("打开剪贴板 \(keys.label(.history))，纯文本粘贴 \(keys.label(.plainText))")
                .accessibilityLabel("修改剪贴板快捷键")
            }

            RetentionSettings(days: prefs.days) { controller.changeRetention(days: $0) }

            localStorage
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(SettingsStyle.body)
    }

    private var historyRow: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("记录剪贴板历史").fontWeight(.medium)
                if prefs.recording, let clipboardNote {
                    Text(clipboardNote).clipboardNoteStyle()
                } else if !prefs.recording {
                    Text(!prefs.history ? "已关闭，不再保存新复制的内容" : "\(prefs.historyPause.menuTitle)，恢复后只记录新内容")
                        .clipboardNoteStyle()
                }
            }
            Spacer(minLength: 0)
            if prefs.history && prefs.paused {
                Button("恢复记录") { controller.setHistoryPause(.recording) }
            }
            Toggle("记录剪贴板历史", isOn: Binding(get: { prefs.history }, set: {
                var updated = controller.prefs
                updated.history = $0
                updated.historyPause = .recording
                controller.prefs = updated
            })).toggleStyle(KPSettingSwitch())
        }.padding(.vertical, 9).frame(minHeight: SettingsStyle.rowHeight)
        .help("保存文字、图片与录制副本。其他文件和文件夹只记录路径。")
    }

    private var localStorage: some View {
        let usage = store.diskUsage
        return SettingsGroup("本机存储") {
            if let usage {
                usageSummary(usage)
            } else {
                HStack(alignment: .firstTextBaseline) {
                    Text("暂时无法读取本机历史数据库").clipboardNoteStyle()
                    Spacer()
                    storageLimitButton
                }.frame(minHeight: SettingsStyle.rowHeight)
            }
            KPDivider()
            HStack(spacing: 8) {
                Text("历史记录").fontWeight(.medium)
                if usage != nil { Text("\(store.records.count) 条").clipboardNoteStyle() }
                Spacer()
                Button("清空历史记录…", role: .destructive, action: controller.clearHistory)
                    .buttonStyle(.plain).foregroundStyle(.red).fixedSize()
            }.frame(minHeight: SettingsStyle.rowHeight)
        }
    }

    private var storageLimitButton: some View {
        StorageLimitButton(current: prefs.storageLimitMB) { controller.changeStorageLimit(mb: $0) }
    }

    private func usageSummary(_ usage: HistoryStore.DiskUsage) -> some View {
        // The cleanup budget counts payloads and managed recordings, not SQLite's empty pages.
        let bytes = usage.totalBytes - usage.overheadBytes
        let limit = HistoryStore.bytes(forMB: prefs.storageLimitMB) ?? HistoryStore.defaultByteLimit
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("已用 \(size(bytes))").fontWeight(.semibold)
                Text("含索引共占 \(size(usage.totalBytes))").clipboardNoteStyle()
                    .help("索引等占用 \(size(usage.overheadBytes))，不计入存储上限。")
                Spacer()
                storageLimitButton
            }
            ProgressView(value: min(1, Double(bytes) / Double(limit)))
                .progressViewStyle(.linear)
                .accessibilityLabel("历史记录存储用量")
                .accessibilityValue("已用 \(size(bytes))，\(StorageInput.limitTitle(prefs.storageLimitMB))")
                .help("历史清理会删除未另存的录制副本。其他文件只记录路径，原文件不受影响。")
            Text("录制及路径 \(size(usage.fileBytes))　图片 \(size(usage.imageBytes))　文本 \(size(usage.textBytes))")
                .clipboardNoteStyle()
        }
        .monospacedDigit()
        .padding(.vertical, 14)
    }

    private func size(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .binary)
    }
}

private extension View {
    func clipboardNoteStyle() -> some View {
        self.font(SettingsStyle.note).foregroundStyle(KP.muted)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct RetentionScale {
    let marks = [1, 7, 30, 365, 0]

    func day(at fraction: Double) -> Int {
        let clamped = min(1, max(0, fraction))
        return marks[Int((clamped * Double(marks.count - 1)).rounded())]
    }

    /// Preserve the exact old user preference, even between the new presets.
    func position(for days: Int) -> Double {
        let span = Double(marks.count - 1)
        if let index = marks.firstIndex(of: days) { return Double(index) / span }
        guard let upper = marks.firstIndex(where: { $0 > days }), upper > 0 else { return 0 }
        let lo = marks[upper - 1], hi = marks[upper]
        return (Double(upper - 1) + Double(days - lo) / Double(hi - lo)) / span
    }

    func neighbor(of days: Int, forward: Bool) -> Int {
        let position = position(for: days)
        let options = marks.filter { forward ? self.position(for: $0) > position : self.position(for: $0) < position }
        return (forward ? options.first : options.last) ?? days
    }

    static func label(_ day: Int) -> String {
        switch day {
        case 0: return "永久"
        case 7: return "1 周"
        case 30: return "1 个月"
        case 365: return "1 年"
        default: return "\(day) 天"
        }
    }
}

@MainActor
private struct RetentionSettings: View {
    let days: Int
    let select: (Int) -> Void
    @GestureState private var preview: Int?
    @ViewState private var showCustom = false
    @ViewState private var custom = ""
    @FocusState private var focused: Bool

    private let scale = RetentionScale()
    private var displayed: Int { preview ?? days }

    var body: some View {
        SettingsGroup("保留时间") {
            HStack {
                Text(displayed == 0 ? "永久" : "\(displayed) 天")
                    .font(.system(size: 17, weight: .semibold)).monospacedDigit()
                Spacer()
                Button {
                    custom = days == 0 ? "" : String(days)
                    showCustom = true
                } label: {
                    Text("自定义…").frame(width: 70)
                }
                .fixedSize().accessibilityLabel("自定义保留时间")
                .popover(isPresented: $showCustom) { customDays }
            }.frame(minHeight: 50)
            slider.padding(.bottom, 12)
            if displayed == 0 {
                Text("不按时间过期，仍受存储上限和 1 万条记录限制。")
                    .clipboardNoteStyle().padding(.bottom, 12)
            }
        }
    }

    // Moving the thumb only changes the local preview. Commit once at the
    // end, so dragging across a shorter period never deletes anything.
    private var slider: some View {
        GeometryReader { geometry in
            let inset: CGFloat = 16
            let span = max(1, geometry.size.width - inset * 2)
            let position = inset + span * CGFloat(scale.position(for: displayed))
            ZStack(alignment: .topLeading) {
                Capsule().fill(KP.muted.opacity(0.23)).frame(width: span, height: 5).offset(x: inset, y: 12.5)
                Capsule().fill(KP.accent).frame(width: position - inset, height: 5).offset(x: inset, y: 12.5)
                ForEach(scale.marks, id: \.self) { mark in
                    let x = inset + span * CGFloat(scale.position(for: mark))
                    Circle().fill(x < position ? KP.accent : KP.muted.opacity(0.55))
                        .frame(width: 7, height: 7).position(x: x, y: 15)
                    Text(mark == 0 ? "永久" : "\(mark) 天")
                        .font(.system(size: 12, weight: displayed == mark ? .semibold : .regular))
                        .foregroundStyle(displayed == mark ? KP.accent : KP.muted)
                        .fixedSize().position(x: x, y: 39)
                }
                Circle().fill(.white)
                    .overlay(Circle().stroke(KP.accent.opacity(focused ? 0.9 : 0.32), lineWidth: focused ? 2 : 1))
                    .shadow(color: .black.opacity(0.18), radius: 2.5, y: 1)
                    .frame(width: 20, height: 20).position(x: position, y: 15)
            }
            .frame(width: geometry.size.width, height: 51)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($preview) { gesture, value, _ in
                    value = scale.day(at: Double((gesture.location.x - inset) / span))
                }
                .onEnded { gesture in
                    focused = true
                    let selected = scale.day(at: Double((gesture.location.x - inset) / span))
                    commit(selected)
                })
        }
        .frame(height: 51)
        .focusable().focusEffectDisabled().focused($focused)
        .onMoveCommand { direction in
            switch direction {
            case .right, .up: commit(scale.neighbor(of: days, forward: true))
            case .left, .down: commit(scale.neighbor(of: days, forward: false))
            default: break
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("保留时间")
        .accessibilityValue(displayed == 0 ? "永久" : "\(displayed) 天")
        .accessibilityAdjustableAction { direction in
            commit(scale.neighbor(of: days, forward: direction == .increment))
        }
    }

    private func commit(_ next: Int) {
        guard next != days else { return }
        select(next)
    }

    private var customDays: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("自定义保留时间").font(.headline)
            HStack {
                TextField("1–365", text: $custom)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(applyCustom)
                Text("天")
            }
            if validDays == nil {
                Text("请输入 1 至 365 的整数。").clipboardNoteStyle()
            }
            HStack {
                Spacer()
                Button("取消") { showCustom = false }.keyboardShortcut(.cancelAction)
                Button("确定", action: applyCustom)
                    .disabled(validDays == nil)
                    .keyboardShortcut(.defaultAction)
            }
        }.frame(width: 226).padding(16).background(KP.background)
    }

    private var validDays: Int? {
        guard let value = Int(custom.trimmingCharacters(in: .whitespacesAndNewlines)),
              (1...365).contains(value) else { return nil }
        return value
    }

    private func applyCustom() {
        guard let value = validDays else { return }
        showCustom = false
        DispatchQueue.main.async { commit(value) }
    }
}

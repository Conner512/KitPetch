import SwiftUI

/// A confirmation covers a specific set of captures. Two different sets
/// with the same count must not be interchangeable after a modal alert.
struct ComparisonImpact: Equatable {
    private(set) var removed: [UUID: Int] = [:]
    private(set) var shortened: [UUID: Int] = [:]
    var bytes: Int { removed.values.reduce(0, +) }
    var earlierBytes: Int { shortened.values.reduce(0, +) }

    static func capacity(records: [ComparisonRecord], bytes: Int, limit: Int,
                         now: Date = .now) -> Self {
        guard bytes > limit else { return .init() }
        var plan = Self()
        var remaining = bytes
        // Match ComparisonStore.prune, including the order for tied dates.
        for record in records where (record.expiresAt ?? .distantFuture) <= now {
            plan.removed[record.id] = record.bytes
            remaining -= record.bytes
        }
        // The repository always publishes newest first, just as it
        // persists equal timestamps in descending capture ID order.
        for record in records.reversed() {
            guard remaining > limit else { break }
            if plan.removed[record.id] != nil { continue }
            plan.removed[record.id] = record.bytes
            remaining -= record.bytes
        }
        return plan
    }

    static func retention(records: [ComparisonRecord], days: Int, now: Date = .now) -> Self {
        var plan = Self()
        guard days > 0 else { return plan }
        for record in records {
            let newExpiry = record.date.addingTimeInterval(Double(days) * 86_400)
            if newExpiry <= now {
                plan.removed[record.id] = record.bytes
            } else if newExpiry < (record.expiresAt ?? .distantFuture) {
                plan.shortened[record.id] = record.bytes
            }
        }
        return plan
    }

    static func size(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .binary)
    }
}

extension AppController {
    @discardableResult
    func updateComparisonPreferences(_ updated: Preferences, confirm: ((String, String) -> Bool)? = nil) -> Bool {
        guard updated != prefs else { return true }
        guard confirmComparisonLimit(updated, confirm: confirm) else { return false }
        prefs = updated
        return true
    }

    /// Also used before a clipboard budget change, while the clipboard's
    /// original deletion plan is still pending.
    func confirmComparisonLimit(_ updated: Preferences, confirm: ((String, String) -> Bool)? = nil) -> Bool {
        let mb = updated.comparison.limitMB(updated)
        guard mb < prefs.comparison.limitMB(prefs) else { return true }
        guard let limit = HistoryStore.bytes(forMB: mb) else { return false }
        guard !comparisons.loading, comparisons.pendingBytes == 0 else {
            toast("正在更新对照缓存，请稍后重试。", warning: true)
            return false
        }
        guard comparisons.bytes > limit else { return true }
        let current = prefs
        func preview() -> ComparisonImpact {
            .capacity(records: comparisons.records, bytes: comparisons.bytes, limit: limit)
        }
        let plan = preview()
        guard !plan.removed.isEmpty else { return true }
        let message = "对照缓存的上限将降至 \(StorageInput.label(mb))，需清理 \(plan.removed.count) 张较早的截图（约 \(ComparisonImpact.size(plan.bytes))）。删除后无法恢复。"
        let title = "清理对照缓存并更改上限？"
        let accepted = confirm?(title, message) ?? inform(title, message, button: "清理并应用",
                                                        secondary: "取消", destructive: true)
        guard accepted else { return false }
        guard !comparisons.loading, comparisons.pendingBytes == 0, current == prefs, plan == preview() else {
            toast("对照缓存或设置已变化，请重新确认。", warning: true)
            return false
        }
        return true
    }

    fileprivate func applyComparisonRetention() {
        let days = prefs.comparison.days(prefs)
        let records = comparisons.records
        guard !records.isEmpty, !comparisons.loading, comparisons.pendingBytes == 0 else { return }
        let plan = ComparisonImpact.retention(records: records, days: days)
        var message = days == 0
            ? "现有 \(records.count) 张截图将不再按时间清理，仍受容量上限限制。"
            : "现有 \(records.count) 张截图将从各自的截图时间起保留 \(days) 天。"
        if !plan.shortened.isEmpty {
            message += "其中 \(plan.shortened.count) 张（约 \(ComparisonImpact.size(plan.earlierBytes))）将提前到期。"
        }
        if !plan.removed.isEmpty {
            message += "将立即删除 \(plan.removed.count) 张（约 \(ComparisonImpact.size(plan.bytes))），无法恢复。"
        }
        guard inform("将保留时间应用到已有截图？", message, button: plan.removed.isEmpty ? "应用" : "删除并应用",
                     secondary: "取消", destructive: !plan.removed.isEmpty || !plan.shortened.isEmpty) else { return }
        guard !comparisons.loading, comparisons.pendingBytes == 0,
              records == comparisons.records, prefs.comparison.days(prefs) == days,
              plan == .retention(records: records, days: days) else {
            toast("对照缓存或设置已变化，请重新确认。", warning: true)
            return
        }
        comparisons.applyRetention(days: days)
    }

    fileprivate func clearComparisonCache() {
        let cache = comparisons
        let count = cache.records.count
        let size = ComparisonImpact.size(cache.bytes)
        let message = "将关闭对照窗口、取消待写入的截图，并删除本机对照缓存中的 \(count) 张截图、缩略图和索引（约 \(size)）。剪贴板历史和已另存的文件不受影响。此操作无法撤销。"
        guard inform("清空对照缓存？", message, button: "清空对照缓存", secondary: "取消",
                     destructive: true) else { return }
        cache.clear()
    }
}

@MainActor
struct ComparisonSettings: View {
    @ObservedObject var controller: AppController
    @ObservedObject var usage: ComparisonService
    @ObservedObject var store: HistoryStore
    @ViewState private var editingDays = false
    @ViewState private var editingLimit = false
    @ViewState private var pickerRevision = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var prefs: Preferences { controller.prefs }
    private var policy: ComparisonPolicy { prefs.comparison }
    private var days: Int { policy.days(prefs) }
    private var limitMB: Int { policy.limitMB(prefs) }
    private var hasCache: Bool { usage.bytes > 0 || usage.pendingBytes > 0 || !usage.records.isEmpty }

    var body: some View {
        SettingsGroup("截图对照") {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("启用截图对照").fontWeight(.medium)
                    note("点按截图浮窗的分屏图标，或右键选择「截图对照」。编辑前的原图单独保存在本机，清空剪贴板不会移除。")
                    if policy.enabled && !prefs.showPreview {
                        note("请开启「显示悬浮预览」以使用对照入口。")
                    }
                }
                Spacer(minLength: 0)
                Toggle("启用截图对照", isOn: Binding(get: { policy.enabled }, set: { value in
                    var next = controller.prefs
                    next.comparison.enabled = value
                    controller.updateComparisonPreferences(next)
                })).toggleStyle(KPSettingSwitch())
            }.padding(.vertical, 9).frame(minHeight: SettingsStyle.detailHeight)

            if policy.enabled {
                KPDivider()
                savingRule
                if policy.savingRule == .custom {
                    KPDivider()
                    retention
                    KPDivider()
                    storage
                }
            } else if hasCache {
                KPDivider()
                storage
            }
            if let notice = usage.notice {
                note(notice).padding(.bottom, 12)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: policy.savingRule)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(SettingsStyle.note).foregroundStyle(KP.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var savingRule: some View {
        HStack(spacing: 12) {
            Text("截图保存规则").fontWeight(.medium)
            Spacer()
            Picker("截图保存规则", selection: Binding(get: { policy.savingRule }, set: { rule in
                // A native segmented control can issue its action during a
                // SwiftUI update. Run any modal confirmation on the next turn.
                DispatchQueue.main.async {
                    var next = controller.prefs
                    guard next.comparison.enabled, next.comparison.savingRule != rule else { return }
                    next.comparison = next.comparison.selecting(rule, in: next)
                    if !controller.updateComparisonPreferences(next) {
                        // Discard the tentative native selection on cancellation.
                        pickerRevision &+= 1
                    }
                }
            })) {
                Text("跟随系统").tag(ComparisonPolicy.SavingRule.system)
                Text("自定义").tag(ComparisonPolicy.SavingRule.custom)
            }
            .pickerStyle(.segmented).settingsPicker(width: 208)
            .id(pickerRevision)
        }
        .frame(minHeight: SettingsStyle.rowHeight)
        .contentShape(Rectangle())
        .help(prefs.autoCopy
              ? "跟随系统时，使用剪贴板的保留时间和容量上限，两类缓存独立清理。"
              : "关闭自动复制不影响截图对照。截图默认保留 1 天，可在「截图对照」中调整。")
        .contextMenu {
            if hasCache {
                Button("清空对照缓存…", role: .destructive, action: controller.clearComparisonCache)
                    .disabled(usage.loading)
            }
        }
    }

    private var retention: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                Text("新截图保留时间").fontWeight(.medium)
                Spacer()
                Button("应用到已有截图…", action: controller.applyComparisonRetention)
                    .disabled(usage.records.isEmpty || usage.loading || usage.pendingBytes > 0)
                    .fixedSize()
                Button { editingDays = true } label: {
                    let label = days == 0 ? "永久" : "\(days) 天"
                    Text(label)
                        .monospacedDigit().frame(minWidth: 84)
                }
                .fixedSize().accessibilityLabel("修改截图对照保留时间")
                .accessibilityValue(days == 0 ? "永久" : "\(days) 天")
                .popover(isPresented: $editingDays) {
                    ComparisonRuleEditor(isDuration: true, value: days) { value in
                        change(\.customDays, to: value)
                    }
                }
            }
            if policy.customDays != nil {
                note("仅影响新截图。已有截图保留原到期时间。")
            } else if prefs.autoCopy {
                note("跟随剪贴板的保留时间。已有截图保留原到期时间。")
            } else {
                note("关闭自动复制不影响截图对照。截图默认保留 1 天，可在「截图对照」中调整。")
            }
        }.padding(.vertical, 10)
    }

    private var storage: some View {
        let limit = HistoryStore.bytes(forMB: limitMB) ?? HistoryStore.defaultByteLimit
        let clipboard = store.diskUsage.map { Int($0.totalBytes) }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("对照缓存").fontWeight(.medium)
                if usage.loading { note("正在统计…") }
                else if usage.pendingBytes > 0 { note("正在保存…") }
                else { note("\(usage.records.count) 张 · 已用 \(ComparisonImpact.size(usage.bytes))") }
                Spacer(minLength: 0)
                if policy.enabled {
                    Button { editingLimit = true } label: {
                        Text(StorageInput.limitTitle(limitMB))
                            .font(SettingsStyle.note).fontWeight(.medium)
                            .foregroundStyle(KP.accent).fixedSize()
                            .frame(minHeight: 24).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(usage.loading)
                    .accessibilityLabel("修改对照缓存上限")
                    .accessibilityValue(StorageInput.label(limitMB))
                    .help("点按调整对照缓存上限。超过上限时先清理最早的截图。")
                    .popover(isPresented: $editingLimit) {
                        ComparisonRuleEditor(isDuration: false, value: limitMB) { value in
                            change(\.customLimitMB, to: value)
                        }
                    }
                }
            }
            if policy.enabled {
                ProgressView(value: min(1, Double(usage.bytes) / Double(limit)))
                    .progressViewStyle(.linear).accessibilityLabel("对照缓存用量")
                    .accessibilityValue("已用 \(ComparisonImpact.size(usage.bytes))，\(StorageInput.limitTitle(limitMB))")
            }
            HStack(spacing: 8) {
                if let clipboard, !usage.loading {
                    note("剪贴板 \(ComparisonImpact.size(clipboard))　合计 \(ComparisonImpact.size(clipboard + usage.bytes))")
                } else if clipboard == nil { note("剪贴板用量暂不可用") }
                Spacer(minLength: 0)
                Button("清空对照缓存…", role: .destructive, action: controller.clearComparisonCache)
                    .buttonStyle(.plain).foregroundStyle(.red).fixedSize()
                    .disabled(usage.loading || !hasCache)
            }
            if !policy.enabled {
                note("已停止留存新截图。已有截图按原期限到期，也可手动清空。")
            } else if prefs.autoCopy && policy.customLimitMB == nil {
                note("对照缓存与剪贴板上限相同，各自计算用量，分别清理。")
            } else {
                note("对照缓存单独计算用量，超限时先清理最早的截图。")
            }
        }
        .monospacedDigit().padding(.vertical, 12)
    }

    private func change(_ key: WritableKeyPath<ComparisonPolicy, Int?>, to value: Int) {
        var next = controller.prefs
        guard next.comparison.enabled, next.comparison.savingRule == .custom else { return }
        next.comparison[keyPath: key] = value
        controller.updateComparisonPreferences(next)
    }
}

private struct ComparisonRuleEditor: View {
    let isDuration: Bool
    let value: Int
    let commit: (Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var text: String
    @ViewState private var unit: StorageInput.Unit
    @ViewState private var forever: Bool
    @FocusState private var focused: Bool

    init(isDuration: Bool, value: Int, commit: @escaping (Int) -> Void) {
        self.isDuration = isDuration
        self.value = value
        self.commit = commit
        let useGB = !isDuration && value >= 1024 && value.isMultiple(of: 1024)
        _unit = ViewState(initialValue: useGB ? .gb : .mb)
        _text = ViewState(initialValue: String(useGB ? value / 1024 : max(value, 1)))
        _forever = ViewState(initialValue: isDuration && value == 0)
    }

    private var proposed: Int? {
        if !isDuration { return StorageInput.parse(text, unit: unit) }
        if forever { return 0 }
        let number = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard number.allSatisfy({ $0.isASCII && $0.isNumber }), let days = Int(number),
              (1...365).contains(days) else { return nil }
        return days
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(isDuration ? "新截图保留时间" : "对照缓存上限").font(SettingsStyle.section)
            HStack {
                TextField(isDuration ? "1–365" : "正整数", text: $text)
                    .textFieldStyle(.roundedBorder).disabled(forever)
                    .focused($focused).onSubmit(submit)
                if isDuration {
                    Picker("期限", selection: $forever) {
                        Text("天").tag(false)
                        Text("永久").tag(true)
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 108)
                } else {
                    Picker("单位", selection: $unit) {
                        ForEach(StorageInput.Unit.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 108)
                }
            }
            Text(explanation).font(SettingsStyle.note)
                .foregroundStyle(proposed == nil ? Color.red : KP.muted)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("应用", action: submit).disabled(proposed == nil || proposed == value)
                    .keyboardShortcut(.defaultAction)
            }
        }.frame(width: 300).padding(18).onAppear { focused = !forever }
    }

    private var explanation: String {
        if proposed == nil { return isDuration ? "请输入 1 至 365 的整数。" : "请输入有效的正整数。" }
        return isDuration ? "仅影响新截图，已有截图可单独应用新期限。" : "1 GB = 1024 MB。需要清理对照缓存时会先确认。"
    }

    private func submit() {
        guard let proposed, proposed != value else { return }
        dismiss()
        DispatchQueue.main.async { commit(proposed) }
    }
}

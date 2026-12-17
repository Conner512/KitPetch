import SwiftUI

/// Limits use the existing binary byte budget, separately from SQLite overhead.
enum StorageInput {
    enum Unit: String, CaseIterable {
        case mb = "MB", gb = "GB"
        var multiplier: Int { self == .mb ? 1 : 1024 }
    }

    static func parse(_ text: String, unit: Unit) -> Int? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.allSatisfy({ $0.isASCII && $0.isNumber }),
              let n = Int(value), n > 0, n <= HistoryStore.validLimitMB.upperBound / unit.multiplier
        else { return nil }
        let mb = n * unit.multiplier
        return HistoryStore.validLimitMB.contains(mb) ? mb : nil
    }

    static func label(_ mb: Int) -> String {
        mb >= 1024 && mb % 1024 == 0 ? "\(mb / 1024) GB" : "\(mb) MB"
    }

    static func limitTitle(_ mb: Int) -> String { "上限 \(label(mb))" }
}

struct StorageLimitButton: View {
    let current: Int
    let change: (Int) -> Void
    @ViewState private var showingInput = false

    var body: some View {
        Button { showingInput = true } label: {
            Text(StorageInput.limitTitle(current))
                .font(SettingsStyle.note).fontWeight(.medium).monospacedDigit()
                .foregroundStyle(KP.accent).fixedSize()
                .frame(minHeight: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("自定义存储上限")
        .accessibilityValue(StorageInput.label(current))
        .help("点按调整存储上限。上限包括文字、图片、录制副本和文件路径。超过上限时优先清理较早的记录。")
        .popover(isPresented: $showingInput) {
            StorageLimitEditor(current: current) { value in
                showingInput = false
                // Close the popover before asking the user to confirm a purge.
                if let value { DispatchQueue.main.async { change(value) } }
            }
        }
    }
}

struct StorageLimitEditor: View {
    let current: Int
    let finish: (Int?) -> Void
    @ViewState private var value: String
    @ViewState private var unit: StorageInput.Unit
    @FocusState private var focused: Bool

    init(current: Int, finish: @escaping (Int?) -> Void) {
        self.current = current
        self.finish = finish
        let u: StorageInput.Unit = current >= 1024 && current % 1024 == 0 ? .gb : .mb
        _unit = ViewState(initialValue: u)
        _value = ViewState(initialValue: String(current / u.multiplier))
    }

    private var proposed: Int? { StorageInput.parse(value, unit: unit) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("自定义存储上限").font(SettingsStyle.section)
            HStack(spacing: 10) {
                TextField("输入正整数", text: $value).focused($focused).textFieldStyle(.roundedBorder)
                    .accessibilityLabel("存储上限数值").onSubmit(submit)
                Picker("单位", selection: $unit) {
                    ForEach(StorageInput.Unit.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 104)
            }
            Text(proposed != nil ? "1 GB = 1024 MB。若需清理历史，应用前会请你确认。" : "请输入有效的正整数。")
                .font(SettingsStyle.note).foregroundStyle(proposed == nil ? Color.red : KP.muted)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("恢复默认") {
                    unit = .mb
                    value = String(HistoryStore.defaultLimitMB)
                }.buttonStyle(.plain).foregroundStyle(KP.accent)
                Spacer()
                Button("取消") { finish(nil) }.keyboardShortcut(.cancelAction)
                Button("应用", action: submit).disabled(proposed == nil || proposed == current)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .frame(width: 288, alignment: .leading).padding(18)
        .onAppear { focused = true }
    }

    private func submit() {
        guard let proposed, proposed != current else { return }
        finish(proposed)
    }
}

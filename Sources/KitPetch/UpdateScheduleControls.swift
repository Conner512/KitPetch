import SwiftUI

/// Keep the frequency, time and switch in the same settings row.
struct UpdateScheduleControls: View {
    @ObservedObject var updates: AppUpdates
    private var schedule: Binding<UpdateSchedule> {
        Binding(get: { updates.schedule }, set: { updates.setSchedule($0) })
    }

    var body: some View {
        HStack(spacing: 10) {
            if updates.automatic {
                Picker("检查频次", selection: schedule.frequency) {
                    ForEach(UpdateSchedule.Frequency.allCases, id: \.self) { kind in
                        Text(kind.title).tag(kind)
                    }
                }
                .settingsPicker(width: 92)
                if updates.schedule.usesClock {
                    if updates.schedule.frequency == .weekly {
                        Picker("检查日期", selection: schedule.weekday) {
                            ForEach([2, 3, 4, 5, 6, 7, 1], id: \.self) { day in
                                Text(["周日", "周一", "周二", "周三", "周四", "周五", "周六"][day - 1]).tag(day)
                            }
                        }
                        .settingsPicker(width: 82)
                    }
                    DatePicker("检查时间", selection: schedule.pickerTime, displayedComponents: .hourAndMinute)
                        .datePickerStyle(.field).labelsHidden().fixedSize()
                        .environment(\.timeZone, .gmt)
                } else {
                    Stepper(value: Binding(get: { updates.intervalHours }, set: updates.setIntervalHours),
                            in: 1...24) {
                        Text("\(updates.intervalHours) 小时").monospacedDigit()
                    }
                    .fixedSize()
                    .accessibilityLabel("检查间隔")
                }
            }
            Toggle("自动检查更新", isOn: Binding(get: { updates.automatic }, set: updates.setAutomatic))
                .toggleStyle(KPSettingSwitch())
                .padding(.leading, 4)
        }
        .disabled(updates.unavailable != nil)
    }
}

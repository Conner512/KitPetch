import Foundation

/// Sparkle owns interval checks. A wall-clock schedule instead matches a
/// local hour and minute, including days that are not 24 hours long.
struct UpdateSchedule: Codable, Equatable {
    enum Frequency: String, Codable, CaseIterable {
        case interval, daily, weekly

        var title: String {
            switch self {
            case .interval: "每隔"
            case .daily: "每天"
            case .weekly: "每周"
            }
        }
    }

    var frequency = Frequency.interval
    var minuteOfDay = 9 * 60
    var weekday = 2 // Calendar weekday 1 is Sunday.
    var valid: Bool { (0..<1440).contains(minuteOfDay) && (1...7).contains(weekday) }
    var usesClock: Bool { frequency != .interval }

    // The picker uses a fixed day in UTC as a time-only editor. This
    // prevents a calendar's spring-forward gap from changing the input.
    var pickerTime: Date {
        get { Date(timeIntervalSinceReferenceDate: TimeInterval(minuteOfDay * 60)) }
        set {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .gmt
            minuteOfDay = calendar.component(.hour, from: newValue) * 60 + calendar.component(.minute, from: newValue)
        }
    }

    func next(after date: Date, calendar: Calendar = .current) -> Date? {
        guard valid, usesClock else { return nil }
        let components = DateComponents(hour: minuteOfDay / 60, minute: minuteOfDay % 60, second: 0,
                                        weekday: frequency == .weekly ? weekday : nil)
        return calendar.nextDate(after: date, matching: components,
                                 matchingPolicy: .nextTime, repeatedTimePolicy: .first)
    }
}

/// Persist only the custom clock. Native intervals and their on/off state
/// continue to use Sparkle's own settings, including preferences from upgrades.
struct UpdateClock: Codable, Equatable {
    private static let key = "updates.clock.v1"
    let schedule: UpdateSchedule
    let enabled: Bool
    private(set) var anchor: Date

    static func load(from defaults: UserDefaults) -> Self? {
        guard let data = defaults.data(forKey: key),
              let clock = try? JSONDecoder().decode(Self.self, from: data),
              clock.schedule.valid, clock.schedule.usesClock else { return nil }
        return clock
    }

    func save(to defaults: UserDefaults) {
        if schedule.usesClock {
            defaults.set(try? JSONEncoder().encode(self), forKey: Self.key)
        } else {
            defaults.removeObject(forKey: Self.key)
        }
    }

    /// Commit a due slot before starting the probe. A wake notification and
    /// a delayed timer can arrive together, even after several missed days.
    mutating func advance(now: Date, lastCheck: Date?, calendar: Calendar = .current)
        -> (due: Bool, next: Date?) {
        guard enabled, schedule.usesClock else { return (false, nil) }
        if anchor > now { anchor = now }
        let baseline = lastCheck.flatMap { $0 <= now ? max($0, anchor) : nil } ?? anchor
        guard let next = schedule.next(after: baseline, calendar: calendar) else { return (false, nil) }
        guard next <= now else { return (false, next) }
        anchor = now
        return (true, schedule.next(after: now, calendar: calendar))
    }
}

import Foundation

/// When scheduled runs fall: the wall-clock time, repeat and time zone. The engine's schedule gate and the
/// upcoming-run preview both use it, so the preview shows the times the engine actually uses.
struct ScheduleRule: Sendable, Equatable {
    let timeZone: TimeZone
    let hour: Int
    let minute: Int
    let cadence: ScheduleCadence
    let weekday: ScheduleWeekday

    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    func isEligible(_ day: Date) -> Bool {
        let weekday = calendar.component(.weekday, from: day)
        return cadence == .daily
            || (cadence == .weekdays && (2...6).contains(weekday))
            || (cadence == .weekly && self.weekday.rawValue == weekday)
    }

    /// The run time on `day`. When the clocks skip the time, it moves to the next time that exists.
    func slot(on day: Date) -> Date? {
        let calendar = calendar
        guard let slot = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day,
                                       matchingPolicy: .nextTime, direction: .forward),
              calendar.isDate(slot, inSameDayAs: day) else { return nil }
        return slot
    }

    /// The most recent scheduled time at or before `now`, whether or not it ran.
    func latestSlot(atOrBefore now: Date) -> Date? {
        let calendar = calendar
        let today = calendar.startOfDay(for: now)
        for offset in 0...7 {
            guard let day = calendar.date(byAdding: .day, value: -offset, to: today),
                  let slot = slot(on: day), slot <= now, isEligible(day) else { continue }
            return slot
        }
        return nil
    }

    /// The first scheduled time after `now`, whether or not a run has claimed its date yet.
    func nextSlot(after now: Date) -> Date? {
        let calendar = calendar
        let today = calendar.startOfDay(for: now)
        for offset in 0...8 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: today),
                  let slot = slot(on: day), slot > now, isEligible(day) else { continue }
            return slot
        }
        return nil
    }

    func localDate(of date: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
    }
}

extension EngineConfiguration {
    var scheduleRule: ScheduleRule {
        ScheduleRule(timeZone: timeZone, hour: hour, minute: minute, cadence: cadence, weekday: weekday)
    }
}

/// What the schedule will do next, explained for people: the next run, and anything that moves, skips or holds a run.
/// It follows the same rules as the schedule monitor and changes nothing.
public struct ScheduleRunPreview: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case off
        /// The schedule is on but can't run, for example a Packages-only schedule with no package manager.
        case unavailable
        case scheduled
    }

    public enum Adjustment: Equatable, Sendable {
        /// The current scheduled time is less than 30 minutes ago and hasn't run: it starts at the next check.
        case startingNow(scheduledAt: Date)
        /// A run was missed while the Mac was asleep, off or locked; it starts once someone is back.
        case missedRunWaiting(scheduledAt: Date)
        /// A missed run is skipped because the next run is less than two hours away and covers it.
        case missedRunCovered(scheduledAt: Date, by: Date)
        /// Missed runs only remind, so a missed run waits for you to start it.
        case missedRunReminder(scheduledAt: Date)
        /// The schedule was set after today's time passed, so that time doesn't start a run.
        case setAfterTime(scheduledAt: Date)
        /// Today's run already happened.
        case alreadyRan(scheduledAt: Date)
        /// The clocks skip the scheduled time that day, so the run moves to the next time that exists.
        case clockSkipsTime(runsAt: Date)
        /// The clocks repeat the scheduled time that day; the run happens once, the first time.
        case clockRepeatsTime(runsAt: Date)
        /// The schedule's time zone isn't this Mac's, so the run is at a different local time.
        case otherTimeZone(runsAt: Date)
        /// Without background updates, the app must be open for a run to start.
        case needsAppOpen
    }

    public let state: State
    public let nextRun: Date?
    /// The scheduled runs after `nextRun`.
    public let laterRuns: [Date]
    public let adjustments: [Adjustment]
    /// The schedule's own time zone, for showing scheduled times.
    public let scheduleTimeZone: TimeZone

    /// - Parameters:
    ///   - lastRunDate: The schedule's local date (yyyy-MM-dd) of the last scheduled run that started.
    ///   - scheduleChangedAt: When the saved schedule last changed. Times that passed before it don't start a run.
    ///   - localTimeZone: This Mac's time zone.
    public init(settings: EngineSettings, now: Date, lastRunDate: String?, scheduleChangedAt: Date?,
                localTimeZone: TimeZone = .current, hasPackageManagers: Bool, runsInBackground: Bool,
                laterRunCount: Int = 2) {
        let zone = TimeZone(identifier: settings.timezone)
        scheduleTimeZone = zone ?? localTimeZone
        guard settings.automaticRuns, let zone, settings.validationErrors().isEmpty,
              settings.scheduleScope != .brew || hasPackageManagers else {
            state = settings.automaticRuns ? .unavailable : .off
            nextRun = nil
            laterRuns = []
            adjustments = []
            return
        }
        let rule = ScheduleRule(timeZone: zone, hour: settings.hour, minute: settings.minute,
                                cadence: settings.cadence, weekday: settings.weekday)
        var adjustments: [Adjustment] = []
        let upcoming = Self.upcoming(rule, after: now, count: laterRunCount + 1)
        var next = upcoming.first
        var later = Array(upcoming.dropFirst())

        // Mirrors the schedule monitor: a run within 30 minutes of its time starts; an older one is caught up,
        // covered by the next run or only reminded about.
        if let latest = rule.latestSlot(atOrBefore: now) {
            let calendar = rule.calendar
            let alreadyRan = lastRunDate.map { rule.localDate(of: latest) <= $0 } ?? false
            let predates = scheduleChangedAt.map { $0 <= latest } ?? true
            if alreadyRan {
                if calendar.isDate(latest, inSameDayAs: now) { adjustments.append(.alreadyRan(scheduledAt: latest)) }
            } else if !predates {
                if calendar.isDate(latest, inSameDayAs: now) { adjustments.append(.setAfterTime(scheduledAt: latest)) }
            } else if now.timeIntervalSince(latest) < ScheduleReminder.window {
                adjustments.append(.startingNow(scheduledAt: latest))
                later = Array(upcoming.prefix(laterRunCount))
                next = latest
            } else if !settings.catchUpMissedRuns {
                adjustments.append(.missedRunReminder(scheduledAt: latest))
            } else if let upcoming = next, upcoming.timeIntervalSince(now) < ScheduleReminder.catchUpLead {
                adjustments.append(.missedRunCovered(scheduledAt: latest, by: upcoming))
            } else {
                adjustments.append(.missedRunWaiting(scheduledAt: latest))
            }
        }

        if let next {
            let calendar = rule.calendar
            let parts = calendar.dateComponents([.hour, .minute], from: next)
            let repeated = [next.addingTimeInterval(-3600), next.addingTimeInterval(3600)].contains {
                calendar.dateComponents([.hour, .minute], from: $0) == parts
            }
            if parts.hour != settings.hour || parts.minute != settings.minute {
                adjustments.append(.clockSkipsTime(runsAt: next))
            } else if repeated {
                adjustments.append(.clockRepeatsTime(runsAt: next))
            }
            if zone.secondsFromGMT(for: next) != localTimeZone.secondsFromGMT(for: next) {
                adjustments.append(.otherTimeZone(runsAt: next))
            }
            if !runsInBackground { adjustments.append(.needsAppOpen) }
        }

        state = .scheduled
        nextRun = next
        laterRuns = later
        self.adjustments = adjustments
    }

    private static func upcoming(_ rule: ScheduleRule, after now: Date, count: Int) -> [Date] {
        var runs: [Date] = []
        var cursor = now
        while runs.count < count, let slot = rule.nextSlot(after: cursor) {
            runs.append(slot)
            cursor = slot
        }
        return runs
    }
}

// MARK: - Copy

extension ScheduleRunPreview {
    /// The headline, such as "Next run: Tomorrow at 8:00 AM".
    public func title(now: Date) -> String {
        switch state {
        case .off: return "Scheduled updates are off"
        case .unavailable: return "Scheduled updates can’t run"
        case .scheduled:
            if adjustments.contains(where: { if case .startingNow = $0 { true } else { false } }) {
                return "Next run: Starting now"
            }
            guard let nextRun else { return "No upcoming run" }
            return "Next run: " + describe(nextRun, now: now)
        }
    }

    /// One line per adjustment, in the order they apply.
    public func notes(now: Date, appName: String, localTimeZone: TimeZone = .current) -> [String] {
        switch state {
        case .off:
            return ["Turn on “Run scheduled updates” to choose when \(appName) updates your apps."]
        case .unavailable:
            return ["Choose a valid time and time zone, and switch the schedule to Apps if no package manager is installed."]
        case .scheduled:
            return adjustments.map { note(for: $0, now: now, appName: appName, localTimeZone: localTimeZone) }
        }
    }

    /// The runs after the next one, such as "Then Wed, Dec 9 and Thu, Dec 10".
    public func laterSummary() -> String? {
        guard !laterRuns.isEmpty else { return nil }
        let days = laterRuns.map { $0.formatted(dayFormat) }
        return "Then " + ListFormatter.localizedString(byJoining: days)
    }

    private func note(for adjustment: Adjustment, now: Date, appName: String, localTimeZone: TimeZone) -> String {
        switch adjustment {
        case .startingNow(let slot):
            return "The \(time(slot)) run hasn’t started yet. It starts within a minute while \(appName) can run."
        case .missedRunWaiting(let slot):
            return "The run for \(describe(slot, now: now, midSentence: true)) was missed. It starts once your Mac is awake and unlocked."
        case .missedRunCovered(let slot, let next):
            return "The missed run for \(describe(slot, now: now, midSentence: true)) is skipped because the \(time(next)) run is less than two hours away."
        case .missedRunReminder(let slot):
            return "The run for \(describe(slot, now: now, midSentence: true)) was missed. \(appName) reminds you when updates are ready instead of starting it."
        case .setAfterTime(let slot):
            return "Today’s \(time(slot)) had passed when the schedule changed, so the first run is the next scheduled time."
        case .alreadyRan(let slot):
            return "Today’s \(time(slot)) run already started."
        case .clockSkipsTime(let next):
            return "Clocks change that day and skip the scheduled time, so the run starts at \(time(next))."
        case .clockRepeatsTime(let next):
            return "Clocks change that day and repeat \(time(next)). The run happens once, the first time."
        case .otherTimeZone(let next):
            var style = Date.FormatStyle(date: .omitted, time: .shortened)
            style.timeZone = localTimeZone
            return "That’s \(next.formatted(style)) in this Mac’s time zone."
        case .needsAppOpen:
            return "Keep \(appName) open at that time, or turn on background updates below."
        }
    }

    private var dayFormat: Date.FormatStyle {
        var style = Date.FormatStyle().weekday(.abbreviated).month(.abbreviated).day()
        style.timeZone = scheduleTimeZone
        return style
    }

    private func time(_ date: Date) -> String {
        var style = Date.FormatStyle(date: .omitted, time: .shortened)
        style.timeZone = scheduleTimeZone
        return date.formatted(style)
    }

    /// "Today at 8:00 AM", "Tomorrow at 8:00 AM" or "Mon, Dec 14 at 8:00 AM", in the schedule's time zone.
    private func describe(_ date: Date, now: Date, midSentence: Bool = false) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = scheduleTimeZone
        let day: String
        if calendar.isDate(date, inSameDayAs: now) {
            day = "Today"
        } else if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(date, inSameDayAs: tomorrow) {
            day = "Tomorrow"
        } else if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            day = "Yesterday"
        } else {
            day = date.formatted(dayFormat)
        }
        let relative = ["Today", "Tomorrow", "Yesterday"].contains(day)
        return "\(midSentence && relative ? day.lowercased() : day) at \(time(date))"
    }
}

extension EngineClient {
    /// Previews the schedule in `settings` against this client's run state. `pendingChange` is true while `settings`
    /// hasn't been saved yet; saving counts as a schedule change now.
    public nonisolated func scheduleRunPreview(for settings: EngineSettings, pendingChange: Bool = false,
                                               hasPackageManagers: Bool, runsInBackground: Bool,
                                               now: Date = Date()) -> ScheduleRunPreview {
        let changed = pendingChange ? now
            : try? configURL.resolvingSymlinksInPath().resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        return ScheduleRunPreview(settings: settings, now: now,
                                  lastRunDate: NativeState(directory: stateDirectory).lastScheduledRunDate(),
                                  scheduleChangedAt: changed, hasPackageManagers: hasPackageManagers,
                                  runsInBackground: runsInBackground)
    }
}

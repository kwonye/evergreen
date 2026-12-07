import CoreGraphics
import Foundation

public struct ScheduleReminder: Codable, Equatable, Sendable {
    public let scheduledAt: Date
    public let checkedAt: Date
    public let scope: ScheduleScope
    public let updateCount: Int

    static let window: TimeInterval = 30 * 60
    static let recheckInterval: TimeInterval = 15 * 60
    /// A missed run doesn't start when the next scheduled run is this close; that run covers it.
    static let catchUpLead: TimeInterval = 2 * 60 * 60
}

/// Whether someone is at the Mac: the signed-in session is on screen and unlocked, and the display is awake.
/// A Mac at the lock screen, or awake for maintenance with its lid closed, doesn't count.
public enum UserPresence {
    public static func isAtMac() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session["kCGSSessionOnConsoleKey"] as? Bool == true,
              session["CGSSessionScreenIsLocked"] as? Bool != true else { return false }
        return CGDisplayIsAsleep(CGMainDisplayID()) == 0
    }
}

public struct ScheduleTick: Sendable {
    public let outcome: RunOutcome?
    public let reminder: ScheduleReminder?
    public let shouldNotify: Bool

    init(outcome: RunOutcome? = nil, reminder: ScheduleReminder? = nil, shouldNotify: Bool = false) {
        self.outcome = outcome
        self.reminder = reminder
        self.shouldNotify = shouldNotify
    }
}

extension EngineClient {
    public func scheduleNeedsService() throws -> Bool {
        let config = try EngineConfiguration(url: configURL)
        let state = NativeState(directory: stateDirectory)
        let now = Date()
        guard config.automaticRuns, config.scheduleScope != .brew || Self.hasPackageManagers,
              let slot = try state.latestScheduleSlot(at: now, config: config) else { return false }
        if startsRun(for: slot, at: now, state: state, config: config, isPresent: UserPresence.isAtMac) { return true }
        if config.catchUpMissedRuns { return false }
        guard let previous = try state.scheduleReminder(), previous.scheduledAt == slot, previous.scope == config.scheduleScope else {
            return configurationPredates(slot)
        }
        return now.timeIntervalSince(previous.checkedAt) >= ScheduleReminder.recheckInterval
    }

    /// The scheduled time of the run that would start now: one within 30 minutes of its time, or a missed run that's
    /// caught up. Nil when no run is due.
    public func scheduledRunDue() throws -> Date? {
        try scheduledRunDue(at: Date(), isPresent: UserPresence.isAtMac)
    }

    func scheduledRunDue(at now: Date, isPresent: @Sendable () -> Bool) throws -> Date? {
        let config = try EngineConfiguration(url: configURL)
        let state = NativeState(directory: stateDirectory)
        guard config.automaticRuns, config.scheduleScope != .brew || Self.hasPackageManagers,
              let slot = try state.latestScheduleSlot(at: now, config: config),
              startsRun(for: slot, at: now, state: state, config: config, isPresent: isPresent) else { return nil }
        return slot
    }

    public func pendingSchedule() throws -> ScheduleReminder? {
        let config = try EngineConfiguration(url: configURL)
        let state = NativeState(directory: stateDirectory)
        guard config.automaticRuns, config.scheduleScope != .brew || Self.hasPackageManagers,
              let previous = try state.scheduleReminder(), previous.updateCount > 0,
              previous.scope == config.scheduleScope,
              try state.latestScheduleSlot(at: Date(), config: config) == previous.scheduledAt else { return nil }
        return previous
    }

    public func runMissedSchedule(expectedAt: Date? = nil) async throws -> RunOutcome? {
        guard let reminder = try pendingSchedule(), expectedAt == nil || expectedAt == reminder.scheduledAt else { return nil }
        return try await runAutomatically(scheduledFor: reminder.scheduledAt)
    }

    public func serviceSchedule() async throws -> ScheduleTick {
        try await serviceSchedule(clock: Date.init) { [configURL, stateDirectory] scope in
            let catalog = try UpdateCatalog(configURL: configURL, stateDirectory: stateDirectory)
            let candidates = try catalog.scheduledCheckItems(scope: scope)
            let pending = PendingScheduledUpdates()
            try await catalog.check(candidates) { await pending.record($0) }
            return await pending.count
        }
    }

    func serviceSchedule(clock: @Sendable () -> Date,
                         isPresent: @Sendable () -> Bool = UserPresence.isAtMac,
                         run: (@Sendable (Date) async throws -> RunOutcome?)? = nil,
                         findPending: @Sendable (ScheduleScope) async throws -> Int) async throws -> ScheduleTick {
        let config = try EngineConfiguration(url: configURL)
        let state = NativeState(directory: stateDirectory)
        let now = clock()
        guard config.automaticRuns, config.scheduleScope != .brew || Self.hasPackageManagers,
              let slot = try state.latestScheduleSlot(at: now, config: config) else { return ScheduleTick() }
        let run = run ?? { [self] slot in try await runAutomatically(scheduledFor: slot) }

        if startsRun(for: slot, at: now, state: state, config: config, isPresent: isPresent) {
            return ScheduleTick(outcome: try await run(slot))
        }
        // A missed run waits until the person is back; until then there's nothing to remind them about.
        if config.catchUpMissedRuns { return ScheduleTick() }

        let previous = try state.scheduleReminder()
        if let previous, previous.scheduledAt == slot, previous.scope == config.scheduleScope {
            if now.timeIntervalSince(previous.checkedAt) < ScheduleReminder.recheckInterval {
                return ScheduleTick(reminder: previous.updateCount > 0 ? previous : nil)
            }
        } else if !configurationPredates(slot) {
            return ScheduleTick()
        }

        let count = try await findPending(config.scheduleScope)
        let checkedAt = clock()
        let reminder = ScheduleReminder(scheduledAt: slot, checkedAt: checkedAt, scope: config.scheduleScope, updateCount: count)
        let freshConfig = try EngineConfiguration(url: configURL)
        return try state.withLock {
            guard freshConfig.automaticRuns, freshConfig.scheduleScope == config.scheduleScope,
                  try state.latestScheduleSlot(at: checkedAt, config: freshConfig) == slot else { return ScheduleTick() }
            let saved = try state.scheduleReminder()
            let alreadyNotified = saved?.scheduledAt == slot && saved?.scope == config.scheduleScope && (saved?.updateCount ?? 0) > 0
            try state.saveScheduleReminder(reminder)
            return ScheduleTick(reminder: count > 0 ? reminder : nil, shouldNotify: count > 0 && !alreadyNotified)
        }
    }

    /// A run starts within 30 minutes of the scheduled time. A run missed because the Mac was asleep, off or signed out
    /// starts once the person is back, unless missed runs only remind.
    private func startsRun(for slot: Date, at now: Date, state: NativeState, config: EngineConfiguration,
                           isPresent: () -> Bool) -> Bool {
        if now.timeIntervalSince(slot) < ScheduleReminder.window { return true }
        return config.catchUpMissedRuns && shouldCatchUp(slot, at: now, state: state, config: config, isPresent: isPresent)
    }

    /// Not when the schedule changed after the missed time (turning a schedule on at 9:00 shouldn't start the 8:00
    /// run), and not when the next scheduled run comes soon enough to cover it.
    private func shouldCatchUp(_ slot: Date, at now: Date, state: NativeState, config: EngineConfiguration,
                               isPresent: () -> Bool) -> Bool {
        guard configurationPredates(slot) else { return false }
        if let next = state.nextScheduleSlot(after: now, config: config),
           next.timeIntervalSince(now) < ScheduleReminder.catchUpLead { return false }
        return isPresent()
    }

    private func configurationPredates(_ slot: Date) -> Bool {
        let changed = try? configURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        return changed.map { $0 <= slot } ?? true
    }
}

private actor PendingScheduledUpdates {
    private(set) var count = 0

    func record(_ item: UpdateItem) {
        if item.action == .install && (item.status == .available || item.status == .newerRelease) { count += 1 }
    }
}

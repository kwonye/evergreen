import CoreGraphics
import Foundation
import Network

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
    public let waitingForNetwork: Bool

    init(outcome: RunOutcome? = nil, reminder: ScheduleReminder? = nil, shouldNotify: Bool = false,
         waitingForNetwork: Bool = false) {
        self.outcome = outcome
        self.reminder = reminder
        self.shouldNotify = shouldNotify
        self.waitingForNetwork = waitingForNetwork
    }
}

/// A single unconsumed slot, including the scope and consent that must still match at admission.
struct ScheduleSlot: Equatable, Sendable {
    let date: Date
    let scope: ScheduleScope
    let automatic: Bool

    func matches(_ reminder: ScheduleReminder) -> Bool {
        !automatic && reminder.scheduledAt == date && reminder.scope == scope
    }
}

extension NativeState {
    func serviceSlot(at now: Date, config: EngineConfiguration,
                     isPresent: () -> Bool = UserPresence.isAtMac) throws -> ScheduleSlot? {
        guard config.automaticRuns, config.scheduleScope != .brew || EngineClient.hasPackageManagers,
              let slot = try latestScheduleSlot(at: now, config: config),
              let changed = config.scheduleChangedAt, changed <= slot else { return nil }
        let onTime = now.timeIntervalSince(slot) < ScheduleReminder.window
        if !onTime && config.catchUpMissedRuns {
            if let next = nextScheduleSlot(after: now, config: config),
               next.timeIntervalSince(now) < ScheduleReminder.catchUpLead { return nil }
            guard isPresent() else { return nil }
        }
        return ScheduleSlot(date: slot, scope: config.scheduleScope, automatic: onTime || config.catchUpMissedRuns)
    }
}

extension EngineClient {
    public nonisolated static func networkReady() async -> Bool {
        let monitor = NWPathMonitor()
        defer { monitor.cancel() }
        for await path in monitor { return path.status == .satisfied }
        return false
    }

    /// The scheduled time of the run that would start now: one within 30 minutes of its time, or a missed run that's
    /// caught up. Nil when no run is due.
    public func scheduledRunDue() throws -> Date? {
        try scheduledRunDue(at: Date(), isPresent: UserPresence.isAtMac)
    }

    func scheduledRunDue(at now: Date, isPresent: @Sendable () -> Bool) throws -> Date? {
        let config = try EngineConfiguration(url: configURL)
        let state = NativeState(directory: stateDirectory)
        guard let slot = try state.serviceSlot(at: now, config: config, isPresent: isPresent), slot.automatic else { return nil }
        return slot.date
    }

    public func scheduleNeedsService(at now: Date = Date()) throws -> Bool {
        let config = try EngineConfiguration(url: configURL)
        let state = NativeState(directory: stateDirectory)
        guard let slot = try state.serviceSlot(at: now, config: config) else { return false }
        guard !slot.automatic, let previous = try state.scheduleReminder(), slot.matches(previous) else { return true }
        return now.timeIntervalSince(previous.checkedAt) >= ScheduleReminder.recheckInterval
    }

    public func pendingSchedule() throws -> ScheduleReminder? {
        let config = try EngineConfiguration(url: configURL)
        let state = NativeState(directory: stateDirectory)
        guard let slot = try state.serviceSlot(at: Date(), config: config), !slot.automatic,
              let previous = try state.scheduleReminder(), slot.matches(previous), previous.updateCount > 0 else { return nil }
        return previous
    }

    public func runMissedSchedule(expectedAt: Date? = nil, problems: UpdateProblems? = nil) async throws -> RunOutcome? {
        guard let reminder = try pendingSchedule(), expectedAt == nil || expectedAt == reminder.scheduledAt else { return nil }
        return try await runScheduled(ScheduleSlot(date: reminder.scheduledAt, scope: reminder.scope, automatic: false), problems: problems)
    }

    public func serviceSchedule(problems: UpdateProblems? = nil) async throws -> ScheduleTick {
        try await serviceSchedule(clock: Date.init, networkReady: Self.networkReady, run: { slot in
            try await self.runScheduled(slot, problems: problems)
        }) { [configURL, stateDirectory] scope in
            let catalog = try UpdateCatalog(configURL: configURL, stateDirectory: stateDirectory)
            let candidates = try catalog.scheduledCheckItems(scope: scope, problems: problems)
            let pending = PendingScheduledUpdates()
            try await catalog.check(candidates) { item in
                problems?.checked(item)
                await pending.record(item)
            }
            return await pending.count
        }
    }

    func serviceSchedule(clock: @Sendable () -> Date,
                         isPresent: @Sendable () -> Bool = UserPresence.isAtMac,
                         networkReady: @Sendable () async -> Bool = { true },
                         run: @Sendable (ScheduleSlot) async throws -> RunOutcome? = { _ in nil },
                         findPending: @Sendable (ScheduleScope) async throws -> Int) async throws -> ScheduleTick {
        let config = try EngineConfiguration(url: configURL)
        let state = NativeState(directory: stateDirectory)
        let now = clock()
        guard let slot = try state.serviceSlot(at: now, config: config, isPresent: isPresent) else { return ScheduleTick() }

        if !slot.automatic, let previous = try state.scheduleReminder(), slot.matches(previous),
           now.timeIntervalSince(previous.checkedAt) < ScheduleReminder.recheckInterval {
            return ScheduleTick(reminder: previous.updateCount > 0 ? previous : nil)
        }

        guard await networkReady() else { return ScheduleTick(waitingForNetwork: true) }
        try Task.checkCancellation()
        if slot.automatic { return ScheduleTick(outcome: try await run(slot)) }

        let count = try await findPending(slot.scope)
        let checkedAt = clock()
        let reminder = ScheduleReminder(scheduledAt: slot.date, checkedAt: checkedAt, scope: slot.scope, updateCount: count)
        return try state.withLock {
            let freshConfig = try EngineConfiguration(url: configURL)
            guard try state.serviceSlot(at: checkedAt, config: freshConfig, isPresent: isPresent) == slot else { return ScheduleTick() }
            let saved = try state.scheduleReminder()
            let alreadyNotified = saved.map { slot.matches($0) && $0.updateCount > 0 } ?? false
            try state.saveScheduleReminder(reminder)
            return ScheduleTick(reminder: count > 0 ? reminder : nil, shouldNotify: count > 0 && !alreadyNotified)
        }
    }
}

private actor PendingScheduledUpdates {
    private(set) var count = 0

    func record(_ item: UpdateItem) {
        if item.action == .install && (item.status == .available || item.status == .newerRelease) { count += 1 }
    }
}

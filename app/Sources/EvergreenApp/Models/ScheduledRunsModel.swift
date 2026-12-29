import AppKit
import EvergreenKit
import Observation

@MainActor
@Observable
final class ScheduledRunsModel {
    @ObservationIgnored private unowned let app: AppModel
    @ObservationIgnored private var queuedRun: Date? {
        didSet { hasQueuedRun = queuedRun != nil }
    }
    private(set) var hasQueuedRun = false
    private(set) var isBusy = false
    private(set) var waitingForNetwork = false
    private(set) var missed: ScheduleReminder? {
        didSet {
            NSApp.dockTile.badgeLabel = missed.map { String($0.updateCount) }
            if let oldValue, oldValue.scheduledAt != missed?.scheduledAt { ScheduleNotifications.clear(oldValue) }
        }
    }
    private(set) var reviewCount = 0
    private var scheduleError: String?
    var error: String? {
        if let scheduleError { return scheduleError }
        return reviewCount > 0 ? "Some scheduled updates need attention. See History for details." : nil
    }

    init(app: AppModel) { self.app = app }

    func runScheduledIfDue() async {
        guard app.isEngineReady, let client = app.client else { return }
        if !app.config.settings.automaticRuns {
            waitingForNetwork = false
            scheduleError = nil
            reviewCount = 0
            missed = nil
            queuedRun = nil
            return
        }
        if let queuedRun, !isBusy, !app.updates.isBusy, !app.selfUpdate.isInstalling {
            await runMissedNow(expectedAt: queuedRun)
            return
        }
        guard !isBusy, !app.updates.isBusy, !app.selfUpdate.isInstalling else { return }
        app.backgroundUpdates.refresh()
        // The idle check is cheap. Only occupy the UI while a run or reminder check is due.
        do {
            let needsService = try await client.scheduleNeedsService()
            scheduleError = nil
            guard needsService, !isBusy, !app.updates.isBusy, !app.selfUpdate.isInstalling,
                  app.client === client else {
                waitingForNetwork = false
                missed = try? await client.pendingSchedule()
                return
            }
            // An enabled login item may not have launched yet. Both schedulers use the
            // same lock and schedule marker, so the open app can safely catch up first.
            if let slot = try await client.scheduledRunDue() {
                guard await EngineClient.networkReady() else {
                    waitingForNetwork = true
                    missed = nil
                    return
                }
                waitingForNetwork = false
                if await app.updateEvergreenBeforeRun(scheduledFor: slot) { return }
            }
            guard !isBusy, !app.updates.isBusy, !app.selfUpdate.isInstalling, app.client === client else { return }
        } catch {
            reviewCount = 0
            scheduleError = error.localizedDescription
            return
        }
        isBusy = true
        var ran = false
        do {
            let batch = app.telemetry.problems?.begin()
            let result = try await client.serviceSchedule(problems: batch?.problems)
            app.telemetry.problems?.submit(batch)
            waitingForNetwork = result.waitingForNetwork
            missed = result.reminder
            if result.shouldNotify, let reminder = result.reminder { await ScheduleNotifications.post(reminder) }
            ran = await record(result.outcome)
        } catch {
            reviewCount = 0
            scheduleError = error.localizedDescription
            app.telemetry.capture(.scheduleFinished, ["outcome": "failed"])
        }
        isBusy = false
        if ran { app.updates.requestCheck() }
        app.updates.refreshIfNeeded()
    }

    func runQueuedIfReady() async {
        guard let queuedRun, !isBusy, !app.updates.isBusy, !app.selfUpdate.isInstalling else { return }
        await runMissedNow(expectedAt: queuedRun)
    }

    func runMissedNow(expectedAt: Date) async {
        guard !isBusy, !app.updates.isBusy, !app.selfUpdate.isInstalling, let client = app.client else {
            queuedRun = expectedAt
            return
        }
        isBusy = true
        guard await EngineClient.networkReady() else {
            queuedRun = expectedAt
            waitingForNetwork = true
            isBusy = false
            return
        }
        waitingForNetwork = false
        queuedRun = nil
        var ran = false
        do {
            let batch = app.telemetry.problems?.begin()
            ran = await record(try await client.runMissedSchedule(expectedAt: expectedAt, problems: batch?.problems))
            app.telemetry.problems?.submit(batch)
            missed = try await client.pendingSchedule()
        } catch {
            reviewCount = 0
            scheduleError = error.localizedDescription
            if !ran { app.telemetry.capture(.scheduleFinished, ["outcome": "failed"]) }
        }
        isBusy = false
        if ran { app.updates.requestCheck() }
        app.updates.refreshIfNeeded()
    }

    private func record(_ outcome: RunOutcome?) async -> Bool {
        guard let outcome else { return false }
        app.telemetry.capture(.scheduleFinished, ["outcome": outcome.scheduledReviewCount > 0 ? "needs_attention" : "completed"])
        scheduleError = nil
        reviewCount = outcome.scheduledReviewCount
        await app.history.refresh()
        await app.inventory.refresh()
        return true
    }
}

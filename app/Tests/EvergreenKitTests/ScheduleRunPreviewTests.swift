import Foundation
import Testing
@testable import EvergreenKit

@Suite struct ScheduleRunPreviewTests {
    private let utc = TimeZone(identifier: "UTC")!

    private func settings(hour: Int = 8, minute: Int = 0, zone: String = "UTC", cadence: ScheduleCadence = .daily,
                          catchUp: Bool = true, on: Bool = true) -> EngineSettings {
        var settings = EngineSettings()
        settings.automaticRuns = on
        settings.hour = hour
        settings.minute = minute
        settings.timezone = zone
        settings.cadence = cadence
        settings.catchUpMissedRuns = catchUp
        return settings
    }

    private func preview(_ settings: EngineSettings, now: String, lastRun: String? = nil, changed: String? = nil,
                         local: TimeZone? = nil, packages: Bool = true, background: Bool = true) -> ScheduleRunPreview {
        ScheduleRunPreview(settings: settings, now: date(now), lastRunDate: lastRun, scheduleChangedAt: changed.map(date),
                           localTimeZone: local ?? utc, hasPackageManagers: packages, runsInBackground: background)
    }

    @Test func defaultsStayOffAndShowNoRun() {
        let off = preview(EngineSettings(), now: "2026-12-08T07:00:00Z")
        #expect(EngineSettings().automaticRuns == false)
        #expect(off.state == .off)
        #expect(off.nextRun == nil)
        #expect(off.title(now: date("2026-12-08T07:00:00Z")) == "Scheduled updates are off")
    }

    @Test func packagesOnlyScheduleWithoutAPackageManagerCantRun() {
        var brew = settings()
        brew.scheduleScope = .brew
        #expect(preview(brew, now: "2026-12-08T07:00:00Z", packages: false).state == .unavailable)
        #expect(preview(brew, now: "2026-12-08T07:00:00Z", packages: true).state == .scheduled)
    }

    @Test func upcomingRunAndTheRunsAfterIt() {
        let result = preview(settings(), now: "2026-12-08T07:00:00Z", lastRun: "2026-12-07")
        #expect(result.state == .scheduled)
        #expect(result.nextRun == date("2026-12-08T08:00:00Z"))
        #expect(result.laterRuns == [date("2026-12-09T08:00:00Z"), date("2026-12-10T08:00:00Z")])
        #expect(result.adjustments.isEmpty)
        #expect(result.title(now: date("2026-12-08T07:00:00Z")).hasPrefix("Next run: Today at"))
        #expect(result.laterSummary()?.hasPrefix("Then ") == true)
    }

    @Test func weekdaysSkipTheWeekend() {
        // Friday evening: the next weekday run is Monday.
        let result = preview(settings(cadence: .weekdays), now: "2026-12-11T20:00:00Z", lastRun: "2026-12-11")
        #expect(result.nextRun == date("2026-12-14T08:00:00Z"))
        #expect(result.laterRuns.first == date("2026-12-15T08:00:00Z"))
    }

    @Test func runWithinItsWindowStartsNow() {
        let result = preview(settings(), now: "2026-12-08T08:10:00Z", lastRun: "2026-12-07", changed: "2026-12-01T00:00:00Z")
        #expect(result.nextRun == date("2026-12-08T08:00:00Z"))
        #expect(result.adjustments.first == .startingNow(scheduledAt: date("2026-12-08T08:00:00Z")))
        #expect(result.laterRuns == [date("2026-12-09T08:00:00Z"), date("2026-12-10T08:00:00Z")])
        #expect(result.title(now: date("2026-12-08T08:10:00Z")) == "Next run: Starting now")
    }

    @Test func runThatAlreadyStartedTodayMovesToTomorrow() {
        let result = preview(settings(), now: "2026-12-08T09:00:00Z", lastRun: "2026-12-08")
        #expect(result.nextRun == date("2026-12-09T08:00:00Z"))
        #expect(result.adjustments == [.alreadyRan(scheduledAt: date("2026-12-08T08:00:00Z"))])
        #expect(result.title(now: date("2026-12-08T09:00:00Z")).hasPrefix("Next run: Tomorrow at"))
    }

    @Test func missedRunWaitsForSomeoneToComeBack() {
        let result = preview(settings(), now: "2026-12-08T12:00:00Z", lastRun: "2026-12-07", changed: "2026-12-01T00:00:00Z")
        #expect(result.adjustments == [.missedRunWaiting(scheduledAt: date("2026-12-08T08:00:00Z"))])
        #expect(result.nextRun == date("2026-12-09T08:00:00Z"))
        #expect(result.notes(now: date("2026-12-08T12:00:00Z"), appName: "Evergreen", localTimeZone: utc)
            .first?.contains("awake and unlocked") == true)
    }

    @Test func missedRunIsCoveredWhenTheNextRunIsClose() {
        let result = preview(settings(), now: "2026-12-09T06:30:00Z", lastRun: "2026-12-07", changed: "2026-12-01T00:00:00Z")
        #expect(result.adjustments == [.missedRunCovered(scheduledAt: date("2026-12-08T08:00:00Z"),
                                                         by: date("2026-12-09T08:00:00Z"))])
    }

    @Test func missedRunOnlyRemindsWhenCatchUpIsOff() {
        let result = preview(settings(catchUp: false), now: "2026-12-08T12:00:00Z", changed: "2026-12-01T00:00:00Z")
        #expect(result.adjustments == [.missedRunReminder(scheduledAt: date("2026-12-08T08:00:00Z"))])
        #expect(result.notes(now: date("2026-12-08T12:00:00Z"), appName: "Evergreen", localTimeZone: utc)
            .first?.contains("reminds you") == true)
    }

    @Test func scheduleSetAfterTodaysTimeStartsTomorrow() {
        let result = preview(settings(), now: "2026-12-08T12:00:00Z", changed: "2026-12-08T11:00:00Z")
        #expect(result.adjustments == [.setAfterTime(scheduledAt: date("2026-12-08T08:00:00Z"))])
        #expect(result.nextRun == date("2026-12-09T08:00:00Z"))
    }

    @Test func skippedClockTimeMovesToTheNextTimeThatExists() {
        // US clocks skip 2:00–3:00 AM on March 14, 2027.
        let la = TimeZone(identifier: "America/Los_Angeles")!
        let result = preview(settings(hour: 2, minute: 30, zone: "America/Los_Angeles"), now: "2027-03-13T20:00:00Z",
                             lastRun: "2027-03-13", local: la)
        #expect(result.nextRun == date("2027-03-14T10:00:00Z"))  // 3:00 AM PDT
        #expect(result.adjustments.last == .clockSkipsTime(runsAt: date("2027-03-14T10:00:00Z")))
    }

    @Test func repeatedClockTimeRunsOnceAtTheFirstOccurrence() {
        // US clocks repeat 1:00–2:00 AM on November 7, 2027.
        let la = TimeZone(identifier: "America/Los_Angeles")!
        let result = preview(settings(hour: 1, minute: 30, zone: "America/Los_Angeles"), now: "2027-11-06T20:00:00Z",
                             lastRun: "2027-11-06", local: la)
        #expect(result.nextRun == date("2027-11-07T08:30:00Z"))  // 1:30 AM PDT, the first one
        #expect(result.adjustments.last == .clockRepeatsTime(runsAt: date("2027-11-07T08:30:00Z")))
    }

    @Test func scheduleInAnotherTimeZoneShowsThisMacsTime() {
        let la = TimeZone(identifier: "America/Los_Angeles")!
        let result = preview(settings(zone: "America/New_York"), now: "2026-12-08T10:00:00Z", lastRun: "2026-12-07", local: la)
        #expect(result.nextRun == date("2026-12-08T13:00:00Z"))
        #expect(result.adjustments == [.otherTimeZone(runsAt: date("2026-12-08T13:00:00Z"))])
        let note = result.notes(now: date("2026-12-08T10:00:00Z"), appName: "Evergreen", localTimeZone: la).first
        #expect(note?.contains("5:00") == true)
        #expect(note?.contains("this Mac’s time zone") == true)
    }

    @Test func withoutBackgroundUpdatesTheAppMustBeOpen() {
        let result = preview(settings(), now: "2026-12-08T07:00:00Z", lastRun: "2026-12-07", background: false)
        #expect(result.adjustments == [.needsAppOpen])
        #expect(result.notes(now: date("2026-12-08T07:00:00Z"), appName: "Evergreen Dev", localTimeZone: utc)
            == ["Keep Evergreen Dev open at that time, or turn on background updates below."])
    }

    @Test func enablingAfterScheduledTimeSkipsEvenTheFirstHalfHour() {
        let result = preview(settings(), now: "2026-12-08T08:10:00Z", changed: "2026-12-08T08:05:00Z")
        #expect(result.adjustments.first == .setAfterTime(scheduledAt: date("2026-12-08T08:00:00Z")))
        #expect(result.nextRun == date("2026-12-09T08:00:00Z"))
    }

    @Test func previewReadsTheEnginesRunStateAndMatchesItsGate() async throws {
        let root = temporaryURL()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("config.json")
        try Data(#"{"automatic_runs":true,"hour":8,"minute":0,"timezone":"UTC","schedule_scope":"apps"}"#.utf8)
            .write(to: configURL)
        try FileManager.default.setAttributes([.modificationDate: date("2026-12-01T00:00:00Z")], ofItemAtPath: configURL.path)
        let stateURL = root.appendingPathComponent("state")
        let client = EngineClient(configURL: configURL, stateDirectory: stateURL)
        var saved = EngineSettings()
        saved.automaticRuns = true
        saved.timezone = "UTC"

        let now = date("2026-12-08T08:05:00Z")
        let due = try await client.scheduledRunDue(at: now, isPresent: { true })
        let before = client.scheduleRunPreview(for: saved, hasPackageManagers: false, runsInBackground: true, now: now)
        #expect(due == date("2026-12-08T08:00:00Z"))
        #expect(before.adjustments.first == .startingNow(scheduledAt: due!))

        try NativeState(directory: stateURL).consume(date: "2026-12-08", startedAt: "2026-12-08T08:00:30+00:00")
        let after = client.scheduleRunPreview(for: saved, hasPackageManagers: false, runsInBackground: true, now: now)
        #expect(try await client.scheduledRunDue(at: now, isPresent: { true }) == nil)
        #expect(after.adjustments.first == .alreadyRan(scheduledAt: date("2026-12-08T08:00:00Z")))
        #expect(after.nextRun == date("2026-12-09T08:00:00Z"))

        // An unsaved edit counts as changing the schedule now, so a time that already passed today doesn't start a run.
        var edited = saved
        edited.hour = 7
        let later = date("2026-12-09T07:45:00Z")
        let pending = client.scheduleRunPreview(for: edited, pendingChange: true, hasPackageManagers: false,
                                                runsInBackground: true, now: later)
        let stored = client.scheduleRunPreview(for: edited, hasPackageManagers: false, runsInBackground: true, now: later)
        #expect(pending.adjustments.first == .setAfterTime(scheduledAt: date("2026-12-09T07:00:00Z")))
        #expect(stored.adjustments.first == .missedRunWaiting(scheduledAt: date("2026-12-09T07:00:00Z")))
    }
}

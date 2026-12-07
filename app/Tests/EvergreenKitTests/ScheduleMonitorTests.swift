import Foundation
import Testing
@testable import EvergreenKit

@Suite struct ScheduleMonitorTests {
    @Test func missedRunOnlyNotifiesWhenUpdatesCanRun() async throws {
        let root = temporaryURL()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("config.json")
        try Data(#"{"automatic_runs":true,"catch_up_missed_runs":false,"hour":8,"minute":0,"timezone":"UTC","schedule_scope":"apps"}"#.utf8)
            .write(to: configURL)
        try FileManager.default.setAttributes([.modificationDate: date("2026-11-25T08:00:00Z")], ofItemAtPath: configURL.path)
        let stateURL = root.appendingPathComponent("state")
        let client = EngineClient(configURL: configURL, stateDirectory: stateURL)
        let empty = try await client.serviceSchedule(clock: { date("2026-11-26T09:00:00Z") }, isPresent: { true },
                                                     run: { _ in Issue.record("Reminders never run late"); return nil }) { scope in
            #expect(scope == .apps)
            return 0
        }
        #expect(empty.reminder == nil)
        #expect(!empty.shouldNotify)

        let found = try await client.serviceSchedule(clock: { date("2026-11-26T09:16:00Z") }) { _ in 2 }
        let slot = date("2026-11-26T08:00:00Z")
        #expect(found.reminder?.scheduledAt == slot)
        #expect(found.reminder?.updateCount == 2)
        #expect(found.shouldNotify)
        #expect(found.outcome == nil)

        let nextCheck = try await client.serviceSchedule(clock: { date("2026-11-26T09:17:00Z") }) { _ in
            Issue.record("A recent reminder should reuse its pending-update check")
            return 0
        }
        #expect(nextCheck.reminder == found.reminder)
        #expect(!nextCheck.shouldNotify)
        let stillPending = try await client.serviceSchedule(clock: { date("2026-11-26T09:32:00Z") }) { _ in 1 }
        #expect(stillPending.reminder?.updateCount == 1)
        #expect(!stillPending.shouldNotify)

        let state = NativeState(directory: stateURL)
        let config = try EngineConfiguration(url: configURL)
        #expect(try state.latestScheduleSlot(at: date("2026-11-27T01:00:00Z"), config: config) == slot)
        try state.consume(date: "2026-11-26", startedAt: "2026-11-26T09:40:00Z")
        let handled = try await client.serviceSchedule(clock: { date("2026-11-27T01:00:00Z") }) { _ in
            Issue.record("A consumed schedule should not check for pending updates")
            return 1
        }
        #expect(handled.reminder == nil)
        #expect(!handled.shouldNotify)
    }
}

private actor RunRecorder {
    private(set) var slots: [Date] = []
    func record(_ slot: Date) { slots.append(slot) }
}

@Suite struct MissedScheduleCatchUpTests {
    private struct Fixture {
        let root = temporaryURL()
        var configURL: URL { root.appendingPathComponent("config.json") }
        var client: EngineClient { EngineClient(configURL: configURL, stateDirectory: root.appendingPathComponent("state")) }

        init(_ json: String, changedAt: String = "2026-11-20T00:00:00Z") throws {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data(json.utf8).write(to: configURL)
            try FileManager.default.setAttributes([.modificationDate: date(changedAt)], ofItemAtPath: configURL.path)
        }

        func service(at time: String, present: Bool, recorder: RunRecorder) async throws -> ScheduleTick {
            try await client.serviceSchedule(clock: { date(time) }, isPresent: { present },
                                             run: { await recorder.record($0); return nil }) { _ in
                Issue.record("Catching up never needs a reminder check")
                return 0
            }
        }
    }

    private let daily = #"{"automatic_runs":true,"hour":8,"minute":0,"timezone":"UTC","schedule_scope":"apps"}"#

    @Test func missedRunWaitsUntilSomeoneIsBackThenRunsOnce() async throws {
        let fixture = try Fixture(daily)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let recorder = RunRecorder()

        let away = try await fixture.service(at: "2026-11-26T09:00:00Z", present: false, recorder: recorder)
        #expect(away.reminder == nil && !away.shouldNotify)
        #expect(await recorder.slots.isEmpty, "Locked, asleep or at the login window: wait")

        _ = try await fixture.service(at: "2026-11-26T09:05:00Z", present: true, recorder: recorder)
        #expect(await recorder.slots == [date("2026-11-26T08:00:00Z")])
    }

    @Test func onTimeRunsDontWaitForAnyone() async throws {
        let fixture = try Fixture(daily)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let recorder = RunRecorder()
        _ = try await fixture.service(at: "2026-11-26T08:10:00Z", present: false, recorder: recorder)
        #expect(await recorder.slots == [date("2026-11-26T08:00:00Z")])
    }

    @Test func aNearbyScheduledRunCoversTheMissedOne() async throws {
        let fixture = try Fixture(daily)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let recorder = RunRecorder()

        _ = try await fixture.service(at: "2026-11-27T06:30:00Z", present: true, recorder: recorder)
        #expect(await recorder.slots.isEmpty, "Today's 8:00 run is 90 minutes away")

        _ = try await fixture.service(at: "2026-11-27T05:59:00Z", present: true, recorder: recorder)
        #expect(await recorder.slots == [date("2026-11-26T08:00:00Z")])
    }

    @Test func turningTheScheduleOnLateDoesNotStartTheEarlierRun() async throws {
        let fixture = try Fixture(daily, changedAt: "2026-11-26T08:45:00Z")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let recorder = RunRecorder()
        _ = try await fixture.service(at: "2026-11-26T09:00:00Z", present: true, recorder: recorder)
        #expect(await recorder.slots.isEmpty)
    }

    @Test func daysAwayCatchUpOnlyTheLatestMissedRun() async throws {
        let fixture = try Fixture(#"{"automatic_runs":true,"hour":8,"minute":0,"timezone":"UTC","schedule_cadence":"weekdays"}"#)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let recorder = RunRecorder()
        // Saturday morning after a week away: one run, for Friday.
        _ = try await fixture.service(at: "2026-11-28T10:00:00Z", present: true, recorder: recorder)
        #expect(await recorder.slots == [date("2026-11-27T08:00:00Z")])
    }

    @Test func aRunIsDueOnTimeOrWhenCaughtUp() async throws {
        let fixture = try Fixture(daily)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let client = fixture.client
        let slot = date("2026-11-26T08:00:00Z")

        #expect(try await client.scheduledRunDue(at: date("2026-11-26T08:10:00Z"), isPresent: { false }) == slot)
        #expect(try await client.scheduledRunDue(at: date("2026-11-26T09:00:00Z"), isPresent: { false }) == nil)
        #expect(try await client.scheduledRunDue(at: date("2026-11-26T09:00:00Z"), isPresent: { true }) == slot)
        #expect(try await client.scheduledRunDue(at: date("2026-11-27T07:30:00Z"), isPresent: { true }) == nil,
                "Today's run is half an hour away")
    }

    @Test func remindersOnlyMeanNoRunIsDueAfterTheWindow() async throws {
        let fixture = try Fixture(#"{"automatic_runs":true,"hour":8,"minute":0,"timezone":"UTC","catch_up_missed_runs":false}"#)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        #expect(try await fixture.client.scheduledRunDue(at: date("2026-11-26T08:29:00Z"), isPresent: { true })
                == date("2026-11-26T08:00:00Z"))
        #expect(try await fixture.client.scheduledRunDue(at: date("2026-11-26T08:31:00Z"), isPresent: { true }) == nil)
    }

    @Test func selfUpdateCheckBelongsToOneScheduledRun() throws {
        let fixture = try Fixture(daily)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let slot = date("2026-11-26T08:00:00Z")
        #expect(!fixture.client.checkedSelfUpdate(before: slot))

        try fixture.client.recordSelfUpdateCheck(before: slot)
        #expect(fixture.client.checkedSelfUpdate(before: slot))
        #expect(!fixture.client.checkedSelfUpdate(before: date("2026-11-27T08:00:00Z")))
    }

    @Test func selfUpdateInstallLastsUntilTheAppReopensOrTwoMinutes() throws {
        let fixture = try Fixture(daily)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let started = date("2026-11-26T08:00:00Z")
        #expect(!fixture.client.isInstallingSelfUpdate(at: started))

        try fixture.client.recordSelfUpdateInstall(at: started)
        #expect(fixture.client.isInstallingSelfUpdate(at: started.addingTimeInterval(119)))
        #expect(!fixture.client.isInstallingSelfUpdate(at: started.addingTimeInterval(120)), "The install failed")

        fixture.client.clearSelfUpdateInstall()
        #expect(!fixture.client.isInstallingSelfUpdate(at: started.addingTimeInterval(1)))
    }

    @Test func nextSlotFollowsTheCadence() throws {
        let state = NativeState(directory: temporaryURL())
        let config = { (json: String) throws -> EngineConfiguration in
            let url = temporaryURL()
            defer { try? FileManager.default.removeItem(at: url) }
            try Data(json.utf8).write(to: url)
            return try EngineConfiguration(url: url)
        }
        let daily = try config(#"{"hour":8,"minute":30,"timezone":"UTC"}"#)
        #expect(state.nextScheduleSlot(after: date("2026-11-26T08:29:00Z"), config: daily) == date("2026-11-26T08:30:00Z"))
        #expect(state.nextScheduleSlot(after: date("2026-11-26T08:30:00Z"), config: daily) == date("2026-11-27T08:30:00Z"))
        let weekdays = try config(#"{"hour":8,"minute":0,"timezone":"UTC","schedule_cadence":"weekdays"}"#)
        #expect(state.nextScheduleSlot(after: date("2026-11-27T09:00:00Z"), config: weekdays) == date("2026-11-30T08:00:00Z"))
        let weekly = try config(#"{"hour":8,"minute":0,"timezone":"UTC","schedule_cadence":"weekly","schedule_weekday":4}"#)
        #expect(state.nextScheduleSlot(after: date("2026-11-26T08:00:00Z"), config: weekly) == date("2026-12-02T08:00:00Z"))
    }
}

@Test func macStorefrontUsesOnlyMatchingMacProduct() {
    let html = """
        <script type="application/json" id="serialized-server-data">{"data":[
          {"intent":{"id":"1358823008","platform":"iphone"},"data":{"shelfMapping":{"mostRecentVersion":{"items":[{"primarySubtitle":"Version 5.0"}]}}}},
          {"intent":{"id":"1358823008","platform":"mac"},"data":{"shelfMapping":{"mostRecentVersion":{"items":[{"primarySubtitle":"Version 4.12.2"}]}}}}
        ]}</script>
        """
    #expect(AppStoreCatalog.macStorefrontVersion(in: html, id: "1358823008") == "4.12.2")
    #expect(AppStoreCatalog.macStorefrontVersion(in: html, id: "1") == nil)
}

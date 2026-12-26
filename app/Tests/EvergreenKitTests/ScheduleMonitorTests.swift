import Foundation
import Testing
@testable import EvergreenKit

@Suite struct ScheduleMonitorTests {
    @Test func scheduleMustPredateTheSlotAndStillMatchAtAdmission() async throws {
        let root = temporaryURL()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("config.json")
        let now = date("2026-11-26T18:00:00Z")
        let state = NativeState(directory: root)
        let client = EngineClient(configURL: config, stateDirectory: root)
        try Data(#"{"automatic_runs":true,"hour":8,"timezone":"UTC"}"#.utf8).write(to: config)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: config.path)
        #expect(try await !client.scheduleNeedsService(at: now))
        try FileManager.default.setAttributes([.modificationDate: date("2026-11-24T00:00:00Z")], ofItemAtPath: config.path)
        let slot = try #require(try state.serviceSlot(at: now, config: EngineConfiguration(url: config), isPresent: { true }))
        let platform = FakePlatform([])
        let engine = NativeEngine(configURL: config, stateDirectory: root, platform: platform, isPresent: { true })
        for settings in [
            #"{"timezone":"UTC","automatic_runs":false}"#,
            #"{"timezone":"UTC","automatic_runs":true,"catch_up_missed_runs":false}"#,
            #"{"timezone":"UTC","automatic_runs":true,"schedule_scope":"both"}"#,
        ] {
            try Data(settings.utf8).write(to: config)
            try FileManager.default.setAttributes([.modificationDate: date("2026-11-24T00:00:00Z")], ofItemAtPath: config.path)
            let changed = try await engine.execute(.run, apply: true, due: true, requireAutomaticRuns: true,
                                                   scheduledFor: slot, now: { now })
            #expect(try JSONDecoder().decode(RunReport.self, from: changed.data).status == "not_due")
        }
        #expect(platform.events.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("schedule.json").path))
    }

    @Test func unavailableLoginInventoryDoesNotConsumeAnAutomaticRun() async throws {
        let root = temporaryURL()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("config.json")
        try Data(#"{"automatic_runs":true,"timezone":"UTC"}"#.utf8).write(to: config)
        try FileManager.default.setAttributes([.modificationDate: date("2026-11-24T00:00:00Z")], ofItemAtPath: config.path)
        let now = date("2026-11-26T12:00:00Z")
        let state = NativeState(directory: root)
        let slot = try #require(try state.serviceSlot(at: now, config: EngineConfiguration(url: config), isPresent: { true }))
        let platform = FakePlatform([])
        let engine = NativeEngine(configURL: config, stateDirectory: root, process: UpdaterProcess(searchPath: root.path),
                                  platform: platform, isPresent: { true })
        platform.inventoryError = EngineFailure("Desktop not ready")
        await #expect(throws: EngineFailure("Desktop not ready")) {
            try await engine.execute(.run, apply: true, due: true, requireAutomaticRuns: true, scheduledFor: slot, now: { now })
        }
        #expect(try state.serviceSlot(at: now, config: EngineConfiguration(url: config), isPresent: { true }) == slot)
        platform.inventoryError = nil
        let recovered = try await engine.execute(.run, apply: true, due: true, requireAutomaticRuns: true,
                                                 scheduledFor: slot, now: { now })
        #expect(try JSONDecoder().decode(RunReport.self, from: recovered.data).apply)
        let duplicate = try await engine.execute(.run, apply: true, due: true, requireAutomaticRuns: true,
                                                 scheduledFor: slot, now: { now })
        #expect(try JSONDecoder().decode(RunReport.self, from: duplicate.data).status == "not_due")
        #expect(platform.events == ["inventory", "inventory"])
    }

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

@Suite struct ScheduleProtectionEditsTests {
    private let slot = date("2026-11-26T08:00:00Z")
    private let now = date("2026-11-26T09:00:00Z")
    private let edit = date("2026-11-26T08:45:00Z")

    private func makeStore(at root: URL) throws -> ConfigStore {
        let store = ConfigStore(url: root.appendingPathComponent("config.json"))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data(#"{"automatic_runs":true,"hour":8,"timezone":"UTC"}"#.utf8).write(to: store.url)
        try setModified(store, to: date("2026-11-25T07:00:00Z"))
        return store
    }

    private func setModified(_ store: ConfigStore, to date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: store.url.path)
    }

    @Test func addingProtectionKeepsOneAutomaticRunAndExcludesTheProtectedApp() async throws {
        let root = temporaryURL()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try makeStore(at: root)
        let state = NativeState(directory: root.appendingPathComponent("state"))
        let client = EngineClient(configURL: store.url, stateDirectory: state.directory)
        let app = sample()
        #expect(try await client.scheduledRunDue(at: now, isPresent: { true }) == slot)

        try store.update { try $0.addWhitelistPattern(app.bundleID) }
        try setModified(store, to: edit)
        let settings = try store.update { try $0.addWhitelistPattern("com.example.Other") }.settings()
        try setModified(store, to: edit.addingTimeInterval(60))
        #expect(try await client.scheduledRunDue(at: now, isPresent: { true }) == slot)
        let preview = client.scheduleRunPreview(for: settings, hasPackageManagers: false, runsInBackground: true, now: now)
        #expect(preview.adjustments.first == .missedRunWaiting(scheduledAt: slot))

        let config = try EngineConfiguration(url: store.url)
        let pending = try #require(try state.serviceSlot(at: now, config: config, isPresent: { true }))
        let platform = FakePlatform([app])
        let runner = UpdaterProcess(searchPath: root.path) { arguments, _ in
            if arguments.contains("--print-tickets") { return processOutput() }
            Issue.record("Unexpected updater invocation for a protected app")
            throw EngineFailure("Unexpected updater invocation")
        }
        let engine = NativeEngine(configURL: store.url, stateDirectory: state.directory,
                                  process: runner, platform: platform, isPresent: { true })
        let ran = try await engine.execute(.run, apply: true, due: true, requireAutomaticRuns: true,
                                           scheduledFor: pending, now: { now })
        let report = try JSONDecoder().decode(RunReport.self, from: ran.data)
        #expect(report.apply)
        #expect(report.results.map(\.status) == [.excluded])
        #expect(platform.events == ["inventory"])
        #expect(try await client.scheduledRunDue(at: now, isPresent: { true }) == nil)
    }

    enum Edit: CaseIterable, Sendable {
        case removeProtection, replaceProtection, scheduleTime, expandScope, disableSchedule, restartPolicy, externalEdit
    }

    @Test(arguments: Edit.allCases) func otherEditsCannotReuseTheOldConsent(_ change: Edit) async throws {
        let root = temporaryURL()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try makeStore(at: root)
        let app = "com.example.App"
        try store.update { try $0.addWhitelistPattern(app) }
        try setModified(store, to: edit)
        let client = EngineClient(configURL: store.url, stateDirectory: root.appendingPathComponent("state"))
        #expect(try await client.scheduledRunDue(at: now, isPresent: { true }) == slot)

        if change == .externalEdit {
            // A hand edit may leave the private metadata in the file. A different document
            // cannot use the date recorded for the prior protection-only change.
            var document = try store.load()
            try document.removeWhitelistPattern(app)
            try store.save(document)
        } else {
            try store.update { document in
                switch change {
                case .removeProtection: try document.removeWhitelistPattern(app)
                case .replaceProtection:
                    try document.removeWhitelistPattern(app)
                    try document.addWhitelistPattern("com.example.Other")
                    try document.addWhitelistPattern("com.example.StillMore")
                case .scheduleTime: document.root["minute"] = .int(15)
                case .expandScope: document.root["schedule_scope"] = .string("both")
                case .disableSchedule: document.root["automatic_runs"] = .bool(false)
                case .restartPolicy: document.root["restart_unmanaged"] = .bool(true)
                case .externalEdit: Issue.record("Handled above")
                }
            }
        }
        try setModified(store, to: edit.addingTimeInterval(60))
        #expect(try await client.scheduledRunDue(at: now, isPresent: { true }) == nil)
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
                                             run: { await recorder.record($0.date); return nil }) { _ in
                Issue.record("Catching up never needs a reminder check")
                return 0
            }
        }
    }

    private let daily = #"{"automatic_runs":true,"hour":8,"minute":0,"timezone":"UTC","schedule_scope":"apps"}"#

    @Test func reconnectAfterWakeRunsOnlyTheLatestSlot() async throws {
        let fixture = try Fixture(daily)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let recorder = RunRecorder()
        let offline = try await fixture.client.serviceSchedule(
            clock: { date("2026-11-26T09:00:00Z") }, isPresent: { true }, networkReady: { false },
            run: { await recorder.record($0.date); return nil }
        ) { _ in Issue.record("Unexpected offline probe"); return 0 }
        #expect(offline.waitingForNetwork)
        #expect(await recorder.slots.isEmpty)
        _ = try await fixture.service(at: "2026-11-26T09:01:00Z", present: true, recorder: recorder)
        #expect(await recorder.slots == [date("2026-11-26T08:00:00Z")])
    }

    @Test func unlockedSessionClaimsOneMissedSlotAcrossRestarts() async throws {
        let fixture = try Fixture(daily)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let now = date("2026-11-26T12:00:00Z")
        let state = fixture.client.stateDirectory
        let attempt: @Sendable (ScheduleSlot) async throws -> RunOutcome? = { slot in
            let engine = NativeEngine(configURL: fixture.configURL, stateDirectory: state,
                                      process: UpdaterProcess(searchPath: fixture.root.path),
                                      platform: FakePlatform([]), isPresent: { true })
            let result = try await engine.execute(.run, apply: true, due: true, requireAutomaticRuns: true,
                                                  scheduledFor: slot, now: { now })
            return RunOutcome(report: try JSONDecoder().decode(RunReport.self, from: result.data), exitCode: result.exitCode)
        }
        // A fresh client each time models the login item exiting and starting again.
        for (present, shouldRun) in [(false, false), (true, true), (true, false)] {
            let tick = try await fixture.client.serviceSchedule(clock: { now }, isPresent: { present }, run: attempt) { _ in
                Issue.record("A missed automatic run should never become a reminder")
                return 0
            }
            #expect((tick.outcome?.report.apply == true) == shouldRun)
        }
        #expect(NativeState(directory: state).lastScheduledRunDate() == "2026-11-26")
        #expect(HistoryStore.runs(in: state).count == 1)
    }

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

    @Test func enablingInsideTheWindowDoesNotBackfillTheEarlierTime() async throws {
        let fixture = try Fixture(daily, changedAt: "2026-11-26T08:05:00Z")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let recorder = RunRecorder()
        _ = try await fixture.service(at: "2026-11-26T08:10:00Z", present: true, recorder: recorder)
        #expect(await recorder.slots.isEmpty)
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

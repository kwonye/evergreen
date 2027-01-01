import Foundation
import os
import Testing
@testable import EvergreenKit

@Suite struct NativeEngineTests {
    // A fake platform alone still lets the registry discover tools and their metadata on the host.
    private func noUpdaters(in directory: URL) -> UpdaterProcess {
        UpdaterProcess(searchPath: directory.path) { _, _ in
            Issue.record("Unexpected program invocation")
            throw EngineFailure("unexpected")
        }
    }

    @Test func previewOnlyUsesInventoryAndPreservesState() async throws {
        let directory = temporaryURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        let platform = FakePlatform([sample(), sample(id: "com.docker.docker"),
                                     sample(id: "co.kwon.evergreen"), sample(id: "co.kwon.daybreak"),
                                     sample(id: "com.example.skip")])
        let engine = NativeEngine(configURL: nil, stateDirectory: directory,
                                  process: noUpdaters(in: directory), platform: platform)
        let output = try await engine.execute(.run, due: true, skip: ["com.example.skip"]) {
            date("2026-11-20T20:00:00Z")
        }
        let report = try JSONDecoder().decode(RunReport.self, from: output.data)
        #expect(platform.events == ["inventory"])
        #expect(output.exitCode == 2)
        #expect(report.results.map(\.status) == [.unsupported, .blocked, .excluded, .excluded, .excluded])
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        await #expect(throws: EngineFailure.self) { try await engine.execute(.run, skip: [""]) }
    }

    @Test func applyOnlyTargetsConfirmedRunningInstances() async throws {
        let directory = temporaryURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = temporaryURL()
        defer { try? FileManager.default.removeItem(at: config) }
        try Data(#"{"restart_unmanaged":true}"#.utf8).write(to: config)
        let first = sample()
        let duplicate = sample(id: first.bundleID, path: "/Applications/Duplicate.app")
        let platform = FakePlatform([first, duplicate])
        let runner = noUpdaters(in: directory)
        let engine = NativeEngine(configURL: config, stateDirectory: directory, process: runner, platform: platform)
        let preview = try JSONDecoder().decode(RunReport.self, from: await engine.execute(.run).data)
        let selected = try #require(preview.results.first)
        #expect(selected.path == first.path)
        let result = try await engine.execute(.run, apply: true, confirmed: [selected])
        let applied = try JSONDecoder().decode(RunReport.self, from: result.data)
        #expect(applied.results.map(\.path) == [first.path])
        #expect(applied.results.map(\.status) == [.restartOnlyUnverified])
        #expect(platform.running.map(\.path) == [duplicate.path])
        #expect(platform.events.suffix(2) == ["relaunch", "verify"])

        let changed = AppProcess(bundleID: first.bundleID, name: first.name, path: first.path,
                                 pid: first.pids[0], launched: 2, executable: first.metadata.executable)
        let replaced = ManagedApp(bundleID: first.bundleID, name: first.name, path: first.path,
                                  processes: [changed], metadata: first.metadata, stale: false)
        let changedPlatform = FakePlatform([replaced, duplicate])
        let changedEngine = NativeEngine(configURL: config, stateDirectory: directory,
                                         process: runner, platform: changedPlatform)
        let skipped = try await changedEngine.execute(.run, apply: true, confirmed: [selected])
        let skippedReport = try JSONDecoder().decode(RunReport.self, from: skipped.data)
        #expect(skippedReport.results.map(\.status) == [.skipped])
        #expect(changedPlatform.events == ["inventory"])
    }

    enum OwnershipCheck: CaseIterable {
        case unmanaged, compactTool, lookupFailed, missingArtifacts, cancelled
    }

    @Test(arguments: OwnershipCheck.allCases)
    func confirmedRestartRechecksOwnershipBeforeQuit(_ check: OwnershipCheck) async throws {
        let root = temporaryURL()
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin")
        let brew = bin.appendingPathComponent("brew")
        let room = root.appendingPathComponent("Caskroom")
        let metadata = room.appendingPathComponent("other/.metadata/1/date/Casks")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
        try Data().write(to: brew)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: brew.path)
        let manifest = check == .missingArtifacts ? "{}" : #"{"artifacts":[{"app":["Other.app"]}]}"#
        try Data(manifest.utf8).write(to: metadata.appendingPathComponent("other.json"))
        if check == .compactTool || check == .cancelled { try writeCompactTool(in: room) }
        let config = root.appendingPathComponent("config.json")
        try Data(#"{"restart_unmanaged":true}"#.utf8).write(to: config)

        let probes = OSAllocatedUnfairLock(initialState: 0)
        let runner = UpdaterProcess(searchPath: bin.path) { args, _ in
            try #require(args == [brew.path, "--caskroom"])
            // The first lookup discovers the route. Only the final validation fails or cancels.
            let probe = probes.withLock { $0 += 1; return $0 }
            if probe == 2 {
                if check == .lookupFailed { return processOutput(code: 1) }
                if check == .cancelled { withUnsafeCurrentTask { $0?.cancel() } }
            }
            return processOutput(stdout: room.path)
        }
        let platform = FakePlatform([sample()])
        let engine = NativeEngine(configURL: config, stateDirectory: root, process: runner, platform: platform)
        let preview = try JSONDecoder().decode(RunReport.self, from: await engine.execute(.run).data)
        #expect(probes.withLock { $0 } == 0)
        let result = try await engine.execute(.run, apply: true, confirmed: preview.results)
        let report = try JSONDecoder().decode(RunReport.self, from: result.data)
        #expect(probes.withLock { $0 } == 2)
        switch check {
        case .unmanaged, .compactTool:
            #expect(report.results.map(\.status) == [.restartOnlyUnverified])
            #expect(platform.events.suffix(2) == ["relaunch", "verify"])
        case .lookupFailed, .missingArtifacts:
            #expect(result.exitCode == 2 && report.results.map(\.status) == [.failed])
            #expect(report.results.first?.detail == BackendRegistry.ownershipUnavailable.localizedDescription)
        case .cancelled:
            #expect(Task.isCancelled && report.results.map(\.status) == [.deferred])
        }
        if check != .unmanaged && check != .compactTool {
            #expect(!platform.events.contains("quit") && !platform.events.contains("relaunch"))
        }
    }

    @Test func dueRunConsumesDateBeforeInventoryFailure() async throws {
        let directory = temporaryURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        let platform = FakePlatform([])
        platform.inventoryError = EngineFailure("cannot access inventory")
        let engine = NativeEngine(configURL: nil, stateDirectory: directory, platform: platform)
        let now = { date("2026-11-20T20:00:00Z") }
        await #expect(throws: EngineFailure("cannot access inventory")) {
            try await engine.execute(.run, apply: true, due: true, now: now)
        }
        let result = try await engine.execute(.run, apply: true, due: true, now: now)
        let report = try JSONDecoder().decode(RunReport.self, from: result.data)
        #expect(report.status == "not_due")
        #expect(platform.events == ["inventory"])
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("latest.json").path))
    }

    @Test(arguments: [
        ("2026-03-08T14:59:00Z", false), ("2026-03-08T15:00:00Z", true),
        ("2026-11-01T15:59:00Z", false), ("2026-11-01T16:00:00Z", true),
    ])
    func scheduleUsesPacificWallTime(timestamp: String, expected: Bool) throws {
        let state = NativeState(directory: temporaryURL())
        let config = try EngineConfiguration(url: nil)
        #expect(try state.due(at: date(timestamp), config: config).isDue == expected)
    }

    @Test func scheduleHonorsCadenceDayAndMinute() throws {
        let config = temporaryURL()
        let directory = temporaryURL()
        defer {
            try? FileManager.default.removeItem(at: config)
            try? FileManager.default.removeItem(at: directory)
        }
        let state = NativeState(directory: directory)
        try Data(#"{"timezone":"UTC","hour":8,"minute":35,"schedule_cadence":"weekdays"}"#.utf8).write(to: config)
        let weekdays = try EngineConfiguration(url: config)
        #expect(try !state.due(at: date("2026-11-22T09:00:00Z"), config: weekdays).isDue)
        #expect(try !state.due(at: date("2026-11-23T08:34:00Z"), config: weekdays).isDue)
        #expect(try state.due(at: date("2026-11-23T08:35:00Z"), config: weekdays).isDue)
        try Data(#"{"timezone":"UTC","hour":8,"minute":35,"schedule_cadence":"weekly","schedule_weekday":3}"#.utf8).write(to: config)
        let weekly = try EngineConfiguration(url: config)
        #expect(try !state.due(at: date("2026-11-23T09:00:00Z"), config: weekly).isDue)
        #expect(try state.due(at: date("2026-11-24T09:00:00Z"), config: weekly).isDue)
        try state.consume(date: "2026-11-24", startedAt: "2026-11-24T09:00:00Z")
        #expect(try !state.due(at: date("2026-11-24T09:01:00Z"), config: weekly).isDue)
        #expect(try state.due(at: date("2026-12-01T09:00:00Z"), config: weekly).isDue)
    }

    @Test func automaticRunRequiresOptInAndSharesTheCLIGate() async throws {
        let config = temporaryURL()
        let directory = temporaryURL()
        defer {
            try? FileManager.default.removeItem(at: config)
            try? FileManager.default.removeItem(at: directory)
        }
        let now = { date("2026-11-23T20:00:00Z") }
        let platform = FakePlatform([])
        let runner = UpdaterProcess(searchPath: directory.path) { args, _ in
            try #require(args == [BackendRegistry.defaultGoogleUpdater, "--print-tickets", "--user-store"])
            return processOutput()
        }
        let engine = NativeEngine(configURL: config, stateDirectory: directory, process: runner, platform: platform)
        let disabled = try await engine.execute(.run, apply: true, due: true, requireAutomaticRuns: true, now: now)
        #expect(try JSONDecoder().decode(RunReport.self, from: disabled.data).status == "not_due")
        #expect(platform.events.isEmpty)
        try Data(#"{"automatic_runs":true}"#.utf8).write(to: config)
        let scheduled = try await engine.execute(.run, apply: true, due: true, requireAutomaticRuns: true, now: now)
        #expect(try JSONDecoder().decode(RunReport.self, from: scheduled.data).apply)
        let cli = try await engine.execute(.run, apply: true, due: true, now: now)
        #expect(try JSONDecoder().decode(RunReport.self, from: cli.data).status == "not_due")
        #expect(platform.events == ["inventory"])
    }

    @Test(arguments: [("08:05", true), ("09:00", true), ("09:00", false)])
    func scheduledRunRechecksAnAppDespiteARecentCurrentResult(time: String, catchUp: Bool) async throws {
        let root = temporaryURL()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let config = root.appendingPathComponent("config.json")
        let app = sample()
        try Data("""
        {"automatic_runs":true,"hour":8,"timezone":"UTC","catch_up_missed_runs":\(catchUp),
         "restart_current":false,"apps":{"\(app.bundleID)":{"backend":"command","check":["/check"],"apply":["/apply"]}}}
        """.utf8).write(to: config)
        try FileManager.default.setAttributes([.modificationDate: date("2026-11-25T08:00:00Z")], ofItemAtPath: config.path)
        let now = date("2026-11-26T\(time):00Z")
        let client = EngineClient(configURL: config, stateDirectory: root)
        let cached = UpdateItem(name: app.name, bundleID: app.bundleID, path: app.path,
                                installedVersion: app.metadata.version, installedBuild: app.metadata.build,
                                isRunning: true, isMacAppStoreApp: false, repository: nil, status: .current, action: nil)
        let check = UpdateCheckCache(attemptedAt: now, checkedAt: now, items: [cached])
        try await client.saveUpdateCheck(check, configFingerprint: client.updateConfigFingerprint())
        let slot = ScheduleSlot(date: date("2026-11-26T08:00:00Z"), scope: .apps, automatic: catchUp)
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        let runner = UpdaterProcess(searchPath: root.path) { args, _ in
            if args.contains("--print-tickets") { return processOutput() }
            calls.withLock { $0.append(contentsOf: args) }
            return processOutput(stdout: #"{"state":"available","target_version":"2.0"}"#)
        }
        let engine = NativeEngine(configURL: config, stateDirectory: root, process: runner,
                                  platform: FakePlatform([app]), isPresent: { true })
        _ = try await engine.execute(.run, apply: true, due: true, requireAutomaticRuns: true,
                                     scheduledFor: slot, now: { now })
        #expect(calls.withLock { $0 } == ["/check", "/apply"])
    }

    @Test(arguments: ScheduleScope.allCases)
    func missedMorningRunCatchesUpOnceWithTheSelectedScope(scope: ScheduleScope) async throws {
        let root = temporaryURL()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let brew = root.appendingPathComponent("brew")
        try Data().write(to: brew)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: brew.path)
        let config = root.appendingPathComponent("config.json")
        try Data(#"{"automatic_runs":true,"hour":8,"timezone":"UTC","schedule_scope":"\#(scope.rawValue)"}"#.utf8)
            .write(to: config)
        let state = root.appendingPathComponent("state")
        let version = OSAllocatedUnfairLock(initialState: "1.0")
        let upgrades = OSAllocatedUnfairLock(initialState: 0)
        let refreshes = OSAllocatedUnfairLock(initialState: 0)
        let runner = UpdaterProcess(searchPath: root.path) { args, _ in
            let output: String
            switch args {
            case [brew.path, "--caskroom"]:
                output = root.appendingPathComponent("Caskroom").path
            case [brew.path, "info", "--json=v2", "--installed"]:
                let active = version.withLock { $0 }
                output = #"{"formulae":[{"name":"example","installed":[{"version":"\#(active)"}]}],"casks":[]}"#
            case freshBrewCheck(brew.path), [brew.path, "outdated", "--json=v2"]:
                if args == freshBrewCheck(brew.path) { refreshes.withLock { $0 += 1 } }
                output = #"{"formulae":[{"name":"example","current_version":"2.0"}],"casks":[]}"#
            case ["/usr/bin/env", "HOMEBREW_NO_ASK=1", "HOMEBREW_NO_AUTO_UPDATE=1", brew.path, "upgrade", "--formula", "example"]:
                upgrades.withLock { $0 += 1 }
                version.withLock { $0 = "2.0" }
                output = ""
            default: throw EngineFailure("Unexpected command.")
            }
            return ProcessOutput(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
        }
        let app = sample()
        let platform = FakePlatform([app])
        let engine = NativeEngine(configURL: config, stateDirectory: state, process: runner, platform: platform)
        let early = try await engine.execute(.run, apply: true, due: true, now: { date("2026-11-26T07:59:00Z") })
        #expect(try JSONDecoder().decode(RunReport.self, from: early.data).status == "not_due")
        let catchUp = try await engine.execute(.run, apply: true, due: true, requireAutomaticRuns: true,
                                         now: { date("2026-11-26T09:00:00Z") })
        let results = try JSONDecoder().decode(RunReport.self, from: catchUp.data).results
        #expect(results.contains { $0.bundleID == app.bundleID } == (scope != .brew))
        #expect(results.contains { $0.bundleID == "brew:formula:example" && $0.status == .updated } == (scope != .apps))
        let later = try await engine.execute(.run, apply: true, due: true, now: { date("2026-11-26T09:30:00Z") })
        #expect(try JSONDecoder().decode(RunReport.self, from: later.data).status == "not_due")
        #expect(upgrades.withLock { $0 } == (scope == .apps ? 0 : 1))
        #expect(refreshes.withLock { $0 } == (scope == .apps ? 0 : 1))
    }

    @Test func lockExcludesOtherRunsAndReportsArePrivate() throws {
        let directory = temporaryURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = NativeState(directory: directory)
        try state.withLock { () -> Void in
            #expect(throws: EngineFailure("Another Evergreen run is active")) { try state.withLock {} }
        }
        let report = try NativeState.json(["apply": true, "results": []] as [String: Any])
        try state.withLock {
            try state.save(report)
            try state.save(report)
        }
        let latest = directory.appendingPathComponent("latest.json")
        let permissions = try FileManager.default.attributesOfItem(atPath: latest.path)[.posixPermissions] as? NSNumber
        #expect(permissions?.intValue == 0o600)
        #expect(try state.status() == report)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("runs").path).count == 2)
    }

    @Test func cliReportsStatusAndRejectsRemovedDryRunFlag() async throws {
        let dir = temporaryURL()
        let output = await EvergreenCommandLine.run(["--state-dir", dir.path, "status"])
        #expect(output.exitCode == 0)
        #expect(try JSONDecoder().decode(RunReport.self, from: output.stdout).isNeverRun)
        #expect(await EvergreenCommandLine.run(["run", "--dry-run"]).exitCode == 2)
        let config = temporaryURL()
        defer { try? FileManager.default.removeItem(at: config) }
        try Data(#"{"hour":99}"#.utf8).write(to: config)
        let invalid = await EvergreenCommandLine.run(["inventory", "--config", config.path])
        #expect(invalid.exitCode == 1)
        #expect(try JSONDecoder().decode(EngineErrorPayload.self, from: invalid.stderr).status == "error")
    }

    @Test func readsExistingConfigAndRejectsUnsafeTypes() throws {
        let file = temporaryURL()
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(#"{"exclude":["com.old.*"],"whitelist":["com.new.*"],"timezone":"US/Pacific","quit_timeout_seconds":1.5,"apps":{"com.docker.docker":{"allow_workload_interruption":false}}}"#.utf8).write(to: file)
        let config = try EngineConfiguration(url: file)
        #expect(config.whitelisted("com.old.Editor"))
        #expect(config.whitelisted("com.new.Editor"))
        #expect(!config.whitelisted("com.New.Editor"))
        #expect(config.timeZoneID == "US/Pacific")
        #expect(config.quitTimeout == 1.5)
        try Data(#"{"apps":{"com.docker.docker":{"allow_workload_interruption":"false"}}}"#.utf8).write(to: file)
        #expect(throws: EngineFailure("com.docker.docker.allow_workload_interruption must be a boolean")) {
            try EngineConfiguration(url: file)
        }
    }
}

@Suite struct CoordinatorTests {
    @Test func skipsAppsWithoutUpdatersUnlessRestartsAreEnabled() throws {
        let app = sample()
        let platform = FakePlatform([app])
        let coordinator = try makeCoordinator(platform) { _ in UpdateBackend(kind: .restart, process: UpdaterProcess()) }
        let preview = coordinator.handle(app, apply: false)
        let applied = coordinator.handle(app, apply: true)
        #expect(preview.status == .unsupported)
        #expect(applied.status == preview.status)
        #expect(applied.detail == preview.detail)
        #expect(platform.events.isEmpty)
    }

    @Test func defersRefusedQuitBeforeInstallation() throws {
        let app = sample()
        let platform = FakePlatform([app])
        platform.allowsQuit = false
        let commands = OSAllocatedUnfairLock(initialState: [[String]]())
        let runner = UpdaterProcess { argv, _ in
            commands.withLock { $0.append(argv) }
            return processOutput()
        }
        let coordinator = try makeCoordinator(platform) { _ in UpdateBackend(kind: .sparkle, process: runner, executable: "/sparkle") }
        #expect(coordinator.handle(app, apply: true).status == .deferred)
        #expect(platform.events == ["current", "signer", "quit"])
        #expect(commands.withLock { $0.map { $0[2] } } == ["--probe"])
    }

    @Test(arguments: [true, false])
    func sparkleNoUpdateStillVerifies(stillOffered: Bool) throws {
        let app = sample()
        let platform = FakePlatform([app])
        let installs = OSAllocatedUnfairLock(initialState: 0)
        let runner = UpdaterProcess { argv, _ in
            if argv[2] == "--probe" {
                return processOutput(code: installs.withLock { $0 == 0 } || stillOffered ? 0 : 4)
            }
            installs.withLock { $0 += 1 }
            return processOutput(code: 4)
        }
        let coordinator = try makeCoordinator(platform) { _ in UpdateBackend(kind: .sparkle, process: runner, executable: "/sparkle") }
        let result = coordinator.handle(app, apply: true)
        #expect(result.status == (stillOffered ? .deferred : .checkedAndRelaunched))
        if stillOffered {
            #expect(UpdateCatalog.installFailureMessage(for: result).contains("still available"))
        }
        #expect(installs.withLock { $0 } == 1)
        #expect(result.updateOutcome == "no_update")
        #expect(result.newPIDs == [20])
        #expect(platform.events.contains("signature"))
        #expect(platform.events.contains("verify"))
    }

    @Test func googleCheckUsesScopedReadOnlyOfferAndNeverInstallsWhenCurrent() throws {
        let root = temporaryURL()
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = root.appendingPathComponent("Helpers/GoogleSoftwareUpdate.bundle/Contents/Helpers/ksadmin")
        let updater = root.appendingPathComponent("MacOS/GoogleUpdater")
        for file in [helper, updater] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
        }
        let app = sample(id: "com.google.Chrome")
        let commands = OSAllocatedUnfairLock(initialState: [[String]]())
        let runner = UpdaterProcess { args, _ in
            commands.withLock { $0.append(args) }
            switch args[1] {
            case "--print-tickets":
                return processOutput(stdout: "productID=com.google.Chrome\nversion=1.0\nxc=<KSPathExistenceChecker:0x1 path=\(app.path)>")
            case "--list": return processOutput(stdout: "Available updates: (\n)\n")
            default: Issue.record("Unexpected installer command"); return processOutput(code: 1)
            }
        }
        let backend = UpdateBackend(kind: .google, process: runner, executable: helper.path, identifier: app.bundleID)
        #expect(try backend.check(app).state == .current)
        let platform = FakePlatform([app])
        let configFile = root.appendingPathComponent("config.json")
        try Data(#"{"restart_current":false}"#.utf8).write(to: configFile)
        let coordinator = UpdateCoordinator(platform: platform, config: try EngineConfiguration(url: configFile)) { _ in backend }
        let result = coordinator.handle(app, apply: true)
        #expect(result.status == .current)
        #expect(result.problem == nil)
        #expect(!platform.events.contains("quit"))
        #expect(commands.withLock { $0.allSatisfy { $0.suffix(3) == ["--productid", app.bundleID, "--user-store"] } })
    }

    @Test func googleChangedOfferCannotInstall() throws {
        let root = temporaryURL()
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = root.appendingPathComponent("Helpers/GoogleSoftwareUpdate.bundle/Contents/Helpers/ksadmin")
        for file in [helper, root.appendingPathComponent("MacOS/GoogleUpdater")] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
        }
        let app = sample(id: "com.google.Chrome")
        let runner = UpdaterProcess { args, _ in
            switch args[1] {
            case "--print-tickets":
                return processOutput(stdout: "productID=com.google.Chrome\nversion=1.0\nxc=<KSPathExistenceChecker:0x1 path=\(app.path)>")
            case "--list":
                return processOutput(stdout: """
                Available updates: (
                    {
                    kServerProductID = "com.google.chrome";
                    kServerDisplayVersion = "3.0.1";
                    kServerVersion = "3.0.1";
                    }
                )
                """)
            default: Issue.record("Unexpected installer command"); return processOutput(code: 1)
            }
        }
        let backend = UpdateBackend(kind: .google, process: runner, executable: helper.path, identifier: app.bundleID)
        #expect(try UpdateCatalog.recheck(app, using: backend, reviewedVersion: "3.0.1").target == "3.0.1")
        #expect(throws: EngineFailure.self) { try UpdateCatalog.recheck(app, using: backend, reviewedVersion: "2.0") }
        #expect(throws: EngineFailure.self) { try backend.apply(app, reviewedTarget: "2.0") }
    }

    @Test func googleOfferIsRecheckedAndAppliedExactlyOnce() throws {
        let root = temporaryURL()
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = root.appendingPathComponent("Helpers/GoogleSoftwareUpdate.bundle/Contents/Helpers/ksadmin")
        for file in [helper, root.appendingPathComponent("MacOS/GoogleUpdater")] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
        }
        let app = sample(id: "com.google.Chrome")
        let installs = OSAllocatedUnfairLock(initialState: 0)
        let runner = UpdaterProcess { args, _ in
            #expect(args.suffix(3) == ["--productid", app.bundleID, "--user-store"])
            switch args[1] {
            case "--print-tickets":
                return processOutput(stdout: "productID=com.google.Chrome\nversion=1.0\nxc=<KSPathExistenceChecker:0x1 path=\(app.path)>")
            case "--list":
                if installs.withLock({ $0 }) != 0 { return processOutput(stdout: "Available updates: (\n)\n") }
                return processOutput(stdout: """
                Available updates: (
                    {
                    kServerProductID = "com.google.Chrome";
                    kServerDisplayVersion = "2.0.1";
                    kServerVersion = "2.0.1";
                    }
                )
                """)
            case "--install":
                installs.withLock { $0 += 1 }
                return processOutput()
            default: Issue.record("Unexpected command"); return processOutput(code: 1)
            }
        }
        let backend = UpdateBackend(kind: .google, process: runner, executable: helper.path, identifier: app.bundleID)
        #expect(try backend.check(app).target == "2.0.1")
        _ = try backend.apply(app, reviewedTarget: "2.0.1")
        #expect(backend.remainingUpdate(app) == nil)
        #expect(try backend.apply(app, reviewedTarget: "2.0.1")?.outcome == "no_update")
        #expect(installs.withLock { $0 } == 1)
    }

    @Test(arguments: ["Docker Desktop 4.103.0 is already the latest version", "Couldn’t check for updates"])
    func dockerCoordinatorDoesNotApplyWithoutConfirmedOffer(output: String) throws {
        let root = temporaryURL()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let configFile = root.appendingPathComponent("config.json")
        try Data(#"{"restart_current":false,"restart_unmanaged":true,"apps":{"com.docker.docker":{"allow_workload_interruption":true}}}"#.utf8).write(to: configFile)
        let app = sample(id: "com.docker.docker")
        let platform = FakePlatform([app])
        let runner = UpdaterProcess { args, _ in
            #expect(args == ["/docker", "desktop", "update", "--check-only"])
            return processOutput(stdout: output)
        }
        let coordinator = UpdateCoordinator(platform: platform, config: try EngineConfiguration(url: configFile)) { _ in
            UpdateBackend(kind: .docker, process: runner, executable: "/docker")
        }
        let outcome = coordinator.handle(app, apply: true)
        #expect(outcome.status == (output.contains("latest version") ? .current : .unsupported))
        #expect(!outcome.attemptedUpdate)
        #expect(!platform.events.contains("quit"))
    }

    @Test func uncertainInstallerNeverReopensOrRetries() throws {
        let app = sample()
        let platform = FakePlatform([app])
        let runner = UpdaterProcess { argv, _ in
            if argv[2] == "--probe" { return processOutput() }
            throw UpdaterTimeout(command: "sparkle")
        }
        let coordinator = try makeCoordinator(platform) { _ in UpdateBackend(kind: .sparkle, process: runner, executable: "/sparkle") }
        let result = coordinator.handle(app, apply: true)
        #expect(result.status == .uncertain)
        #expect(!platform.events.contains("relaunch"))
    }

    @Test(arguments: [true, false]) func failedInstallerOnlyReopensWhenSignatureStillMatches(valid: Bool) throws {
        let app = sample()
        let platform = FakePlatform([app])
        platform.signatureValid = valid
        let runner = UpdaterProcess { argv, _ in processOutput(code: argv[2] == "--probe" ? 0 : 1) }
        let coordinator = try makeCoordinator(platform) { _ in UpdateBackend(kind: .sparkle, process: runner, executable: "/sparkle") }
        #expect(coordinator.handle(app, apply: true).status == .failed)
        #expect(platform.events.contains("signature"))
        #expect(platform.events.contains("relaunch") == valid)
        #expect(platform.events.contains("verify") == valid)
    }

    @Test func originalProcessMustStillBeRunning() throws {
        let app = sample()
        let platform = FakePlatform([app])
        platform.running = []
        let coordinator = try makeCoordinator(platform) { _ in UpdateBackend(kind: .sparkle, process: UpdaterProcess()) }
        #expect(coordinator.handle(app, apply: true).status == .skipped)
        #expect(platform.events == ["current"])
    }

    private func makeCoordinator(_ platform: FakePlatform, backend: @escaping (ManagedApp) throws -> UpdateBackend) throws
    -> UpdateCoordinator {
        UpdateCoordinator(platform: platform, config: try EngineConfiguration(url: nil), backend: backend)
    }
}

final class FakePlatform: ApplicationPlatform {
    let apps: [ManagedApp]
    var events: [String] = []
    var running: [AppProcess]
    var inventoryError: EngineFailure?
    var allowsQuit = true
    var signatureValid = true

    init(_ apps: [ManagedApp]) {
        self.apps = apps
        running = apps.flatMap(\.processes)
    }

    func inventory() throws -> [ManagedApp] {
        events.append("inventory")
        if let inventoryError { throw inventoryError }
        return apps
    }

    func current(_ app: ManagedApp) throws -> [AppProcess] {
        events.append("current")
        return running.filter { $0.bundleID == app.bundleID && $0.path == app.path }
    }

    func quit(_ app: ManagedApp) throws -> Bool {
        events.append("quit")
        if allowsQuit { running.removeAll { $0.path == app.path } }
        return allowsQuit
    }

    func relaunch(_ app: ManagedApp) throws { events.append("relaunch") }

    func verify(_ app: ManagedApp, since: Date, target: String) throws -> (BundleMetadata, [Int]) {
        events.append("verify")
        return (app.metadata, [20])
    }

    func signer(_ app: ManagedApp) throws -> String {
        events.append("signer")
        return "TEAM"
    }

    func checkSignature(_ app: ManagedApp, expectedTeam: String) throws {
        events.append("signature")
        if !signatureValid { throw EngineFailure("signature mismatch") }
    }
}

func sample(id: String = "com.example.App", path: String = "/Applications/Sample.app", hints: [String] = []) -> ManagedApp {
    let executable = path + "/Contents/MacOS/Sample"
    return ManagedApp(bundleID: id, name: "Sample", path: path,
                      processes: [AppProcess(bundleID: id, name: "Sample", path: path, pid: 10, launched: 1, executable: executable)],
                      metadata: BundleMetadata(version: "1.0", build: "10", executable: executable, fingerprint: "fixture",
                                               hints: hints, executableSource: "plist"), stale: false)
}

func processOutput(code: Int32 = 0, stdout: String = "", stderr: String = "") -> ProcessOutput {
    ProcessOutput(exitCode: code, stdout: Data(stdout.utf8), stderr: Data(stderr.utf8))
}

@Test func runLockHoldKeepsRunsFromStartingUntilReleased() throws {
    let directory = temporaryURL()
    defer { try? FileManager.default.removeItem(at: directory) }
    let state = NativeState(directory: directory)
    let client = EngineClient(configURL: directory.appendingPathComponent("config.json"), stateDirectory: directory)

    let hold = try #require(client.holdRunLock())
    #expect(client.holdRunLock() == nil)
    #expect(throws: EngineFailure("Another Evergreen run is active")) { try state.withLock {} }

    hold.release()
    hold.release()
    try state.withLock {
        #expect(client.holdRunLock() == nil)
    }
    let next = try #require(client.holdRunLock())
    next.release()
}

func temporaryURL() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("evergreen-tests-\(UUID().uuidString)")
}

func date(_ str: String) -> Date { ISO8601DateFormatter().date(from: str)! }

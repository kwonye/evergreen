import Foundation
import Testing
@testable import EvergreenKit

struct UpdateProblemsTests {
    private func row(_ status: UpdateItem.Status, _ action: UpdateItem.Action? = nil) -> UpdateItem {
        UpdateItem(name: "Sensitive", bundleID: "com.example.App", path: "/private/Fixture.app",
                   installedVersion: "1.2", isRunning: true, isMacAppStoreApp: false,
                   repository: nil, status: status, action: action, detail: "private error", sourceLabel: "private repo")
    }

    @Test func failedChecksClassifyWithoutNamesAndSkipIntentionalActions() throws {
        let problems = UpdateProblems()
        for item in [row(.current), row(.readyToCheck), row(.managedElsewhere), row(.excluded),
                     row(.available, .install), row(.available, .enableStoreUpdates), row(.newerRelease, .install),
                     row(.openUpdater, .install)] {
            problems.checked(item)
        }
        problems.installFailed(row(.available), error: CancellationError())
        #expect(problems.entries.isEmpty)
        for item in [row(.failed), row(.failed), row(.inconclusive), row(.checkInApp),
                     row(.openUpdater, .openStore), row(.newerRelease, .openApp), row(.available)] {
            problems.checked(item)
        }
        problems.installed(row(.inconclusive))
        problems.installFailed(row(.available), error: EngineFailure("sensitive detail"))
        #expect(problems.entries.count == 5)
        #expect(Set(problems.entries.map(\.reason)) == [.check, .missing, .manual, .install, .verify])
        #expect(problems.entries.allSatisfy { $0.target == "3f266b2f44f3344e" && $0.route == "app" })
    }

    @Test func managerFailuresDoNotFingerprintEveryInstalledPackage() throws {
        let problems = UpdateProblems()
        let runner = UpdaterProcess { _, _ in throw EngineFailure("private error") }
        let manager = PackageManagers.make(.npm, executable: "/fixture/npm", process: runner)
        #expect(PackageManagers.installed([manager], problems: problems).isEmpty)
        for name in ["example", "second"] {
            let package = try #require(ManagedPackage(manager: .npm, name: name))
            let item = UpdateItem(name: name, bundleID: nil, path: nil, package: package,
                                  installedVersion: "1.0", isRunning: false, isMacAppStoreApp: false,
                                  repository: nil, status: .failed, action: nil)
            problems.checked(item)
            problems.installFailed(item, error: EngineFailure("private error"))
        }
        #expect(problems.entries.count == 4)
        #expect(problems.entries.allSatisfy { $0.route == "npm" })
        #expect(problems.entries.filter { $0.target == nil }.map(\.reason).sorted { $0.rawValue < $1.rawValue } == [.check, .listing])
        #expect(problems.entries.filter { $0.reason == .install && $0.target != nil }.count == 2)
    }

    @Test(arguments: [true, false])
    func onlyAnAttemptedInstallCanFailVerificationOnRestart(current: Bool) throws {
        let app = sample()
        let platform = FakePlatform([app])
        let runner = UpdaterProcess { args, _ in
            args == ["/check"] ? processOutput(stdout: current ? #"{"state":"current"}"# : #"{"state":"available","target_version":"2"}"#)
                               : processOutput()
        }
        let coordinator = UpdateCoordinator(platform: platform, config: try EngineConfiguration(url: nil)) { _ in
            UpdateBackend(kind: .command, process: runner, checkArguments: ["/check"], applyArguments: ["/apply"])
        }
        let result = coordinator.handle(app, apply: true)
        #expect(result.status == .checkedAndRelaunched)
        #expect(result.problem == (current ? nil : .verify))
    }

    @Test func scheduledClassificationRespectsCancellationAndSafety() {
        let problems = UpdateProblems()
        var result = AppOutcome(app: sample())
        result.backend = "/private/script"
        for status: ResultStatus in [.blocked, .current, .deferred, .skipped, .excluded, .planned, .updated, .updatedAndRelaunched] {
            result.status = status
            problems.scheduled(result)
        }
        result.status = .checkedAndRelaunched
        result.updateOutcome = "no_update"
        problems.scheduled(result)
        result.status = .deferred
        result.wasCancelled = true
        result.verification = "sensitive"
        problems.scheduled(result)
        #expect(problems.entries.isEmpty)
        result.wasCancelled = false
        for status: ResultStatus in [.deferred, .unsupported, .uncertain, .failed] {
            result.status = status
            problems.scheduled(result)
        }
        #expect(Set(problems.entries.map(\.reason)) == [.verify, .missing, .uncertain, .check])
        #expect(problems.entries.allSatisfy { $0.route == "app" && $0.target == "3f266b2f44f3344e" })
    }

    @Test func failedScheduledCheckIsCollectedOnceWithoutChangingTheReport() async throws {
        let directory = temporaryURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let config = directory.appendingPathComponent("config.json")
        try Data(#"{"apps":{"com.example.App":{"backend":"command","check":["/check"],"apply":["/apply"]}}}"#.utf8).write(to: config)
        let runner = UpdaterProcess(searchPath: directory.path) { _, _ in throw EngineFailure("fixture") }
        let engine = NativeEngine(configURL: config, stateDirectory: directory, process: runner, platform: FakePlatform([sample()]))
        let now = { date("2026-11-20T20:00:00Z") }
        let problems = UpdateProblems()
        let run = try await engine.execute(.run, apply: true, due: true, problems: problems, now: now)
        #expect(try JSONDecoder().decode(RunReport.self, from: run.data).results.map(\.status) == [.failed])
        #expect(problems.entries.map(\.reason) == [.check])
        #expect(problems.entries.first?.route == "command")
        let next = UpdateProblems()
        _ = try await engine.execute(.run, apply: true, due: true, problems: next, now: now)
        #expect(next.entries.isEmpty)
    }
}

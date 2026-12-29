import Foundation
import Testing
@testable import EvergreenKit

struct UpdateCheckCacheTests {
    @Test func metadataChecksRequireRevalidationEvenForRecentResponses() throws {
        let url = try #require(URL(string: "https://example.com/releases"))
        let request = URLRequest.updateMetadata(url, timeout: 12)
        #expect(request.cachePolicy == .reloadRevalidatingCacheData)
        #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-cache")
        #expect(request.timeoutInterval == 12)
    }

    @Test func automaticCooldownSurvivesReloadAndEndsAtOneHour() async throws {
        let directory = temporaryURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = directory.appendingPathComponent("config.json")
        let initial = EngineClient(configURL: config, stateDirectory: directory)
        let time = Date(timeIntervalSince1970: 1_000)
        let snapshot = UpdateCheckCache(attemptedAt: time, checkedAt: time, items: [])
        try await initial.saveUpdateCheck(snapshot, configFingerprint: initial.updateConfigFingerprint())

        let reopened = EngineClient(configURL: config, stateDirectory: directory)
        let saved = try #require(await reopened.cachedUpdateCheck())
        #expect(saved.matchesConfig)
        #expect(!saved.check.allowsAutomaticCheck(at: time.addingTimeInterval(3_599)))
        #expect(saved.check.allowsAutomaticCheck(at: time.addingTimeInterval(3_600)))
        try Data("{}".utf8).write(to: config)
        #expect(await reopened.cachedUpdateCheck()?.matchesConfig == false)
    }

    @Test func reportSavedAfterCheckStartedInvalidatesTheDiskCache() async throws {
        let directory = temporaryURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = EngineClient(configURL: directory.appendingPathComponent("config.json"), stateDirectory: directory)
        let state = NativeState(directory: directory)
        let start = Date().addingTimeInterval(-60)
        try state.save(NativeState.json(["apply": true, "results": []] as [String: Any]))
        let stale = UpdateCheckCache(attemptedAt: start, checkedAt: Date(), items: [])
        try await client.saveUpdateCheck(stale, configFingerprint: "")
        #expect(await client.cachedUpdateCheck() == nil)
        let fresh = UpdateCheckCache(attemptedAt: Date().addingTimeInterval(1), checkedAt: nil, items: [])
        try await client.saveUpdateCheck(fresh, configFingerprint: "")
        #expect(await client.cachedUpdateCheck()?.matchesConfig == true)
    }

    @Test func backgroundReportDuringScanForcesOneFreshCheckWhenIdle() {
        let launch = Date(timeIntervalSince1970: 10_000)
        var queue = UpdateRefreshQueue()
        #expect(queue.takeIfReady(true, at: launch) == .check)
        queue.request(.inventory)
        queue.request(.check)
        queue.request(.check)
        queue.request(.inventory)
        #expect(queue.takeIfReady(false, at: launch.addingTimeInterval(10)) == nil)
        let completed = launch.addingTimeInterval(20)
        #expect(queue.takeIfReady(true, at: completed) == .check)
        #expect(queue.takeIfReady(true, at: completed) == nil)
        queue.request(.inventory)
        #expect(queue.takeIfReady(true, at: completed.addingTimeInterval(1_000)) == .inventory)
        #expect(queue.takeIfReady(true, at: completed.addingTimeInterval(3_599)) == nil)
        #expect(queue.takeIfReady(true, at: completed.addingTimeInterval(3_600)) == .check)
        queue.request(.check)
        #expect(queue.takeIfReady(true, at: completed.addingTimeInterval(3_601)) == .check)
    }

    @Test func restoreKeepsLiveIdentityAndExclusions() {
        func item(_ version: String, running: Bool, status: UpdateItem.Status, action: UpdateItem.Action?) -> UpdateItem {
            UpdateItem(name: "Example", bundleID: "example.app", path: "/Applications/Example.app",
                       installedVersion: version, isRunning: running, isMacAppStoreApp: false,
                       repository: nil, status: status, action: action)
        }
        let cached = item("1.0", running: false, status: .available, action: .install)
        let snapshot = UpdateCheckCache(attemptedAt: Date(), checkedAt: Date(), items: [cached])
        let inventory = item("1.0", running: true, status: .readyToCheck, action: nil)
        let restored = snapshot.restore(into: [inventory])[0]
        #expect(restored.isRunning)
        #expect(restored.action == .install)
        for (bundle, store) in [("other.app", false), ("example.app", true)] {
            let replacement = UpdateItem(name: "Replacement", bundleID: bundle, path: inventory.path,
                                         installedVersion: "1.0", isRunning: false, isMacAppStoreApp: store,
                                         repository: nil, status: .readyToCheck, action: nil)
            #expect(snapshot.restore(into: [replacement]) == [replacement])
        }
        var rebuilt = inventory
        rebuilt.installedBuild = "102"
        #expect(snapshot.restore(into: [rebuilt]) == [rebuilt])
        let changed = item("2.0", running: true, status: .readyToCheck, action: nil)
        let excluded = item("1.0", running: true, status: .excluded, action: nil)
        #expect(snapshot.restore(into: [changed, excluded]) == [changed, excluded])
    }

    @Test func restorePreservesSourceLabel() {
        let cached = UpdateItem(name: "Example", bundleID: "example.app", path: "/Applications/Example.app",
                                installedVersion: "1.0", isRunning: false, isMacAppStoreApp: false,
                                repository: nil, status: .available, action: .install,
                                offeredVersion: "2.0", sourceLabel: "GitHub · example/app")
        let snapshot = UpdateCheckCache(attemptedAt: Date(), checkedAt: Date(), items: [cached])
        let inventory = UpdateItem(name: "Example", bundleID: "example.app", path: "/Applications/Example.app",
                                   installedVersion: "1.0", isRunning: false, isMacAppStoreApp: false,
                                   repository: nil, status: .readyToCheck, action: nil,
                                   sourceLabel: "Homebrew catalog")
        let restored = snapshot.restore(into: [inventory])[0]
        #expect(restored.sourceLabel == "GitHub · example/app")
    }

    @Test func installProgressSummaryFormatsPhasesAndDownloadBytes() {
        #expect(InstallProgress(phase: .preparing).summary == "Preparing…")
        #expect(InstallProgress(phase: .verifying).summary == "Verifying…")
        #expect(InstallProgress(phase: .installing).summary == "Installing…")
        #expect(InstallProgress(phase: .reopening).summary == "Reopening…")
        #expect(InstallProgress(phase: .downloading, fractionCompleted: 0.42).summary == "Downloading 42%…")
        let bytesSummary = InstallProgress(phase: .downloading, fractionCompleted: 0.5,
                                           bytesCompleted: 50_000_000, totalBytes: 100_000_000).summary
        #expect(bytesSummary.hasPrefix("Downloading 50% · "))
        #expect(bytesSummary.contains("/"))
    }
}

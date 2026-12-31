import Foundation
import Testing
@testable import EvergreenApp
@testable import EvergreenKit

@MainActor
struct UpdateWorkflowTests {
    private func appModel() -> AppModel {
        var options = LaunchOptions()
        options.snapshotDirectory = "/fixtures/snapshots"
        return AppModel(launchOptions: options)
    }

    private func appItem(_ name: String, version: String = "1.0", offered: String = "2.0", store: Bool = false) -> UpdateItem {
        UpdateItem(name: name, bundleID: "example.\(name.lowercased())", path: "/fixtures/\(name).app",
                   installedVersion: version, isRunning: false, isMacAppStoreApp: store,
                   repository: nil, status: .available, action: .install, offeredVersion: offered)
    }

    private func brewItem(_ name: String, version: String = "1.0", offered: String = "1.1") -> UpdateItem {
        UpdateItem(name: name, bundleID: nil, path: nil,
                   package: ManagedPackage(name: name, kind: .formula),
                   installedVersion: version, isRunning: false, isMacAppStoreApp: false,
                   repository: nil, status: .available, action: .install, offeredVersion: offered)
    }

    private func updatedCopy(_ item: UpdateItem) -> UpdateItem {
        UpdateItem(name: item.name, bundleID: item.bundleID, path: item.path,
                   package: item.package,
                   installedVersion: item.offeredVersion.isEmpty ? "2.0" : item.offeredVersion,
                   isRunning: item.isRunning, isMacAppStoreApp: item.isMacAppStoreApp,
                   repository: item.repository, status: .current, action: nil,
                   detail: "Update installed.", sourceLabel: item.sourceLabel)
    }

    @Test func reviewedOfferDoesNotFollowAChangedInstallationOrRelease() {
        let target = appItem("Example")
        var rebuilt = target
        rebuilt.installedBuild = "3"
        #expect(UpdatesModel.matchesOffer(target, target))
        #expect(!UpdatesModel.matchesOffer(rebuilt, target))
        #expect(!UpdatesModel.matchesOffer(appItem("Example", offered: "2.1"), target))
        #expect(!UpdatesModel.matchesOffer(appItem("Example", store: true), target))
        var rerouted = target
        rerouted.routeID = "new command"
        #expect(!UpdatesModel.matchesOffer(rerouted, target))
        rerouted = target
        rerouted.sourceID = "different listing"
        #expect(!UpdatesModel.matchesOffer(rerouted, target))
        #expect(!UpdatesModel.matchesOffer(brewItem("Example", version: "1.1"), brewItem("Example")))
    }

    @Test func rowFailuresRecordDismissAndClearOnRetry() async {
        let app = appModel()
        let updates = app.updates
        let target = appItem("Sketchpad", store: true)
        var outcome = AppOutcome(name: "Sketchpad", bundleID: "example.sketchpad", status: .failed, detail: "")
        outcome.phase = .installing
        let failure = UpdateCatalog.installFailure(for: outcome)

        await updates.performInstall([target], asBatch: false) { _ in throw failure }

        let recorded = updates.rowFailures[target.id]
        #expect(recorded?.message == failure.message)
        #expect(recorded?.recommendsHistory == true)
        #expect(recorded?.offersAppStore == true)

        updates.dismissFailure(for: target.id)
        #expect(updates.rowFailures[target.id] == nil)

        await updates.performInstall([target], asBatch: false) { _ in throw failure }
        #expect(updates.rowFailures[target.id] != nil)

        await updates.performInstall([target], asBatch: false) { item in updatedCopy(item) }
        #expect(updates.rowFailures[target.id] == nil)
    }

    @Test func failedAttemptCannotFollowAReplacementOfferOrClaimSuccess() async throws {
        let app = appModel()
        let updates = app.updates
        let target = appItem("Canvas")
        let other = brewItem("terminalkit")
        await updates.performInstall([target, other], asBatch: true) { item in
            if item.id == target.id { throw EngineFailure("Verification failed.") }
            return updatedCopy(item)
        }
        let failure = try #require(updates.rowFailures[target.id])
        #expect(failure.applies(to: target))
        #expect(!failure.applies(to: updatedCopy(target)))
        #expect(!failure.applies(to: appItem("Canvas", offered: "3.0")))
        var replaced = target
        replaced.routeID = "different route"
        #expect(!failure.applies(to: replaced))
        #expect(updates.recentUpdates.map(\.id) == [other.id])
        #expect(updates.error?.contains(target.name) == true)
    }

    @Test(arguments: [true, false])
    func retryDuringBatchReportsOnlyUnresolvedFailures(removeRetry: Bool) async {
        let app = appModel()
        let updates = app.updates
        let first = appItem("Canvas", store: true)
        let second = brewItem("terminalkit")
        var attempts = [String]()
        await updates.performInstall([first, second], asBatch: true) { item in
            attempts.append(item.id)
            if attempts.count == 1 { throw EngineFailure("Couldn’t update Canvas.") }
            if item.id == second.id {
                updates.enqueue(first)
                #expect(updates.isQueued(first.id))
                if removeRetry {
                    updates.dequeue(first.id)
                    #expect(updates.failure(for: first) != nil)
                }
            }
            return updatedCopy(item)
        }
        #expect(attempts == (removeRetry ? [first.id, second.id] : [first.id, second.id, first.id]))
        #expect(updates.offerAppStoreOnError == removeRetry)
        #expect((updates.error != nil) == removeRetry)
        #expect((updates.failure(for: first) != nil) == removeRetry)
        #expect(updates.recentUpdates.contains { $0.id == first.id } == !removeRetry)
    }

    @Test func recentUpdatesTracksCompletedVersionsAndClearsByScope() async {
        let app = appModel()
        let updates = app.updates
        let appTarget = appItem("Sketchpad", version: "1.2", offered: "1.3")
        let brewTarget = brewItem("ripgrep", version: "14.0", offered: "14.1")

        await updates.performInstall([appTarget, brewTarget], asBatch: true) { item in
            updatedCopy(item)
        }

        let softwareRecent = updates.recentUpdates(in: .software)
        let brewRecent = updates.recentUpdates(in: .packages)
        #expect(softwareRecent.count == 1)
        #expect(softwareRecent.first?.name == "Sketchpad")
        #expect(softwareRecent.first?.fromVersion == "1.2")
        #expect(softwareRecent.first?.toVersion == "1.3")
        #expect(brewRecent.count == 1)
        #expect(brewRecent.first?.name == "ripgrep")
        #expect(brewRecent.first?.fromVersion == "14.0")
        #expect(brewRecent.first?.toVersion == "14.1")

        updates.clearRecentUpdates(in: .software)
        #expect(updates.recentUpdates(in: .software).isEmpty)
        #expect(updates.recentUpdates(in: .packages).count == 1)
    }

    @Test func clickAheadQueueInstallsSequentiallyAndSupportsDequeue() async {
        let app = appModel()
        let updates = app.updates
        let alpha = appItem("Alpha")
        let beta = appItem("Beta")
        let gamma = appItem("Gamma")

        var installedNames: [String] = []
        var alphaStarted: CheckedContinuation<Void, Never>?
        var releaseAlpha: CheckedContinuation<Void, Never>?

        let runTask = Task { @MainActor in
            await updates.performInstall([alpha], asBatch: false) { item in
                installedNames.append(item.name)
                if item.name == "Alpha" {
                    alphaStarted?.resume()
                    await withCheckedContinuation { releaseAlpha = $0 }
                }
                return updatedCopy(item)
            }
        }

        await withCheckedContinuation { alphaStarted = $0 }
        #expect(updates.installingID == alpha.id)
        #expect(updates.canQueue(beta))
        updates.enqueue(beta)
        updates.enqueue(gamma)
        #expect(updates.isQueued(beta.id))
        #expect(updates.isQueued(gamma.id))

        updates.dequeue(gamma.id)
        #expect(!updates.isQueued(gamma.id))
        #expect(updates.isQueued(beta.id))

        releaseAlpha?.resume()
        await runTask.value

        #expect(installedNames == ["Alpha", "Beta"])
        #expect(updates.queuedItems.isEmpty)
        #expect(updates.installingID == nil)
    }

    @Test func stopAfterCurrentFinishesActiveItemAndSkipsRemaining() async {
        let app = appModel()
        let updates = app.updates
        let alpha = appItem("Alpha")
        let beta = appItem("Beta")

        var installedNames: [String] = []
        var alphaStarted: CheckedContinuation<Void, Never>?
        var releaseAlpha: CheckedContinuation<Void, Never>?

        let runTask = Task { @MainActor in
            await updates.performInstall([alpha, beta], asBatch: true) { item in
                installedNames.append(item.name)
                if item.name == "Alpha" {
                    alphaStarted?.resume()
                    await withCheckedContinuation { releaseAlpha = $0 }
                }
                return updatedCopy(item)
            }
        }

        await withCheckedContinuation { alphaStarted = $0 }
        #expect(updates.canStopAfterCurrent)
        #expect(updates.activeBatchProgress?.total == 2)
        updates.stopAfterCurrent()
        #expect(updates.isStoppingBatch)
        #expect(updates.activeBatchProgress?.current == 1)
        #expect(updates.activeBatchProgress?.total == 2)

        releaseAlpha?.resume()
        await runTask.value

        #expect(installedNames == ["Alpha"])
        #expect(updates.error == nil)
        #expect(updates.recentUpdates(in: .software).map(\.name) == ["Alpha"])
    }

    @Test func sidebarShortcutsFollowVisualOrder() {
        #expect(SidebarSection.all.shortcut == "1")
        #expect(SidebarSection.updates.shortcut == "2")
        #expect(SidebarSection.packages.shortcut == "3")
        #expect(SidebarSection.whitelist.shortcut == "4")
        #expect(SidebarSection.history.shortcut == "5")
    }

    @Test func allScopeIncludesBothAppsAndBrew() async {
        let app = appModel()
        let updates = app.updates
        let appTarget = appItem("Sketchpad", version: "1.2", offered: "1.3")
        let brewTarget = brewItem("ripgrep", version: "14.0", offered: "14.1")

        #expect(UpdatesModel.Scope.all.includes(appTarget))
        #expect(UpdatesModel.Scope.all.includes(brewTarget))

        await updates.performInstall([appTarget, brewTarget], asBatch: true) { item in
            updatedCopy(item)
        }
        #expect(updates.recentUpdates(in: .all).count == 2)
        updates.clearRecentUpdates(in: .all)
        #expect(updates.recentUpdates(in: .all).isEmpty)
    }

    @Test func batchTargetsUseQueuedItemsAndSupportDequeueAndDeduplication() async {
        let app = appModel()
        let updates = app.updates
        let alpha = appItem("Alpha")
        let beta = appItem("Beta")
        let gamma = appItem("Gamma")

        var installedNames: [String] = []
        var alphaStarted: CheckedContinuation<Void, Never>?
        var releaseAlpha: CheckedContinuation<Void, Never>?

        let runTask = Task { @MainActor in
            await updates.performInstall([alpha, beta, gamma, beta], asBatch: true) { item in
                installedNames.append(item.name)
                if item.name == "Alpha" {
                    alphaStarted?.resume()
                    await withCheckedContinuation { releaseAlpha = $0 }
                }
                return updatedCopy(item)
            }
        }

        await withCheckedContinuation { alphaStarted = $0 }
        #expect(updates.isQueued(beta.id))
        #expect(updates.isQueued(gamma.id))
        #expect(!updates.canQueue(beta))
        #expect(!updates.canQueue(gamma))
        #expect(updates.batchProgress(in: .software)?.current == 1)
        #expect(updates.batchProgress(in: .software)?.total == 3)

        updates.enqueue(beta)
        #expect(updates.batchProgress(in: .software)?.total == 3)

        updates.dequeue(beta.id)
        #expect(!updates.isQueued(beta.id))
        #expect(updates.batchProgress(in: .software)?.total == 2)

        releaseAlpha?.resume()
        await runTask.value

        #expect(installedNames == ["Alpha", "Gamma"])
        #expect(updates.queuedItems.isEmpty)
        #expect(updates.installingID == nil)
    }

    @Test func stopAfterCurrentDisablesFurtherQueueingAndKeepsCancelEnabled() async {
        let app = appModel()
        let updates = app.updates
        let alpha = appItem("Alpha")
        let beta = appItem("Beta")
        let gamma = appItem("Gamma")

        var installedNames: [String] = []
        var alphaStarted: CheckedContinuation<Void, Never>?
        var releaseAlpha: CheckedContinuation<Void, Never>?

        let runTask = Task { @MainActor in
            await updates.performInstall([alpha, beta], asBatch: true) { item in
                installedNames.append(item.name)
                if item.name == "Alpha" {
                    alphaStarted?.resume()
                    await withCheckedContinuation { releaseAlpha = $0 }
                }
                return updatedCopy(item)
            }
        }

        await withCheckedContinuation { alphaStarted = $0 }
        #expect(updates.canQueue(gamma))
        #expect(updates.canStopAfterCurrent)
        #expect(updates.canCancelInstall)

        updates.stopAfterCurrent()
        #expect(updates.isStoppingAfterCurrent)
        #expect(!updates.isCancellingInstall)
        #expect(updates.isStoppingBatch)
        #expect(!updates.canStopAfterCurrent)
        #expect(!updates.canQueue(gamma))
        #expect(updates.canCancelInstall)
        #expect(updates.queuedItems.isEmpty)

        updates.enqueue(gamma)
        #expect(updates.queuedItems.isEmpty)

        releaseAlpha?.resume()
        await runTask.value

        #expect(installedNames == ["Alpha"])
    }

    @Test func cancelCurrentInstallDisablesCancelAndQueueAndClearsQueue() async {
        let app = appModel()
        let updates = app.updates
        let alpha = appItem("Alpha")
        let beta = appItem("Beta")
        let gamma = appItem("Gamma")

        var alphaStarted: CheckedContinuation<Void, Never>?
        var releaseAlpha: CheckedContinuation<Void, Never>?

        let runTask = Task { @MainActor in
            await updates.performInstall([alpha, beta], asBatch: true) { item in
                if item.name == "Alpha" {
                    alphaStarted?.resume()
                    await withCheckedContinuation { releaseAlpha = $0 }
                    throw CancellationError()
                }
                return updatedCopy(item)
            }
        }

        await withCheckedContinuation { alphaStarted = $0 }
        updates.cancelCurrentInstall()
        #expect(updates.isCancellingInstall)
        #expect(updates.activeBatchProgress?.total == 2)
        #expect(!updates.isStoppingAfterCurrent)
        #expect(updates.isStoppingBatch)
        #expect(!updates.canCancelInstall)
        #expect(!updates.canStopAfterCurrent)
        #expect(!updates.canQueue(gamma))
        #expect(updates.queuedItems.isEmpty)

        releaseAlpha?.resume()
        await runTask.value

        #expect(updates.error == "Updates stopped. You can try the remaining updates later.")
        #expect(updates.installingID == nil)
    }

    @Test func dismissErrorOnlyClearsMatchingErrorID() {
        let app = appModel()
        let updates = app.updates

        updates.error = "First error"
        let firstID = updates.errorID
        #expect(firstID != nil)

        updates.error = "Second error"
        let secondID = updates.errorID
        #expect(secondID != nil)
        #expect(firstID != secondID)

        updates.dismissError(id: firstID)
        #expect(updates.error == "Second error")

        updates.dismissError(id: secondID)
        #expect(updates.error == nil)
        #expect(updates.errorID == nil)
    }

    @Test func menuReviewCannotTakeOverSetupOrAnUpdateMessage() {
        let app = appModel()
        let updates = app.updates
        let request = UpdateReviewRequest.menuBar(hasPackageManagers: true)
        app.showingSetup = true
        #expect(updates.reviewDisabledReason(request, count: 1)?.contains("setup") == true)
        #expect(!updates.requestReview(request))
        #expect(app.showingSetup)
        app.showingSetup = false
        updates.error = "Check failed"
        #expect(updates.reviewDisabledReason(request, count: 1)?.contains("message") == true)
        #expect(!updates.requestReview(request))
        #expect(updates.error == "Check failed")
    }

    @Test func appModelActivityAndGatesTrackInstallStopAndCancel() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("evergreen-workflow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var options = LaunchOptions()
        options.snapshotDirectory = "/fixtures/snapshots"
        // This test exercises the Apps refresh gate. History can refresh during an install.
        options.pane = "apps"
        options.configPath = tempDir.appendingPathComponent("config.json").path
        options.pane = "updates"
        let app = AppModel(launchOptions: options)
        let savedStateDir = app.stateDirectoryPath
        app.stateDirectoryPath = tempDir.path
        defer { app.stateDirectoryPath = savedStateDir }

        #expect(app.activity == .starting)
        #expect(app.busyReason == "Starting Evergreen…")
        #expect(!app.canEditConfiguration)
        #expect(!app.canRefreshCurrentPane)
        #expect(!app.canCheckForEvergreenUpdates)

        await app.bootstrap()
        #expect(app.activity == .idle)
        #expect(app.busyReason == nil)
        #expect(app.canEditConfiguration)

        let updates = app.updates
        let alpha = appItem("Alpha")
        let beta = appItem("Beta")
        var alphaStarted: CheckedContinuation<Void, Never>?
        var releaseAlpha: CheckedContinuation<Void, Never>?

        let runTask = Task { @MainActor in
            await updates.performInstall([alpha, beta], asBatch: true) { item in
                if item.name == "Alpha" {
                    alphaStarted?.resume()
                    await withCheckedContinuation { releaseAlpha = $0 }
                }
                return updatedCopy(item)
            }
        }

        await withCheckedContinuation { alphaStarted = $0 }
        #expect(app.activity == .installingUpdates(cancelling: false, stoppingAfterCurrent: false))
        #expect(app.busyReason == "An update is in progress.")
        #expect(app.isApplying)
        #expect(!app.canEditConfiguration)
        #expect(!app.canRefreshCurrentPane)
        #expect(!app.canCheckForEvergreenUpdates)

        updates.stopAfterCurrent()
        #expect(app.activity == .installingUpdates(cancelling: false, stoppingAfterCurrent: true))
        #expect(app.busyReason == "Finishing current update…")

        updates.cancelCurrentInstall()
        #expect(app.activity == .installingUpdates(cancelling: true, stoppingAfterCurrent: false))
        #expect(app.busyReason == "Cancelling current update…")

        releaseAlpha?.resume()
        await runTask.value
        #expect(app.activity == .idle)
        #expect(!app.isApplying)
        #expect(app.canEditConfiguration)
    }
}

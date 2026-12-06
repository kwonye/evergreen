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
        await updates.enqueue(beta)
        await updates.enqueue(gamma)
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
        updates.stopAfterCurrent()
        #expect(updates.isStoppingBatch)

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
}

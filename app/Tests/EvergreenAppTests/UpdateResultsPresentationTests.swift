import Testing
@testable import EvergreenApp
@testable import EvergreenKit

struct UpdateResultsPresentationTests {
    @Test func separatesInstalledItemsFromUpdatesByType() throws {
        let update = app("Sketchpad", status: .available, action: .install)
        let current = app("Archive", status: .current)
        let check = app("Browser", status: .openUpdater, action: .install)
        let store = UpdateItem(name: "Store", bundleID: "example.store", path: "/Fixtures/Store.app",
                               installedVersion: "1", isRunning: false, isMacAppStoreApp: true,
                               status: .available, action: .enableStoreUpdates)
        let system = UpdateItem(name: "macOS", bundleID: nil, path: nil, installedVersion: "14",
                                isRunning: true, isMacAppStoreApp: false, status: .available, action: .openSystemSettings)
        var cask = app("Draft", status: .newerRelease, action: .install)
        let draft = try #require(ManagedPackage(name: "draft", kind: .cask))
        cask.package = draft
        let pencil = try #require(ManagedPackage(name: "pencil", kind: .formula))
        let formula = UpdateItem(name: "pencil", bundleID: nil, path: nil, package: pencil,
                                 installedVersion: "1", isRunning: false, isMacAppStoreApp: false, status: .current)
        let items = [update, current, check, store, system, cask, formula]
        func rows(_ group: UpdateResultsFilter.Group, _ category: UpdateResultsFilter.Category) -> [UpdateItem] {
            items.filter(UpdateResultsFilter(group: group, category: category).includes)
        }

        #expect(rows(.updates, .all) == [update, store, system, cask])
        #expect(rows(.installed, .all) == items)
        #expect(rows(.updates, .apps) == [update, store])
        #expect(rows(.installed, .apps) == [update, current, check, store])
        #expect(rows(.updates, .packages) == [cask])
        #expect(rows(.installed, .packages) == [cask, formula])
        #expect(rows(.updates, .system) == [system])
        #expect(rows(.updates, .appStore) == [store])
        #expect(rows(.installed, .current) == [current, formula])
        #expect(rows(.installed, .manual) == [check])
        let coverage = UpdateCoverage(items: items, unavailableManagers: [], scope: .all)
        #expect(coverage.detail == "2 need a separate step")
        #expect(UpdateResultsFilter.initial(for: items, searching: false) == .updates)
        #expect(UpdateResultsFilter.initial(for: items, searching: true) == .installed)
    }

    @Test func unconfirmedChecksDoNotCountAsUpdatesOrCurrent() {
        let items = [app("Pending", status: .readyToCheck), app("Failed", status: .failed),
                     app("Unknown", status: .inconclusive), app("Manual", status: .checkInApp)]
        #expect(UpdateResultsFilter.initial(for: items, searching: false) == .installed)
        #expect(items.filter(UpdateResultsFilter.updates.includes).isEmpty)
        #expect(items.filter(UpdateResultsFilter(group: .installed, category: .current).includes).isEmpty)
        #expect(items.filter(UpdateResultsFilter(group: .installed, category: .manual).includes) == [items[3]])
    }

    @Test func nativeCheckThatCanInstallIsExplicitAboutBothSteps() {
        let item = app("Browser", status: .openUpdater, action: .install)
        let row = UpdateRowPresentation(item: item, hasHeaderAction: false, isInstalling: false)
        #expect(row.actionTitle == "Check and Update")
        #expect(!item.hasAvailableUpdate)
    }

    @Test func excludedItemsAreNotManualWork() {
        let item = app("Protected", status: .excluded)
        #expect(!UpdateResultsFilter(group: .installed, category: .manual).includes(item))
        #expect(UpdateResultsFilter(group: .installed, category: .excluded).includes(item))
        #expect(UpdateCoverage(items: [item], unavailableManagers: [], scope: .software).summary == "No items checked")
        #expect(UpdateCoverage(items: [item], unavailableManagers: [], scope: .software).detail == "1 excluded")
    }

    @Test func missingPackageListsNeverBecomeAnAllClearOrAnAppFailure() {
        let current = app("Calendar", status: .current)
        let apps = UpdateCoverage(items: [current], unavailableManagers: [.npm], scope: .software)
        #expect(!apps.isIncomplete)
        #expect(apps.listingMessage == nil)
        #expect(apps.summary == "Up to date")
        for scope in [UpdatesModel.Scope.all, .packages] {
            let coverage = UpdateCoverage(items: [current], unavailableManagers: [.npm], scope: scope)
            #expect(coverage.summary == "Check incomplete")
            #expect(coverage.listingMessage == "Couldn’t list packages from npm.")
            #expect(coverage.missingListing(in: .manager(.npm)))
            #expect(!coverage.missingListing(in: .manager(.pnpm)))
            #expect(!coverage.missingListing(in: .apps))
            #expect(coverage.missingListing(in: .all))
            #expect(coverage.incompleteCount == 0)
        }
        let empty = UpdateCoverage(items: [current], unavailableManagers: [], scope: .packages)
        #expect(!empty.isIncomplete)
        #expect(empty.summary == "No items found")
    }

    @Test func reviewIncludesEveryIncompleteCheckWithoutPromotingItToAnOffer() throws {
        let system = UpdateItem(name: "macOS", bundleID: nil, path: nil, installedVersion: "14",
                                isRunning: true, isMacAppStoreApp: false, status: .failed, action: .openSystemSettings)
        let package = try #require(ManagedPackage(manager: .npm, name: "pencil"))
        let tool = UpdateItem(name: package.name, bundleID: nil, path: nil, package: package,
                              installedVersion: "1", isRunning: false, isMacAppStoreApp: false, status: .failed)
        let incomplete = [system, tool, app("Browser", status: .inconclusive), app("Notes", status: .readyToCheck)]
        let items = incomplete + [app("Canvas", status: .available, action: .install), app("Mail", status: .current),
                                  app("Manual", status: .checkInApp), app("Protected", status: .excluded)]
        let all = UpdateCoverage(items: items, unavailableManagers: [.uv], scope: .all)
        #expect(all.summary == "1 update available")
        #expect(all.incompleteCount == 4)
        #expect(all.items.filter(UpdateResultsFilter.incomplete.includes) == incomplete)
        #expect(UpdateCoverage(items: items, unavailableManagers: [], scope: .packages).incompleteCount == 1)
        #expect(UpdateCoverage(items: items, unavailableManagers: [], scope: .software).incompleteCount == 3)
    }

    @Test func manualFallbackKeepsTheConfirmedReleaseAndRecoveryActionVisible() {
        var release = app("Sketchpad", status: .newerRelease, action: .install)
        let updates = UpdateResultsFilter(group: .updates, category: .apps)
        #expect(updates.includes(release))
        release.action = .openApp
        release.detail = "Evergreen couldn’t verify this update. Open the app to update."
        #expect(updates.includes(release))
        #expect(release.needsManualAttention)
        #expect(UpdateResultsFilter(group: .installed, category: .manual).includes(release))
    }

    @Test func emptyUpdateFilterReflectsOnlyIncompleteChecksInItsOwnCategory() {
        let system = UpdateItem(name: "macOS", bundleID: nil, path: nil, installedVersion: "14",
                                isRunning: true, isMacAppStoreApp: false, status: .failed, action: .openSystemSettings)
        let items = [system, app("Archive", status: .current)]
        #expect(UpdateResultsFilter(group: .updates, category: .system).hasIncompleteChecks(in: items))
        #expect(!UpdateResultsFilter(group: .updates, category: .apps).hasIncompleteChecks(in: items))
        #expect(UpdateResultsFilter.updates.hasIncompleteChecks(in: items))
    }

    @Test func searchesVisibleStatusAndActionAlongsideAppIdentity() {
        let available = app("Sketchpad", status: .available, action: .install)
        let excluded = app("Archive", status: .excluded)
        let manual = app("Compass", status: .checkInApp, action: .openApp)
        let rows = [available, excluded, manual].map {
            UpdateRowPresentation(item: $0, hasHeaderAction: false, isInstalling: false)
        }

        func matches(_ query: String) -> [UpdateItem] {
            rows.filter { $0.matches(query) }.map(\.item)
        }

        #expect(matches("CHECK IN APP") == [manual])
        #expect(matches("eXcLuDeD") == [excluded])
        #expect(matches("Unknown") == [manual])
        #expect(matches("Open App").isEmpty)
        #expect(matches("sketchPAD") == [available])
        #expect(matches("/fixtures/archive.app") == [excluded])
        #expect(matches("example.compass") == [manual])
    }

    @Test func managedInstallersLinkToInstructionsWithoutRerunningSetup() {
        var installer = app("Setup", status: .readyToCheck)
        UpdateManagement.hermesInstaller.describe(&installer)
        let row = UpdateRowPresentation(item: installer, hasHeaderAction: false, isInstalling: false)
        #expect(row.actionTitle == "Update Guide")
        #expect(row.matches("installer"))
        #expect(!row.matches("Check in App"))
        #expect(installer.action != .openApp)
    }

    @Test func searchesBrewStatusesAndVisibleActions() throws {
        let package = try #require(ManagedPackage(name: "pencil", kind: .formula))
        var item = UpdateItem(name: package.name, bundleID: nil, path: nil, package: package,
                              installedVersion: "1.0", isRunning: false, isMacAppStoreApp: false,
                              repository: nil, status: .newerRelease, action: .install)
        let newer = UpdateRowPresentation(item: item, hasHeaderAction: false, isInstalling: false)
        item.status = .excluded
        item.action = nil
        let excluded = UpdateRowPresentation(item: item, hasHeaderAction: false, isInstalling: false)

        #expect(newer.matches("PENCIL"))
        #expect(newer.matches("newer release"))
        #expect(newer.matches("UPDATE"))
        #expect(!newer.matches("excluded"))
        #expect(excluded.matches("EXCLUDED"))
        #expect(!excluded.matches("update"))
    }

    @Test func excludesSuppressedActionsAndReplacedStatuses() {
        let system = UpdateItem(name: "macOS", bundleID: nil, path: nil,
                                installedVersion: "14.0", isRunning: true, isMacAppStoreApp: false,
                                repository: nil, status: .readyToCheck, action: .openSystemSettings)
        let suppressed = UpdateRowPresentation(item: system, hasHeaderAction: true, isInstalling: false)
        #expect(suppressed.actionTitle == nil)
        #expect(!suppressed.matches("Open Updater"))
        #expect(!suppressed.matches("Open System Settings"))
        #expect(suppressed.matches("Ready to check"))

        let available = app("Sketchpad", status: .available, action: .install)
        let allowed = UpdateRowPresentation(item: available, hasHeaderAction: true, isInstalling: false)
        #expect(allowed.actionTitle == "Update")
        let installing = UpdateRowPresentation(item: available, hasHeaderAction: false, isInstalling: true)
        #expect(installing.matches("UPDATING"))
        #expect(!installing.matches("Update"))
    }

    @Test func storeOptInSurvivesCacheAndRemainsVisibleBesideTheListing() {
        let inventory = UpdateItem(name: "Example", bundleID: "com.example.store", path: "/Applications/Example.app",
                                   installedVersion: "1", isRunning: false, isMacAppStoreApp: true,
                                   status: .readyToCheck, action: .openStore)
        var checked = inventory
        checked.action = .enableStoreUpdates
        checked.status = .available
        let cache = UpdateCheckCache(attemptedAt: .now, checkedAt: .now, items: [checked])
        let restored = cache.restore(into: [inventory])
        #expect(restored.first == checked)
        let row = UpdateRowPresentation(item: checked, hasHeaderAction: true, isInstalling: false)
        #expect(row.actionTitle == "Update…")
    }

    @Test func changingSearchOrInventoryFilterReopensCollapsedSections() {
        var expansion = UpdateSectionExpansion()
        let all = UpdateSectionExpansion.Context(filter: .installed, search: "")
        let search = UpdateSectionExpansion.Context(filter: .installed, search: "Sketch")
        let apps = UpdateSectionExpansion.Context(filter: .init(group: .installed, category: .apps), search: "Sketch")
        #expect(expansion.isExpanded)
        expansion.isExpanded = false
        expansion.contextChanged(from: all, to: search)
        #expect(expansion.isExpanded)
        expansion.isExpanded = false
        expansion.contextChanged(from: search, to: search)
        #expect(!expansion.isExpanded)
        expansion.contextChanged(from: search, to: apps)
        #expect(expansion.isExpanded)
    }

    private func app(_ name: String, status: UpdateItem.Status, action: UpdateItem.Action? = nil) -> UpdateItem {
        UpdateItem(name: name, bundleID: "example.\(name.lowercased())", path: "/Fixtures/\(name).app",
                   installedVersion: "1.0", isRunning: false, isMacAppStoreApp: false,
                   repository: nil, status: status, action: action)
    }
}

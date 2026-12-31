import Testing
@testable import EvergreenApp
@testable import EvergreenKit

@MainActor
struct UpdateBatchSelectionTests {
    private func app(_ name: String, folder: String = "Primary") -> UpdateItem {
        UpdateItem(name: name, bundleID: "example.\(name)", path: "/Fixtures/\(folder)/\(name).app",
                   installedVersion: "1", isRunning: false, isMacAppStoreApp: false,
                   status: .available, action: .install, offeredVersion: "2")
    }

    private func tool(_ manager: PackageManagerID) throws -> UpdateItem {
        let package = try #require(ManagedPackage(manager: manager, name: "example"))
        return UpdateItem(name: package.name, bundleID: nil, path: nil, package: package, installedVersion: "1",
                          isRunning: false, isMacAppStoreApp: false, status: .available, action: .install)
    }

    @Test func supersedingScanFinishesTheOriginalFilteredReviewExactlyOnce() throws {
        let request = UpdateReviewRequest(scope: .software, filter: .updates, search: "Notes")
        var flow = UpdateReviewState.checking(request)
        let old = app("Notes")
        flow.finishCheck(items: [old], running: [], completed: false, superseded: true)
        #expect(flow.isPreparing)
        #expect(flow.isActive)
        #expect(flow.selection == nil)

        var latest = old
        latest.offeredVersion = "3"
        flow.finishCheck(items: [latest, app("Photos"), try tool(.npm)], running: [], completed: true, superseded: false)
        let review = try #require(flow.selection)
        #expect(flow.isActive)
        #expect(review.selectedTargets == [latest])
        review.toggleAll()
        flow.finishCheck(items: [old], running: [], completed: true, superseded: false)
        #expect(flow.selection === review)
        #expect(review.selectedTargets.isEmpty)
        flow.dismiss(review)
        #expect(!flow.isActive)
        #expect(flow.selection == nil)

        flow = .checking(.menuBar(hasPackageManagers: true))
        flow.finishCheck(items: [latest], running: [], completed: true, superseded: false)
        flow.dismiss(review)
        #expect(flow.selection?.selectedTargets == [latest])
    }

    @Test func cancelledOrFailedCheckCannotOpenALaterReview() {
        let request = UpdateReviewRequest(scope: .packages, filter: .updates, search: "Example")
        var flow = UpdateReviewState.checking(request)
        flow.clearRequest(in: .packages, filtersChanged: true)
        #expect(!flow.isPreparing)
        flow = .checking(.menuBar(hasPackageManagers: true))
        flow.clearRequest(in: .packages)
        flow.clearRequest(in: .all, filtersChanged: true)
        #expect(flow.isPreparing)
        flow.clearRequest()
        flow.finishCheck(items: [app("Notes")], running: [], completed: true, superseded: false)
        #expect(flow.selection == nil)
        flow = .checking(.menuBar(hasPackageManagers: true))
        flow.finishCheck(items: [], running: [], completed: false, superseded: false)
        #expect(!flow.isPreparing)
        flow.finishCheck(items: [app("Notes")], running: [], completed: true, superseded: false)
        #expect(flow.selection == nil)
    }

    @Test(arguments: [true, false])
    func menuReviewSurvivesPaneReplacementAndUsesFreshItems(hasPackageManagers: Bool) throws {
        let request = UpdateReviewRequest.menuBar(hasPackageManagers: hasPackageManagers)
        var flow = UpdateReviewState.checking(request)
        // Inventory can remove All Updates or discover packages during the check.
        flow.clearRequest(in: request.scope)
        flow.clearRequest(in: .software, filtersChanged: true)
        flow.clearRequest(in: .packages)
        #expect(flow.isPreparing)
        let canvas = app("Canvas")
        let package = try tool(.npm)
        let fresh = hasPackageManagers ? [canvas] : [canvas, package]
        flow.finishCheck(items: fresh, running: [], completed: true, superseded: false)
        let review = try #require(flow.selection)
        #expect(review.showsAllDespiteFilter)
        #expect(review.selectedTargets == fresh)
    }

    @Test func leavingTheOriginatingPaneStillRetiresALocalReview() {
        let request = UpdateReviewRequest(scope: .all, filter: .updates, search: "")
        var flow = UpdateReviewState.checking(request)
        flow.clearRequest(in: .packages)
        #expect(flow.isPreparing)
        flow.clearRequest(in: .all)
        flow.finishCheck(items: [app("Canvas")], running: [], completed: true, superseded: false)
        #expect(flow.selection == nil)
    }

    @Test func completedEmptyScanDisablesUpdateAllButAnInterruptedCheckCanBeRetried() {
        var flow = UpdateReviewState.checking(.menuBar(hasPackageManagers: true))
        var current = app("Notes")
        current.status = .current
        current.action = nil
        flow.finishCheck(items: [current], running: [], completed: true, superseded: false)
        guard case .empty(let request) = flow else {
            Issue.record("An empty review should explain the result without showing a sheet.")
            return
        }
        #expect(request.unavailableReason(count: 0, checked: true) != nil)
        #expect(request.unavailableReason(count: 1, checked: true) == nil)
        #expect(request.unavailableReason(count: 0, checked: false) == nil)
        let filtered = UpdateReviewRequest(scope: .all, filter: .updates, search: "Notes")
        #expect(filtered.unavailableReason(count: 0, checked: false) != nil)
    }

    @Test func reviewStaysFrozenAndOnlySelectedOffersCanAuthorizeTheQueue() throws {
        let first = app("Notes")
        let second = try tool(.npm)
        let review = try #require(UpdateBatchSelection(request: .menuBar(hasPackageManagers: true), items: [first, second], running: []))
        var changed = first
        changed.offeredVersion = "3"
        #expect(!review.matches([changed, second]))
        #expect(!review.matches([first, first, second]))
        #expect(!review.matches([first]))
        #expect(review.matches([second, first, app("Photos")]))
        #expect(review.selectedTargets == [first, second])
        changed = first
        changed.action = .openApp
        #expect(!review.matches([changed, second]))
        changed = first
        changed.routeID = "replacement"
        #expect(!review.matches([changed, second]))
        review.select(review.rows[0], false)
        #expect(review.matches([changed, second]))
        #expect(review.selectedTargets == [second])
    }

    @Test func storeReviewDescribesTheListingWithoutPromisingAnExactInstall() throws {
        var store = UpdateItem(name: "Canvas", bundleID: "example.Canvas", path: "/Fixtures/Canvas.app",
                               installedVersion: "1", isRunning: false, isMacAppStoreApp: true,
                               status: .available, action: .enableStoreUpdates, offeredVersion: "2")
        #expect(store.displayedOffer == "2 (listed)")
        #expect(!store.isBatchCandidate)
        store.action = .install
        let editor = app("Editor")
        let request = UpdateReviewRequest(scope: .all, filter: .updates, search: "")
        let review = try #require(UpdateBatchSelection(request: request, items: [store, editor], running: []))
        let row = try #require(review.rows.first)
        #expect(row.accessibilityLabel == "Canvas, 1, App Store lists version 2")
        #expect(review.rows.last?.accessibilityLabel == "Editor, 1, Update to 2")
        #expect(review.selectedTargets.map(\.usesStoreInstaller) == [true, false])
        review.select(row, false)
        #expect(review.selectedTargets.map(\.usesStoreInstaller) == [false])
        #expect(review.selectedTargets == [editor])

        store.updater = .command
        #expect(store.displayedOffer == "2")
        #expect(!store.usesStoreInstaller)
        store.status = .current
        #expect(store.displayedOffer == nil)
    }

    @Test func searchIsABoundaryEvenAfterSelectAllAndKeepsDuplicateLocations() throws {
        let primary = app("Editor")
        let backup = app("Editor", folder: "Backup")
        let request = UpdateReviewRequest(scope: .software, filter: .installed, search: "BACKUP")
        let items = [primary, backup, app("Notes"), try tool(.npm)]
        #expect(request.buttonTitle(count: items.count(where: request.includes)) == "Update Matches (1)…")
        let review = try #require(UpdateBatchSelection(request: request, items: items, running: []))
        #expect(review.rows.map(\.location) == ["…/Backup/Editor.app"])
        #expect(review.secondary.isEmpty)
        review.toggleAll()
        #expect(review.selectedTargets.isEmpty)
        review.includeSecondary = true
        review.toggleAll()
        #expect(review.selectedTargets == [backup])
    }

    @Test func scopeCategoryAndQueryIntersectForBothCountsAndFreshReview() throws {
        let npm = try tool(.npm)
        let pnpm = try tool(.pnpm)
        let app = app("Example")
        let all = [npm, app, pnpm]
        for group in UpdateResultsFilter.Group.allCases {
            for (category, expected) in [(UpdateResultsFilter.Category.apps, [app]), (.packages, [npm, pnpm]),
                                         (.manager(.pnpm), [pnpm]), (.all, all)] {
                let request = UpdateReviewRequest(scope: .all, filter: .init(group: group, category: category), search: "exam")
                let review = try #require(UpdateBatchSelection(request: request, items: all, running: []))
                #expect(all.filter(request.includes) == expected)
                #expect(review.selectedTargets == expected)
            }
        }
        let request = UpdateReviewRequest(scope: .packages, filter: .updates, search: "Update")
        #expect(all.filter(request.includes) == [npm, pnpm])
    }

    @Test func aManagerFilterSurvivesMissingListsAndDoesNotSelectTheOtherManager() throws {
        let npm = try tool(.npm)
        let pnpm = try tool(.pnpm)
        let filter = UpdateResultsFilter(group: .updates, category: .manager(.npm))
        let request = UpdateReviewRequest(scope: .packages, filter: filter, search: "")
        #expect(filter.managerCategories(in: [npm], unavailable: [.pnpm]) == [.manager(.npm), .manager(.pnpm)])
        #expect(filter.managerCategories(in: [npm], unavailable: []) == [.manager(.npm)])
        #expect(filter.managerCategories(in: [pnpm], unavailable: []) == [.manager(.npm), .manager(.pnpm)])
        #expect(UpdateBatchSelection(request: request, items: [npm], running: [])?.selectedTargets == [npm])
        #expect(UpdateBatchSelection(request: request, items: [pnpm], running: []) == nil)
    }

    @Test func whenEligibilityChangesTheOnlyOfferStillIdentifiesItsInstalledCopy() throws {
        var released = app("Editor")
        released.status = .current
        released.action = nil
        let backup = app("Editor", folder: "Backup")
        let request = UpdateReviewRequest(scope: .all, filter: .updates, search: "")
        let review = try #require(UpdateBatchSelection(request: request, items: [released, backup], running: []))
        let row = try #require(review.rows.first)
        #expect(review.selectedTargets == [backup])
        #expect(row.location == "…/Backup/Editor.app")
        #expect(row.accessibilityLabel.contains("…/Backup/Editor.app"))
    }

    @Test func aFreshCheckCanRemoveEveryMatchOrChangeAnOfferWithoutWideningScope() throws {
        let request = UpdateReviewRequest(scope: .all, filter: .updates, search: "Sketch")
        let target = app("Sketch")
        var refreshed = target
        refreshed.offeredVersion = "3"
        let review = try #require(UpdateBatchSelection(request: request, items: [refreshed, app("Mail")], running: []))
        #expect(review.selectedTargets == [refreshed])
        for (status, action) in [(UpdateItem.Status.current, nil as UpdateItem.Action?), (.excluded, nil),
                                 (.failed, nil), (.openUpdater, .install), (.available, .enableStoreUpdates),
                                 (.newerRelease, .openApp)] {
            refreshed.status = status
            refreshed.action = action
            #expect(UpdateBatchSelection(request: request, items: [refreshed, app("Mail")], running: []) == nil)
        }
        #expect(UpdateBatchSelection(request: request, items: [app("Mail")], running: []) == nil)
    }

    @Test func unfilteredScopeKeepsExplicitCrossPaneChoiceAndMenuRequestsAll() throws {
        let notes = app("Notes")
        let package = try tool(.npm)
        let apps = UpdateReviewRequest(scope: .software, filter: .updates, search: "")
        let review = try #require(UpdateBatchSelection(request: apps, items: [notes, package], running: []))
        #expect(review.selectedTargets == [notes])
        review.includeSecondary = true
        #expect(review.selectedTargets == [notes, package])
        review.select(review.secondary[0], false)
        review.includeSecondary = false
        review.toggleAll()
        review.toggleAll()
        review.includeSecondary = true
        #expect(review.selectedTargets == [notes])

        let menu = UpdateReviewRequest(scope: .software, filter: .incomplete, search: "ignored", combined: true)
        #expect(UpdateBatchSelection(request: menu, items: [notes, package], running: [])?.showsAllDespiteFilter == true)
        #expect(UpdateBatchSelection(request: menu, items: [notes, package], running: [])?.selectedTargets == [notes, package])
        #expect(UpdateBatchSelection(request: menu, items: [package], running: [])?.selectedTargets == [package])
        #expect(UpdateBatchSelection(request: apps, items: [package], running: []) == nil)
    }

    @Test func openingOrClosingAnAppDuringReviewRequiresANewChoiceBeforeAnythingStarts() throws {
        let editor = app("Editor")
        let viewer = app("Viewer")
        let stable = app("Notes")
        let closed = try ApplicationIdentity(bundleID: #require(viewer.bundleID), path: #require(viewer.path))
        let opened = try ApplicationIdentity(bundleID: #require(editor.bundleID), path: #require(editor.path))
        let request = UpdateReviewRequest(scope: .all, filter: .updates, search: "")
        let review = try #require(UpdateBatchSelection(request: request, items: [editor, viewer, stable], running: [closed]))
        let changed = review.deselectChangedApps(running: [opened])
        #expect(changed)
        #expect(review.selectedTargets == [stable])
        #expect(review.rows.map(\.item.isRunning) == [true, false, false])
        let row = try #require(review.rows.first)
        review.select(row, true)
        let changedAgain = review.deselectChangedApps(running: [opened])
        #expect(!changedAgain)
        #expect(review.selectedTargets == [editor.withRunningStatus(true), stable])

        let skipped = try #require(UpdateBatchSelection(request: request, items: [editor, viewer, stable], running: [closed]))
        skipped.skipRunning = true
        let changedWhileSkipping = skipped.deselectChangedApps(running: [opened])
        #expect(changedWhileSkipping)
        #expect(skipped.selectedTargets == [stable])
    }

    @Test func skipRunningUsesTheExactCopyAndNeverReversesAnIndividualChoice() throws {
        let editor = app("Editor")
        let copy = app("Editor", folder: "Backup")
        let identity = try ApplicationIdentity(bundleID: #require(editor.bundleID), path: #require(editor.path))
        let request = UpdateReviewRequest(scope: .all, filter: .updates, search: "")
        let review = try #require(UpdateBatchSelection(request: request, items: [editor, copy], running: [identity]))
        #expect(review.selectedTargets.map(\.isRunning) == [true, false])
        let first = try #require(review.rows.first)
        #expect(first.accessibilityLabel.contains("Running"))
        review.select(first, false)
        review.skipRunning = true
        review.select(first, true)
        review.toggleAll()
        #expect(review.selectedTargets.isEmpty)
        review.toggleAll()
        #expect(review.selectedTargets == [copy])
        review.skipRunning = false
        #expect(review.selectedTargets == [copy])
    }
}

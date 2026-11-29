import Foundation
import Testing
@testable import EvergreenApp
@testable import EvergreenKit

@MainActor
struct UpdateInstallFailureTests {
    private struct Preflight: LocalizedError {
        var errorDescription: String? { "The update couldn’t finish installing. See History for details." }
    }

    private func item(_ name: String, store: Bool = false) -> UpdateItem {
        UpdateItem(name: name, bundleID: "example.\(name.lowercased())", path: "/fixtures/\(name).app",
                   installedVersion: "1.0", isRunning: false, isMacAppStoreApp: store,
                   repository: nil, status: .available, action: .install)
    }

    /// Snapshot mode keeps the test from writing the remembered pane to user defaults.
    private func appModel() -> AppModel {
        var options = LaunchOptions()
        options.snapshotDirectory = "/fixtures/snapshots"
        return AppModel(launchOptions: options)
    }

    private func typed(_ phase: AppOutcome.Phase, status: ResultStatus = .failed) -> UpdateInstallFailure {
        var outcome = AppOutcome(name: "Sketchpad", bundleID: "example.sketchpad", status: status, detail: "")
        outcome.phase = phase
        return UpdateCatalog.installFailure(for: outcome)
    }

    @Test func typedPhaseFailureNamesTheAppAndOffersHistory() async {
        let app = appModel()
        let updates = app.updates
        let target = item("Sketchpad")
        await updates.performInstall([target], asBatch: false) { _ in throw typed(.installing) }

        #expect(updates.error == "Sketchpad\nThe update couldn’t finish installing. See History for details.")
        #expect(updates.offerHistoryOnError)
        #expect(!updates.offerAppStoreOnError)
    }

    @Test func everyPhaseThatPointsToHistoryIsTyped() {
        for phase in [AppOutcome.Phase.preparing, .installing, .verifying, .reopening] {
            let failure = typed(phase)
            #expect(failure.recommendsHistory)
            #expect(failure.message.hasSuffix("See History for details."))
        }
    }

    @Test func deferredCloseAndTimeoutAdviceDoNotOfferHistory() async {
        #expect(!typed(.reopening, status: .deferred).recommendsHistory)
        #expect(typed(.reopening, status: .deferred).message == "The app couldn’t close. Save your work and try again.")
        #expect(!typed(.installing, status: .uncertain).recommendsHistory)
        #expect(typed(.installing, status: .uncertain).message == "The update took too long. Check the app before trying again.")

        let app = appModel()
        let updates = app.updates
        await updates.performInstall([item("Sketchpad")], asBatch: false) { _ in throw typed(.installing, status: .deferred) }
        #expect(updates.error == "Sketchpad\nThe app couldn’t close. Save your work and try again.")
        #expect(!updates.offerHistoryOnError)
    }

    @Test func untypedErrorWithTheSameCopyNamesTheAppWithoutHistory() async {
        let app = appModel()
        let updates = app.updates
        await updates.performInstall([item("Sketchpad")], asBatch: false) { _ in throw Preflight() }

        #expect(updates.error == "Sketchpad\nThe update couldn’t finish installing. See History for details.")
        #expect(!updates.offerHistoryOnError)

        await updates.performInstall([item("Sketchpad")], asBatch: false) { _ in throw EngineFailure("This app opened. Check for updates again.") }
        #expect(updates.error == "Sketchpad\nThis app opened. Check for updates again.")
        #expect(!updates.offerHistoryOnError)
    }

    @Test func showHistoryDismissesTheAlertAndOpensTheOverview() async {
        let app = appModel()
        let owner = app.updates
        app.selection = .updates
        await owner.performInstall([item("Sketchpad")], asBatch: false) { _ in throw typed(.verifying) }
        #expect(owner.offerHistoryOnError)
        #expect(app.selection == .updates)

        owner.showHistory()

        #expect(owner.error == nil)
        #expect(!owner.offerHistoryOnError)
        #expect(app.selection == .history)
        #expect(app.history.requestedReview == nil)
    }

    /// The alert's OK button and the failures that follow an install only set or clear the message.
    @Test func dismissingTheAlertDoesNotCarryItsActionsToALaterError() async {
        let app = appModel()
        let updates = app.updates
        app.selection = .updates
        await updates.performInstall([item("Sketchpad", store: true)], asBatch: false) { _ in throw typed(.installing) }
        #expect(updates.offerHistoryOnError)
        #expect(updates.offerAppStoreOnError)

        updates.error = nil
        #expect(!updates.offerHistoryOnError)
        #expect(!updates.offerAppStoreOnError)

        for unrelated in ["The check couldn’t finish. Try again.", "Evergreen couldn’t open App Store Updates."] {
            updates.error = unrelated
            #expect(updates.error == unrelated)
            #expect(!updates.offerHistoryOnError)
            #expect(!updates.offerAppStoreOnError)
            updates.error = nil
        }
        #expect(app.selection == .updates)
    }

    @Test func anotherErrorReplacesAnAlertThatIsStillShowingWithoutItsActions() async {
        let app = appModel()
        let updates = app.updates
        await updates.performInstall([item("Sketchpad", store: true)], asBatch: false) { _ in throw typed(.verifying) }
        #expect(updates.offerHistoryOnError)
        #expect(updates.offerAppStoreOnError)

        updates.error = "Evergreen couldn’t open App Store Updates."
        #expect(!updates.offerHistoryOnError)
        #expect(!updates.offerAppStoreOnError)

        await updates.performInstall([item("Sketchpad")], asBatch: false) { _ in throw typed(.installing) }
        #expect(updates.offerHistoryOnError)
        await updates.performInstall([item("Sketchpad")], asBatch: false) { _ in throw CancellationError() }
        #expect(updates.error == nil)
        #expect(!updates.offerHistoryOnError)
    }

    @Test func cancellationStaysSilentForASingleInstall() async {
        let app = appModel()
        let updates = app.updates
        await updates.performInstall([item("Sketchpad")], asBatch: false) { _ in throw CancellationError() }
        #expect(updates.error == nil)
        #expect(!updates.offerHistoryOnError)
        #expect(updates.installingID == nil)
    }

    @Test func batchKeepsItsLabelsAndNeverOffersHistory() async {
        let app = appModel()
        let updates = app.updates
        let items = [item("Alpha"), item("Beta", store: true), item("Gamma")]
        await updates.performInstall(items, asBatch: true) { target in
            if target.name == "Gamma" { throw CancellationError() }
            throw typed(.installing)
        }

        #expect(updates.error == """
            Alpha
            The update couldn’t finish installing. See History for details.

            Beta
            The update couldn’t finish installing. See History for details.

            Update All stopped. Any remaining apps can be updated later.
            """)
        #expect(!updates.offerHistoryOnError)
        #expect(updates.offerAppStoreOnError)
        #expect(updates.batchProgress(in: .software) == nil)
    }

    @Test func storeFailureKeepsTheAppStoreActionAndAddsHistoryOnlyWhenTyped() async {
        let app = appModel()
        let updates = app.updates
        await updates.performInstall([item("Sketchpad", store: true)], asBatch: false) { _ in throw typed(.installing) }
        #expect(updates.offerAppStoreOnError)
        #expect(updates.offerHistoryOnError)

        await updates.performInstall([item("Sketchpad", store: true)], asBatch: false) { _ in throw EngineFailure("Direct updates are unavailable for this copy. Open the App Store to update it.") }
        #expect(updates.offerAppStoreOnError)
        #expect(!updates.offerHistoryOnError)
    }
}

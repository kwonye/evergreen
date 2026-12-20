import EvergreenKit
import Foundation
import Observation

@MainActor
@Observable
final class HistoryModel {
    @ObservationIgnored private unowned let app: AppModel
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var refreshQueued = false

    /// `status` output (latest.json), or nil before the first load.
    private(set) var latest: RunReport?
    private(set) var runs: [StoredRun] = []
    private(set) var state: LoadState = .idle

    var requestedReview: RunReport?

    init(app: AppModel) {
        self.app = app
    }

    /// Reads the configured state directory: latest via the engine's `status`, stored runs
    /// directly from `runs/*.json` off the main thread.
    func refresh(ifChangedOnly: Bool = false) async {
        guard !refreshing else {
            refreshQueued = true
            return
        }
        refreshing = true
        defer { refreshing = false }
        var onlyChanges = ifChangedOnly
        repeat {
            refreshQueued = false
            await readReports(ifChangedOnly: onlyChanges)
            onlyChanges = false
        } while refreshQueued
    }

    private func readReports(ifChangedOnly: Bool) async {
        guard let client = app.client else { return }
        let initialLoad = state == .idle
        if !ifChangedOnly { state = .loading }
        let directory = client.stateDirectory
        do {
            let report = try await client.status()
            let changed = report != latest
            if ifChangedOnly, !changed { return }
            state = .loading
            let stored = await Task.detached(priority: .utility) { HistoryStore.runs(in: directory) }.value
            latest = report
            runs = stored
            state = .loaded
            if !initialLoad, changed, !app.isApplying {
                app.updates.requestCheck()
                app.updates.refreshIfNeeded()
                await app.inventory.refresh()
            }
        } catch {
            latest = nil
            runs = await Task.detached(priority: .utility) { HistoryStore.runs(in: directory) }.value
            state = .failed(error.localizedDescription)
        }
    }
}

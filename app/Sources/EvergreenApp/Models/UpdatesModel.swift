import AppKit
import EvergreenKit
import Observation

@MainActor
@Observable
final class UpdatesModel {
    enum Scope: Equatable {
        case all, software, brew

        func includes(_ item: UpdateItem) -> Bool {
            switch self {
            case .all: true
            case .software: item.brewPackage == nil
            case .brew: item.brewPackage != nil
            }
        }
    }

    struct RowFailure: Equatable {
        let message: String
        let recommendsHistory: Bool
        let offersAppStore: Bool
    }

    struct RecentUpdate: Identifiable, Equatable {
        let id: String
        let name: String
        let path: String?
        let isBrew: Bool
        let isFormula: Bool
        let fromVersion: String
        let toVersion: String
        let updatedAt: Date
    }

    @ObservationIgnored private unowned let app: AppModel
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var activeInstallTask: Task<Void, Never>?
    @ObservationIgnored private weak var cacheClient: EngineClient?
    @ObservationIgnored private var recentCheck: UpdateCheckCache?
    @ObservationIgnored private var launchCheckStarted = false
    @ObservationIgnored private var displayedWhitelist: [String] = []
    private(set) var items: [UpdateItem] = []
    private(set) var state: LoadState = .idle
    private(set) var isChecking = false
    private(set) var installingID: String?
    private(set) var installingScope: Scope?
    private(set) var installProgress: InstallProgress?
    private(set) var queuedItems: [UpdateItem] = []
    private(set) var isStoppingBatch = false
    private(set) var rowFailures: [String: RowFailure] = [:]
    private(set) var recentUpdates: [RecentUpdate] = []
    private var batchProgress: (current: Int, total: Int)?
    private(set) var checkedAt: Date?
    /// The alert on screen. Its actions belong to this one message, so dismissing the alert
    /// or showing another message can't carry them over.
    private struct PresentedError {
        var message: String
        var offersAppStore = false
        var offersHistory = false
    }

    private var presentedError: PresentedError?
    var error: String? {
        get { presentedError?.message }
        set { presentedError = newValue.map { PresentedError(message: $0) } }
    }
    var offerAppStoreOnError: Bool { presentedError?.offersAppStore == true }
    var offerHistoryOnError: Bool { presentedError?.offersHistory == true }

    init(app: AppModel) { self.app = app }

    var isBusy: Bool { isChecking || state.isLoading || installingID != nil }
    var canCheck: Bool { !isBusy && app.isEngineReady && !app.scheduler.isBusy }
    var hasPendingQueue: Bool { !queuedItems.isEmpty }
    var canStopAfterCurrent: Bool {
        installingID != nil && !isStoppingBatch && ((batchProgress.map { $0.current < $0.total } == true) || !queuedItems.isEmpty)
    }

    func isQueued(_ id: String) -> Bool {
        queuedItems.contains { $0.id == id }
    }

    func canQueue(_ item: UpdateItem) -> Bool {
        item.action == .install && (app.isEngineReady || installingID != nil) && !app.scheduler.isBusy
            && !isChecking && !state.isLoading && installingID != item.id && !isQueued(item.id)
    }

    func batchProgress(in scope: Scope) -> (current: Int, total: Int)? {
        (scope == .all || installingScope == scope) ? batchProgress : nil
    }
    func updateCount(in scope: Scope) -> Int {
        items.count {
            scope.includes($0) && ($0.status == .available || ($0.status == .newerRelease && $0.action == .install))
        }
    }
    func batchCandidates(in scope: Scope) -> [UpdateItem] {
        items.filter { scope.includes($0) && ($0.status == .available || $0.status == .newerRelease) && $0.action == .install }
    }
    var allBatchCandidates: [UpdateItem] {
        batchCandidates(in: .software) + (app.hasHomebrew ? batchCandidates(in: .brew) : [])
    }

    func recentUpdates(in scope: Scope) -> [RecentUpdate] {
        switch scope {
        case .all: recentUpdates
        case .software: recentUpdates.filter { !$0.isBrew }
        case .brew: recentUpdates.filter(\.isBrew)
        }
    }

    func clearRecentUpdates(in scope: Scope) {
        switch scope {
        case .all: recentUpdates.removeAll()
        case .software: recentUpdates.removeAll { !$0.isBrew }
        case .brew: recentUpdates.removeAll { $0.isBrew }
        }
    }

    func dismissFailure(for id: String) {
        rowFailures.removeValue(forKey: id)
    }

    func dequeue(_ id: String) {
        queuedItems.removeAll { $0.id == id }
        if let current = batchProgress, current.total > current.current {
            batchProgress = (current.current, max(current.current, current.total - 1))
        }
    }

    func cancelCurrentInstall() {
        isStoppingBatch = true
        queuedItems.removeAll()
        activeInstallTask?.cancel()
    }

    func stopAfterCurrent() {
        isStoppingBatch = true
        queuedItems.removeAll()
        if let current = batchProgress {
            batchProgress = (current.current, current.current)
        }
    }

    func load() async {
        let needsInventory = state == .idle || cacheClient !== app.client
        if needsInventory {
            await reloadInventory()
        } else if state == .loaded, !isBusy, displayedWhitelist != app.config.patterns {
            // Whitelist edits invalidate affected rows without checking every app again.
            let previous = UpdateCheckCache(attemptedAt: Date(), checkedAt: checkedAt,
                                            items: items.filter { $0.status != .excluded })
            await reloadInventory(preserving: previous)
        }
        guard state == .loaded, launchCheckStarted else { return }
        await check(automatic: true, reuseInventory: needsInventory)
    }

    private func reloadInventory(preserving previous: UpdateCheckCache? = nil) async {
        guard let client = app.client else { return }
        app.refreshHomebrewAvailability()
        if let loading {
            await loading.value
            return
        }
        state = .loading
        let task = Task {
            do {
                let patterns = app.config.patterns
                let inventory = try await client.updateInventory()
                displayedWhitelist = patterns
                if cacheClient !== client {
                    let cached = await client.cachedUpdateCheck()
                    recentCheck = cached?.check
                    checkedAt = cached?.matchesConfig == true ? cached?.check.checkedAt : nil
                    items = cached?.matchesConfig == true ? cached?.check.restore(into: inventory) ?? inventory : inventory
                    cacheClient = client
                } else {
                    items = previous?.restore(into: inventory) ?? inventory
                }
                state = .loaded
            } catch {
                state = .failed("Evergreen couldn’t read your installed apps or configuration.")
            }
        }
        loading = task
        await task.value
        loading = nil
    }

    func check() async {
        await check(automatic: false, reuseInventory: false)
    }

    func checkOnLaunch() {
        guard !launchCheckStarted else { return }
        launchCheckStarted = true
        // Opening the app is a new check. Pane-driven checks use the cooldown.
        _ = startCheck(automatic: false, reuseInventory: state == .loaded && cacheClient === app.client)
    }

    private func check(automatic: Bool, reuseInventory: Bool) async {
        await startCheck(automatic: automatic, reuseInventory: reuseInventory)?.value
    }

    private func startCheck(automatic: Bool, reuseInventory: Bool) -> Task<Void, Never>? {
        guard !isChecking, installingID == nil, !app.scheduler.isBusy, let client = app.client else { return nil }
        if automatic, recentCheck?.allowsAutomaticCheck(at: Date()) == false { return nil }
        isChecking = true
        error = nil
        // A check belongs to the app, so leaving the pane doesn't cancel it.
        return Task { await performCheck(client, reuseInventory: reuseInventory) }
    }

    private func performCheck(_ client: EngineClient, reuseInventory: Bool) async {
        defer { isChecking = false }
        let previousItems = items
        let previousDate = checkedAt
        if !reuseInventory { await reloadInventory() }
        guard state == .loaded else { return }
        let started = Date()
        let fingerprint = await client.updateConfigFingerprint()
        let attempted = UpdateCheckCache(attemptedAt: started, checkedAt: previousDate ?? checkedAt,
                                         items: previousItems.isEmpty ? items : previousItems)
        recentCheck = attempted
        try? await client.saveUpdateCheck(attempted, configFingerprint: fingerprint)
        checkedAt = nil
        do {
            try await client.checkForUpdates(items) { [weak self] result in
                await self?.replace(result)
            }
            checkedAt = Date()
            let completed = UpdateCheckCache(attemptedAt: started, checkedAt: checkedAt, items: items)
            recentCheck = completed
            try? await client.saveUpdateCheck(completed, configFingerprint: fingerprint)
        } catch is CancellationError {
            return
        } catch {
            self.error = "The check couldn’t finish. Try again."
        }
    }

    func install(_ item: UpdateItem) async {
        await enqueue(item)
    }

    func enqueue(_ item: UpdateItem) async {
        guard canQueue(item) else { return }
        rowFailures.removeValue(forKey: item.id)
        if installingID != nil {
            queuedItems.append(item)
            if let current = batchProgress {
                batchProgress = (current.current, current.total + 1)
            } else {
                batchProgress = (1, 1 + queuedItems.count)
            }
            return
        }
        await install([item], asBatch: false)
    }

    func installAll(_ approved: [UpdateItem], in scope: Scope) async {
        let current = Set(batchCandidates(in: scope).map(\.id))
        await install(approved.filter { current.contains($0.id) }, asBatch: true)
    }

    func installSelection(_ approved: [UpdateItem]) async {
        let current = Set(allBatchCandidates.map(\.id))
        let selected = approved.filter { current.contains($0.id) }
        guard !selected.isEmpty else { return }
        await install(selected, asBatch: selected.count > 1)
    }

    private func install(_ targets: [UpdateItem], asBatch: Bool) async {
        guard canCheck, let first = targets.first, first.action == .install, let client = app.client else { return }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performInstall(targets, asBatch: asBatch) { [weak self] target in
                try await client.installUpdate(target) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        if self?.installingID == target.id {
                            self?.installProgress = progress
                        }
                    }
                }
            }
        }
        activeInstallTask = task
        await task.value
        activeInstallTask = nil
    }

    func performInstall(_ targets: [UpdateItem], asBatch: Bool,
                        using installer: (UpdateItem) async throws -> UpdateItem) async {
        guard let first = targets.first else { return }
        installingScope = Scope.brew.includes(first) ? .brew : .software
        installingID = first.id
        installProgress = InstallProgress(phase: .preparing)
        isStoppingBatch = false
        error = nil
        defer {
            installingID = nil
            installingScope = nil
            installProgress = nil
            batchProgress = nil
            queuedItems.removeAll()
            isStoppingBatch = false
        }
        var pending = targets
        var completed = 0
        var isBatchRun = asBatch
        var messages: [String] = []
        var offersAppStore = false
        var offersHistory = false
        while true {
            let item: UpdateItem
            if !pending.isEmpty {
                item = pending.removeFirst()
            } else if !isStoppingBatch, !queuedItems.isEmpty {
                item = queuedItems.removeFirst()
                isBatchRun = true
            } else {
                break
            }

            installingScope = Scope.brew.includes(item) ? .brew : .software
            installingID = item.id
            installProgress = InstallProgress(phase: .preparing)
            rowFailures.removeValue(forKey: item.id)

            let remainingCount = pending.count + queuedItems.count
            if isBatchRun || remainingCount > 0 {
                batchProgress = (completed + 1, completed + 1 + remainingCount)
            } else {
                batchProgress = nil
            }

            do {
                let updated = try await installer(item)
                replace(updated)
                recordRecentUpdate(from: item, to: updated)
            } catch is CancellationError {
                queuedItems.removeAll()
                if isBatchRun { messages.append("Update All stopped. Any remaining apps can be updated later.") }
                break
            } catch {
                let recommendsHistory = (error as? UpdateInstallFailure)?.recommendsHistory == true
                rowFailures[item.id] = RowFailure(
                    message: error.localizedDescription,
                    recommendsHistory: recommendsHistory,
                    offersAppStore: item.isMacAppStoreApp
                )
                messages.append("\(item.name)\n\(error.localizedDescription)")
                offersAppStore = offersAppStore || item.isMacAppStoreApp
                // A batch can't point to one app's History, so only a single install offers it.
                offersHistory = !isBatchRun && recommendsHistory
            }
            completed += 1
            if isStoppingBatch {
                pending.removeAll()
                queuedItems.removeAll()
                break
            }
        }
        await app.history.refresh()
        await app.inventory.refresh()
        if !messages.isEmpty {
            presentedError = PresentedError(message: messages.joined(separator: "\n\n"),
                                            offersAppStore: offersAppStore, offersHistory: offersHistory)
        }
    }

    private func recordRecentUpdate(from before: UpdateItem, to after: UpdateItem) {
        guard after.status == .current else { return }
        guard after.installedVersion != before.installedVersion || after.detail == "Update installed." else { return }
        let entry = RecentUpdate(
            id: after.id,
            name: after.name,
            path: after.path,
            isBrew: after.brewPackage != nil,
            isFormula: after.brewPackage?.kind == .formula,
            fromVersion: before.installedVersion,
            toVersion: after.installedVersion,
            updatedAt: Date()
        )
        recentUpdates.removeAll { $0.id == entry.id }
        recentUpdates.insert(entry, at: 0)
    }

    /// Dismisses the alert and opens the existing History overview without selecting a report.
    func showHistory() {
        error = nil
        app.selection = .history
    }

    func open(_ item: UpdateItem) {
        guard let action = item.action else { return }
        let url: URL?
        switch action {
        case .install, .enableStoreUpdates: return
        case .openApp:
            if let path = item.path, let bundleID = item.bundleID {
                openApp(at: path, bundleID: bundleID, name: item.name)
                return
            }
            url = nil
        case .openSystemSettings:
            openSystemSettings()
            return
        case .openStore:
            openAppStore()
            return
        case .openRelease(let link), .openLink(let link):
            url = link
        }
        if let url, NSWorkspace.shared.open(url) { return }
        error = "Evergreen couldn’t open the update for \(item.name)."
    }

    private func openApp(at path: String, bundleID: String, name: String) {
        let identity = ApplicationIdentity(bundleID: bundleID, path: path)
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).filter { !$0.isTerminated }
        if let exact = running.first(where: { app in
            app.bundleURL.map { ApplicationIdentity(bundleID: bundleID, path: $0.path) == identity } == true
        }) {
            exact.activate()
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = !running.isEmpty
        Task {
            do {
                _ = try await NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: configuration)
            } catch {
                self.error = "Evergreen couldn’t open \(name)."
            }
        }
    }

    func openSystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Software-Update-Settings.extension"),
           NSWorkspace.shared.open(url) { return }
        error = "Evergreen couldn’t open Software Update in System Settings."
    }

    func openAppStore() {
        if let url = URL(string: "macappstore://showUpdatesPage"), NSWorkspace.shared.open(url) { return }
        error = "Evergreen couldn’t open App Store Updates."
    }

    private func replace(_ result: UpdateItem) {
        if let index = items.firstIndex(where: { $0.id == result.id }) { items[index] = result }
    }
}

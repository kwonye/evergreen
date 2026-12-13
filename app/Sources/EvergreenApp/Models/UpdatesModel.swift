import AppKit
import EvergreenKit
import Observation

@MainActor
@Observable
final class UpdatesModel {
    enum Scope: Equatable {
        case all, software, packages

        func includes(_ item: UpdateItem) -> Bool {
            switch self {
            case .all: true
            case .software: item.package == nil
            case .packages: item.package != nil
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
        let package: ManagedPackage?
        let fromVersion: String
        let toVersion: String
        let updatedAt: Date
    }

    enum InstallStopMode: Equatable {
        case none, stopAfterCurrent, cancelling
    }

    @ObservationIgnored private unowned let app: AppModel
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var activeCheckTask: Task<Void, Never>?
    @ObservationIgnored private var activeInstallTask: Task<Void, Never>?
    @ObservationIgnored private weak var cacheClient: EngineClient?
    @ObservationIgnored private var recentCheck: UpdateCheckCache?
    @ObservationIgnored private var launchCheckStarted = false
    @ObservationIgnored private var displayedWhitelist: [String] = []
    private(set) var items: [UpdateItem] = []
    private(set) var state: LoadState = .idle
    private(set) var isChecking = false
    private(set) var isCancellingCheck = false
    private(set) var isEnablingStoreUpdates = false
    private(set) var isFinalizingInstall = false
    private(set) var installingID: String?
    private(set) var installingScope: Scope?
    private(set) var installProgress: InstallProgress?
    private(set) var queuedItems: [UpdateItem] = []
    private(set) var installStopMode: InstallStopMode = .none
    var isStoppingAfterCurrent: Bool { installStopMode == .stopAfterCurrent }
    var isCancellingInstall: Bool { installStopMode == .cancelling }
    var isStoppingBatch: Bool { installStopMode != .none }
    private(set) var rowFailures: [String: RowFailure] = [:]
    private(set) var recentUpdates: [RecentUpdate] = []
    private var completedInBatch = 0
    private var isBatchRun = false
    private(set) var checkedAt: Date?
    /// The alert on screen. Its actions belong to this one message, so dismissing the alert
    /// or showing another message can't carry them over.
    private struct PresentedError {
        let id = UUID()
        var message: String
        var offersAppStore = false
        var offersHistory = false
    }

    private var presentedError: PresentedError?
    var errorID: UUID? { presentedError?.id }
    var error: String? {
        get { presentedError?.message }
        set { presentedError = newValue.map { PresentedError(message: $0) } }
    }
    var offerAppStoreOnError: Bool { presentedError?.offersAppStore == true }
    var offerHistoryOnError: Bool { presentedError?.offersHistory == true }

    func dismissError(id: UUID?) {
        guard let id, presentedError?.id == id else { return }
        presentedError = nil
    }

    init(app: AppModel) { self.app = app }

    var isBusy: Bool { isChecking || state.isLoading || installingID != nil || isFinalizingInstall || isEnablingStoreUpdates }
    var canCheck: Bool { !isBusy && app.isEngineReady && !app.scheduler.isBusy && !app.selfUpdate.isInstalling }
    var canCancelCheck: Bool { isChecking && !isCancellingCheck && !isEnablingStoreUpdates }
    var canCancelInstall: Bool { installingID != nil && !isCancellingInstall }
    var hasPendingQueue: Bool { !queuedItems.isEmpty }
    var canStopAfterCurrent: Bool {
        installingID != nil && installStopMode == .none && !queuedItems.isEmpty
    }

    func isQueued(_ id: String) -> Bool {
        queuedItems.contains { $0.id == id }
    }

    func canQueue(_ item: UpdateItem) -> Bool {
        item.action == .install
            && !app.scheduler.isBusy
            && !app.selfUpdate.isInstalling
            && !isChecking
            && !state.isLoading
            && !isEnablingStoreUpdates
            && !isFinalizingInstall
            && installStopMode == .none
            && (app.isEngineReady || installingID != nil)
            && installingID != item.id
            && !isQueued(item.id)
    }

    func canActivate(_ item: UpdateItem) -> Bool {
        switch item.action {
        case .install:
            canQueue(item)
        case .enableStoreUpdates:
            canCheck && app.config.canEdit
        case .openApp:
            !isChecking && !state.isLoading && !app.scheduler.isBusy && !app.selfUpdate.isInstalling
                && !isEnablingStoreUpdates && installingID != item.id
        case .openSystemSettings, .openStore, .openRelease, .openLink:
            installingID != item.id
        case nil:
            false
        }
    }

    var activeBatchProgress: (current: Int, total: Int)? {
        guard installingID != nil else { return nil }
        let total = completedInBatch + 1 + queuedItems.count
        guard isBatchRun || total > 1 else { return nil }
        return (completedInBatch + 1, total)
    }

    func batchProgress(in scope: Scope) -> (current: Int, total: Int)? {
        guard let progress = activeBatchProgress else { return nil }
        return (scope == .all || installingScope == scope) ? progress : nil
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
        batchCandidates(in: .software) + (app.hasPackageManagers ? batchCandidates(in: .packages) : [])
    }

    func recentUpdates(in scope: Scope) -> [RecentUpdate] {
        switch scope {
        case .all: recentUpdates
        case .software: recentUpdates.filter { $0.package == nil }
        case .packages: recentUpdates.filter { $0.package != nil }
        }
    }

    func clearRecentUpdates(in scope: Scope) {
        switch scope {
        case .all: recentUpdates.removeAll()
        case .software: recentUpdates.removeAll { $0.package == nil }
        case .packages: recentUpdates.removeAll { $0.package != nil }
        }
    }

    func dismissFailure(for id: String) {
        rowFailures.removeValue(forKey: id)
    }

    func dequeue(_ id: String) {
        queuedItems.removeAll { $0.id == id }
    }

    func cancelCheck() {
        guard canCancelCheck else { return }
        isCancellingCheck = true
        activeCheckTask?.cancel()
    }

    func cancelCurrentInstall() {
        guard canCancelInstall else { return }
        installStopMode = .cancelling
        queuedItems.removeAll()
        activeInstallTask?.cancel()
    }

    func stopAfterCurrent() {
        guard canStopAfterCurrent else { return }
        installStopMode = .stopAfterCurrent
        queuedItems.removeAll()
    }

    func load() async {
        let needsInventory = state == .idle || cacheClient !== app.client
        if needsInventory {
            await reloadInventory()
        } else {
            await syncInventoryIfNeeded()
        }
        guard state == .loaded, launchCheckStarted else { return }
        await check(automatic: true, reuseInventory: needsInventory)
    }

    func syncInventoryIfNeeded() async {
        guard !isBusy, app.isEngineReady, !app.scheduler.isBusy else { return }
        if state == .idle || cacheClient !== app.client {
            await reloadInventory()
        } else if state == .loaded, displayedWhitelist != app.config.patterns {
            // Whitelist edits invalidate affected rows without checking every app again.
            let previous = UpdateCheckCache(attemptedAt: Date(), checkedAt: checkedAt,
                                            items: items.filter { $0.status != .excluded })
            await reloadInventory(preserving: previous)
        }
    }

    private func reloadInventory(preserving previous: UpdateCheckCache? = nil) async {
        guard let client = app.client else { return }
        await app.refreshPackageManagerAvailability()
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
        guard !isBusy, app.isEngineReady, !app.scheduler.isBusy, !app.selfUpdate.isInstalling,
              let client = app.client else { return nil }
        if automatic, recentCheck?.allowsAutomaticCheck(at: Date()) == false { return nil }
        isChecking = true
        isCancellingCheck = false
        error = nil
        // A check belongs to the app, so leaving the pane doesn't cancel it.
        let task = Task { await performCheck(client, reuseInventory: reuseInventory) }
        activeCheckTask = task
        return task
    }

    private func performCheck(_ client: EngineClient, reuseInventory: Bool) async {
        defer {
            isChecking = false
            isCancellingCheck = false
            activeCheckTask = nil
            if !isEnablingStoreUpdates {
                Task { @MainActor [weak self] in await self?.app.scheduler.runQueuedIfReady() }
            }
        }
        let previousItems = items
        let previousDate = checkedAt
        if !reuseInventory { await reloadInventory() }
        guard state == .loaded else { return }
        do {
            try Task.checkCancellation()
            let started = Date()
            let fingerprint = await client.updateConfigFingerprint()
            let attempted = UpdateCheckCache(attemptedAt: started, checkedAt: previousDate ?? checkedAt,
                                             items: previousItems.isEmpty ? items : previousItems)
            recentCheck = attempted
            try? await client.saveUpdateCheck(attempted, configFingerprint: fingerprint)
            checkedAt = nil
            try await client.checkForUpdates(items) { [weak self] result in
                await self?.replace(result)
            }
            checkedAt = Date()
            let completed = UpdateCheckCache(attemptedAt: started, checkedAt: checkedAt, items: items)
            recentCheck = completed
            try? await client.saveUpdateCheck(completed, configFingerprint: fingerprint)
        } catch is CancellationError {
            checkedAt = previousDate
            return
        } catch {
            checkedAt = previousDate
            self.error = "The check couldn’t finish. Try again."
        }
    }

    func enableStoreUpdates(for target: UpdateItem? = nil) async {
        guard canCheck, app.config.canEdit, let client = app.client else { return }
        isEnablingStoreUpdates = true
        var settings = app.config.settings
        settings.directAppStoreUpdates = true
        guard app.config.save(settings: settings) else {
            isEnablingStoreUpdates = false
            return
        }
        isChecking = true
        isCancellingCheck = false
        error = nil
        await performCheck(client, reuseInventory: false)
        guard let target else {
            isEnablingStoreUpdates = false
            Task { @MainActor [weak self] in await self?.app.scheduler.runQueuedIfReady() }
            return
        }
        guard error == nil, state == .loaded else {
            isEnablingStoreUpdates = false
            Task { @MainActor [weak self] in await self?.app.scheduler.runQueuedIfReady() }
            return
        }
        guard let row = items.first(where: { $0.id == target.id && $0.bundleID == target.bundleID }),
              row.action == .install, row.offeredVersion == target.offeredVersion else {
            isEnablingStoreUpdates = false
            error = "The update offer for \(target.name) changed. Review the refreshed list."
            Task { @MainActor [weak self] in await self?.app.scheduler.runQueuedIfReady() }
            return
        }
        let resolvedTarget = Self.withLiveRunningStatus(row)
        guard let task = startInstallTask([resolvedTarget], asBatch: false, client: client) else {
            isEnablingStoreUpdates = false
            Task { @MainActor [weak self] in await self?.app.scheduler.runQueuedIfReady() }
            return
        }
        isEnablingStoreUpdates = false
        await task.value
    }

    static func liveRunningApps() -> Set<ApplicationIdentity> {
        Set(NSWorkspace.shared.runningApplications.compactMap { app in
            guard !app.isTerminated, app.activationPolicy != .prohibited,
                  let id = app.bundleIdentifier, let url = app.bundleURL else { return nil }
            return ApplicationIdentity(bundleID: id, path: url.path)
        })
    }

    static func withLiveRunningStatus(_ item: UpdateItem, running: Set<ApplicationIdentity>? = nil) -> UpdateItem {
        guard let path = item.path, let id = item.bundleID else { return item }
        let apps = running ?? liveRunningApps()
        return item.withRunningStatus(apps.contains(ApplicationIdentity(bundleID: id, path: path)))
    }

    func install(_ item: UpdateItem) async {
        await enqueue(item)
    }

    func enqueue(_ item: UpdateItem) async {
        guard canQueue(item) else { return }
        rowFailures.removeValue(forKey: item.id)
        if installingID != nil {
            queuedItems.append(item)
            isBatchRun = true
            return
        }
        guard canCheck, let client = app.client,
              let task = startInstallTask([item], asBatch: false, client: client) else { return }
        await task.value
    }

    func installAll(_ approved: [UpdateItem], in scope: Scope) async {
        guard canCheck, let client = app.client else { return }
        let current = Set(batchCandidates(in: scope).map(\.id))
        let targets = deduplicated(approved.filter { current.contains($0.id) })
        guard !targets.isEmpty, let task = startInstallTask(targets, asBatch: true, client: client) else { return }
        await task.value
    }

    @discardableResult
    func startInstallSelection(_ approved: [UpdateItem]) -> Bool {
        guard canCheck, let client = app.client else { return false }
        let current = Set(allBatchCandidates.map(\.id))
        let selected = deduplicated(approved.filter { current.contains($0.id) })
        guard !selected.isEmpty else { return false }
        return startInstallTask(selected, asBatch: selected.count > 1, client: client) != nil
    }

    func installSelection(_ approved: [UpdateItem]) async {
        guard canCheck, let client = app.client else { return }
        let current = Set(allBatchCandidates.map(\.id))
        let selected = deduplicated(approved.filter { current.contains($0.id) })
        guard !selected.isEmpty,
              let task = startInstallTask(selected, asBatch: selected.count > 1, client: client) else { return }
        await task.value
    }

    private func deduplicated(_ targets: [UpdateItem]) -> [UpdateItem] {
        var seen = Set<String>()
        return targets.filter { seen.insert($0.id).inserted }
    }

    private func startInstallTask(_ targets: [UpdateItem], asBatch: Bool, client: EngineClient) -> Task<Void, Never>? {
        let deduped = deduplicated(targets)
        guard let first = deduped.first, first.action == .install else { return nil }
        configureInstallState(deduped, asBatch: asBatch)
        let task = Task { [weak self] in
            guard let self else { return }
            await self.runInstallLoop(first: first) { [weak self] target in
                try await client.installUpdate(target) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        if self?.installingID == target.id {
                            self?.installProgress = progress
                        }
                    }
                }
            }
            self.activeInstallTask = nil
        }
        activeInstallTask = task
        return task
    }

    private func configureInstallState(_ deduped: [UpdateItem], asBatch: Bool) {
        guard let first = deduped.first else { return }
        installingScope = Scope.packages.includes(first) ? .packages : .software
        installingID = first.id
        installProgress = InstallProgress(phase: .preparing)
        queuedItems = Array(deduped.dropFirst())
        installStopMode = .none
        isBatchRun = asBatch || deduped.count > 1
        completedInBatch = 0
        error = nil
    }

    func performInstall(_ targets: [UpdateItem], asBatch: Bool,
                        using installer: (UpdateItem) async throws -> UpdateItem) async {
        let deduped = deduplicated(targets)
        guard let first = deduped.first else { return }
        configureInstallState(deduped, asBatch: asBatch)
        await runInstallLoop(first: first, using: installer)
    }

    private func runInstallLoop(first: UpdateItem,
                                using installer: (UpdateItem) async throws -> UpdateItem) async {
        defer {
            installingID = nil
            installingScope = nil
            installProgress = nil
            queuedItems.removeAll()
            installStopMode = .none
            isBatchRun = false
            completedInBatch = 0
            isFinalizingInstall = false
        }
        var messages: [String] = []
        var offersAppStore = false
        var offersHistory = false
        var nextItem: UpdateItem? = first
        while let item = nextItem {
            if installStopMode == .cancelling || Task.isCancelled {
                queuedItems.removeAll()
                if isBatchRun { messages.append("Update All stopped. Any remaining apps can be updated later.") }
                break
            }
            installingScope = Scope.packages.includes(item) ? .packages : .software
            installingID = item.id
            installProgress = InstallProgress(phase: .preparing)
            rowFailures.removeValue(forKey: item.id)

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
            completedInBatch += 1
            if installStopMode != .none {
                queuedItems.removeAll()
                break
            }
            nextItem = queuedItems.isEmpty ? nil : queuedItems.removeFirst()
        }
        isFinalizingInstall = true
        installingID = nil
        installingScope = nil
        installProgress = nil
        queuedItems.removeAll()
        installStopMode = .none
        isBatchRun = false
        completedInBatch = 0
        await Task { @MainActor [app] in
            await app.history.refresh()
            await app.inventory.refresh()
        }.value
        isFinalizingInstall = false
        if !messages.isEmpty {
            presentedError = PresentedError(message: messages.joined(separator: "\n\n"),
                                            offersAppStore: offersAppStore, offersHistory: offersHistory)
        }
        Task { @MainActor [weak self] in await self?.app.scheduler.runQueuedIfReady() }
    }

    private func recordRecentUpdate(from before: UpdateItem, to after: UpdateItem) {
        guard after.status == .current else { return }
        guard after.installedVersion != before.installedVersion || after.detail == "Update installed." else { return }
        let entry = RecentUpdate(
            id: after.id,
            name: after.name,
            path: after.path,
            package: after.package,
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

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
    @ObservationIgnored private var activeCheckTask: Task<Void, Never>?
    @ObservationIgnored private var activeInstallTask: Task<Void, Never>?
    @ObservationIgnored private weak var cacheClient: EngineClient?
    @ObservationIgnored private var refreshQueue = UpdateRefreshQueue()
    @ObservationIgnored private var automaticChecksEnabled = false
    @ObservationIgnored private var displayedWhitelist: [String] = []
    private(set) var items: [UpdateItem] = []
    private(set) var unavailableManagers = Set<PackageManagerID>()
    private(set) var checkWasCancelled = false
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
            scope.includes($0) && $0.hasAvailableUpdate
        }
    }
    func batchCandidates(in scope: Scope) -> [UpdateItem] {
        items.filter { scope.includes($0) && $0.isBatchCandidate }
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
        if app.launchOptions.snapshotDirectory != nil {
            if state == .idle { await reloadInventory() }
            return
        }
        await syncInventoryIfNeeded()
    }

    func syncInventoryIfNeeded() async {
        guard app.launchOptions.snapshotDirectory == nil else { return }
        if cacheClient !== app.client, !isBusy, state.errorMessage == nil { requestCheck() }
        if state == .loaded, displayedWhitelist != app.config.patterns { requestInventory() }
        refreshIfNeeded()
    }

    func enableAutomaticChecks() {
        automaticChecksEnabled = true
        refreshIfNeeded()
    }

    func requestCheck() { refreshQueue.request(.check) }
    func requestInventory() { refreshQueue.request(.inventory) }

    func check() async {
        await startCheck()?.value
    }

    @discardableResult
    func startCheck(onSuccess: (() -> Void)? = nil) -> Task<Void, Never>? {
        guard canCheck, app.launchOptions.snapshotDirectory == nil else { return nil }
        automaticChecksEnabled = true
        error = nil
        requestCheck()
        return refreshIfNeeded(onSuccess: onSuccess)
    }

    @discardableResult
    func refreshIfNeeded(onSuccess: (() -> Void)? = nil) -> Task<Void, Never>? {
        guard let client = app.client,
              let job = refreshQueue.takeIfReady(automaticChecksEnabled && canCheck, at: Date()) else { return nil }
        // The app owns the task so leaving the pane doesn't cancel a refresh.
        switch job {
        case .check:
            isChecking = true
            isCancellingCheck = false
            let task = Task {
                await performCheck(client)
                // Capture the review before a queued inventory refresh can start.
                guard !Task.isCancelled, app.client === client, canCheck, state == .loaded,
                      checkedAt != nil, refreshQueue.pending != .check else { return }
                onSuccess?()
            }
            activeCheckTask = task
            return task
        case .inventory:
            state = .loading
            return Task {
                let previous = UpdateCheckCache(attemptedAt: Date(), checkedAt: checkedAt,
                                                items: items.filter { $0.status != .excluded })
                await reloadInventory(preserving: previous)
                // Only unchanged rows may inherit a previous check.
                if state == .loaded, items.contains(where: { $0.status == .readyToCheck }) {
                    checkedAt = nil
                    // Returning to the window may have queued this inventory during a cancelled check.
                    // Keep the rows unchecked until a new check is requested or the cooldown ends.
                    if !checkWasCancelled { requestCheck() }
                }
                refreshIfNeeded()
            }
        }
    }

    @discardableResult
    private func reloadInventory(preserving previous: UpdateCheckCache? = nil, problems: UpdateProblems? = nil) async -> [UpdateItem]? {
        guard let client = app.client else { return nil }
        state = .loading
        await app.refreshPackageManagerAvailability()
        do {
            let patterns = app.config.patterns
            let loaded = try await client.loadUpdateInventory(problems: problems)
            let inventory = loaded.items
            unavailableManagers = loaded.unavailableManagers
            displayedWhitelist = patterns
            if cacheClient !== client, let cached = await client.cachedUpdateCheck(), cached.matchesConfig,
               let completed = cached.check.checkedAt, !cached.check.allowsAutomaticCheck(at: Date()) {
                items = cached.check.restore(into: inventory)
                if !isChecking, !items.contains(where: { $0.status == .readyToCheck }) { checkedAt = completed }
            } else {
                items = previous?.restore(into: inventory) ?? inventory
            }
            cacheClient = client
            state = .loaded
            // Use fresh actions for discovery even if we can show a cached row while checking.
            return inventory
        } catch {
            checkedAt = nil
            items = []
            unavailableManagers = []
            state = .failed("Evergreen couldn’t read your installed apps or configuration.")
            return nil
        }
    }

    private func performCheck(_ client: EngineClient) async {
        checkWasCancelled = false
        defer {
            isChecking = false
            isCancellingCheck = false
            activeCheckTask = nil
            if !isEnablingStoreUpdates {
                Task { @MainActor [weak self] in
                    await self?.app.scheduler.runQueuedIfReady()
                    self?.refreshIfNeeded()
                }
            }
        }
        checkedAt = nil
        let started = Date()
        let fingerprint = await client.updateConfigFingerprint()
        let batch = app.telemetry.problems?.begin()
        guard let inventory = await reloadInventory(problems: batch?.problems) else {
            app.telemetry.capture(.checkFinished, ["outcome": Task.isCancelled ? "cancelled" : "failed"])
            return
        }
        let attempted = UpdateCheckCache(attemptedAt: started, checkedAt: nil, items: inventory)
        try? await client.saveUpdateCheck(attempted, configFingerprint: fingerprint)
        do {
            try Task.checkCancellation()
            try await client.checkForUpdates(inventory) { [weak self] result in
                await self?.replace(result)
            }
            try Task.checkCancellation()
            guard await client.updateConfigFingerprint() == fingerprint, refreshQueue.pending != .check else {
                requestCheck()
                return
            }
            if let batch {
                items.forEach(batch.problems.checked)
                app.telemetry.problems?.submit(batch)
            }
            checkedAt = Date()
            let completed = UpdateCheckCache(attemptedAt: started, checkedAt: checkedAt, items: items)
            try? await client.saveUpdateCheck(completed, configFingerprint: fingerprint)
            app.telemetry.capture(.checkFinished, [
                "outcome": "completed", "available": TelemetryClient.bucket(updateCount(in: .all)),
            ])
        } catch {
            items = inventory
            if error is CancellationError {
                checkWasCancelled = true
                app.telemetry.capture(.checkFinished, ["outcome": "cancelled"])
            } else {
                self.error = "The check couldn’t finish. Try again."
                app.telemetry.capture(.checkFinished, ["outcome": "failed"])
            }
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
        await performCheck(client)
        guard let target else {
            isEnablingStoreUpdates = false
            Task { @MainActor [weak self] in await self?.app.scheduler.runQueuedIfReady() }
            return
        }
        guard error == nil, state == .loaded, checkedAt != nil else {
            if error == nil, state == .loaded {
                error = "The update list changed. Review it again before installing."
            }
            isEnablingStoreUpdates = false
            Task { @MainActor [weak self] in await self?.app.scheduler.runQueuedIfReady() }
            return
        }
        guard let row = items.first(where: { Self.matchesOffer($0, target) }), row.action == .install else {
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
        let targets = reviewedTargets(approved, in: batchCandidates(in: scope))
        guard !targets.isEmpty, let task = startInstallTask(targets, asBatch: true, client: client) else { return }
        await task.value
    }

    @discardableResult
    func startInstallSelection(_ approved: [UpdateItem]) -> Bool {
        guard canCheck, let client = app.client else { return false }
        let selected = reviewedTargets(approved, in: allBatchCandidates)
        guard !selected.isEmpty else { return false }
        return startInstallTask(selected, asBatch: selected.count > 1, client: client) != nil
    }

    func installSelection(_ approved: [UpdateItem]) async {
        guard canCheck, let client = app.client else { return }
        let selected = reviewedTargets(approved, in: allBatchCandidates)
        guard !selected.isEmpty,
              let task = startInstallTask(selected, asBatch: selected.count > 1, client: client) else { return }
        await task.value
    }

    static func matchesOffer(_ live: UpdateItem, _ reviewed: UpdateItem) -> Bool {
        live.id == reviewed.id && live.bundleID == reviewed.bundleID && live.package == reviewed.package
            && live.installedVersion == reviewed.installedVersion && live.installedBuild == reviewed.installedBuild
            && live.offeredVersion == reviewed.offeredVersion && live.isMacAppStoreApp == reviewed.isMacAppStoreApp
            && live.repository == reviewed.repository && live.hasSameUpdateRoute(as: reviewed)
    }

    private func reviewedTargets(_ approved: [UpdateItem], in candidates: [UpdateItem]) -> [UpdateItem] {
        let current = Dictionary(candidates.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        guard approved.allSatisfy({ item in
            guard let live = current[item.id] else { return false }
            return Self.matchesOffer(live, item)
        }) else {
            error = "The update list changed. Review it again before installing."
            return []
        }
        // The installer also checks that the reviewed running state still matches.
        return deduplicated(approved)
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
        var cancelled = false
        let batch = app.telemetry.problems?.begin()
        var nextItem: UpdateItem? = first
        while let item = nextItem {
            if installStopMode == .cancelling || Task.isCancelled {
                cancelled = true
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
                batch?.problems.installed(updated)
                replace(updated)
                recordRecentUpdate(from: item, to: updated)
            } catch is CancellationError {
                cancelled = true
                queuedItems.removeAll()
                if isBatchRun { messages.append("Update All stopped. Any remaining apps can be updated later.") }
                break
            } catch {
                if !Task.isCancelled && installStopMode != .cancelling { batch?.problems.installFailed(item, error: error) }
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
        let stopped = cancelled || installStopMode != .none
        app.telemetry.problems?.submit(batch)
        app.telemetry.capture(.installFinished, [
            "outcome": stopped ? "cancelled" : (messages.isEmpty ? "completed" : "failed"),
            "batch": isBatchRun, "count": TelemetryClient.bucket(completedInBatch),
        ])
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
        requestInventory()
        Task { @MainActor [weak self] in
            await self?.app.scheduler.runQueuedIfReady()
            self?.refreshIfNeeded()
        }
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

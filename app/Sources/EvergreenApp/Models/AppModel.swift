import AppKit
import EvergreenKit
import Foundation
import Network
import Observation

enum SidebarSection: String, CaseIterable, Identifiable, Hashable {
    case all, updates, packages, whitelist, history

    var id: Self { self }

    /// Keeps older launch arguments and saved selections working.
    init?(launchName: String) {
        switch launchName.lowercased() {
        case "all", "allupdates", "everything", "universal": self = .all
        case "updates", "running", "apps", "runningapps": self = .updates
        case "packages", "brew", "homebrew": self = .packages
        case "whitelist": self = .whitelist
        case "history": self = .history
        default: return nil
        }
    }

    var title: String {
        switch self {
        case .all: "All Updates"
        case .updates: "Apps & macOS"
        case .packages: "Packages"
        case .whitelist: "Whitelist"
        case .history: "History"
        }
    }

    var symbol: String {
        switch self {
        case .all: "arrow.down.circle"
        case .updates: "arrow.down.app"
        case .packages: "shippingbox"
        case .whitelist: "checklist"
        case .history: "clock.arrow.circlepath"
        }
    }

    var shortcut: Character {
        switch self {
        case .all: "1"
        case .updates: "2"
        case .packages: "3"
        case .whitelist: "4"
        case .history: "5"
        }
    }
}

enum LoadState: Equatable {
    case idle, loading, loaded, failed(String)

    var isLoading: Bool { self == .loading }
    var errorMessage: String? {
        if case .failed(let message) = self { return message }
        return nil
    }
}

/// Root state: app preferences, the native engine, and the feature view models.
@MainActor
@Observable
final class AppModel {
    enum EngineState: Equatable {
        case loading
        case ready
    }

    enum Activity: Equatable {
        case starting
        case idle
        case loadingInventory
        case checkingUpdates(cancelling: Bool)
        case reviewingUpdates
        case enablingStoreUpdates
        case installingUpdates(cancelling: Bool, stoppingAfterCurrent: Bool)
        case finalizingInstall
        case runningScheduledUpdates
        case installingSelfUpdate

        var isBusy: Bool { self != .idle }

        var isUpdating: Bool {
            switch self {
            case .enablingStoreUpdates, .installingUpdates, .finalizingInstall, .runningScheduledUpdates, .installingSelfUpdate:
                true
            default:
                false
            }
        }
    }

    enum DefaultsKey {
        static let stateDirectory = "stateDirectory"
        static let menuBar = "showMenuBar"
        static let hideDock = "hideDockIcon"
        static let selection = "selectedPane"
        static let setupCompleted = "setupCompleted"
        static let setupPostponed = "setupPostponed"
        static let migratedUniversalDefault = "migratedUniversalDefault"
    }

    /// Sidebar selection, persisted across launches (a `--pane` launch argument overrides it).
    var selection: SidebarSection? {
        didSet {
            guard selection != oldValue else { return }
            // Pending menu reviews can move between update panes. History and
            // Whitelist have no progress or cancel controls. Never carry an
            // already presented approval onto a different pane.
            if selection == .history || selection == .whitelist || updates.reviewState.selection != nil {
                updates.closeReview()
            }
            // Snapshot/QA runs must not overwrite the user's remembered pane.
            if launchOptions.snapshotDirectory == nil {
                UserDefaults.standard.set(selection?.rawValue, forKey: DefaultsKey.selection)
            }
        }
    }

    var showMenuBar: Bool {
        didSet {
            guard showMenuBar != oldValue else { return }
            UserDefaults.standard.set(showMenuBar, forKey: DefaultsKey.menuBar)
            if !showMenuBar && hideDockIcon { hideDockIcon = false }
        }
    }

    var hideDockIcon: Bool {
        didSet {
            guard hideDockIcon != oldValue else { return }
            if hideDockIcon && !showMenuBar { showMenuBar = true }
            UserDefaults.standard.set(hideDockIcon, forKey: DefaultsKey.hideDock)
            applyDockPreference()
        }
    }

    func applyDockPreference() {
        let policy: NSApplication.ActivationPolicy = hideDockIcon ? .accessory : .regular
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }

    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var scheduleTask: Task<Void, Never>?
    @ObservationIgnored private var networkTask: Task<Void, Never>?
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var refreshQueued = false
    @ObservationIgnored private var lastReturn: Date?
    @ObservationIgnored private var configFingerprint: String?

    var hasCompletedSetup: Bool { UserDefaults.standard.bool(forKey: DefaultsKey.setupCompleted) }
    var showingSetup = false

    var shouldOfferSetup: Bool {
        !hasCompletedSetup && !UserDefaults.standard.bool(forKey: DefaultsKey.setupPostponed)
            && launchOptions.pane == nil && launchOptions.configPath == nil
            && launchOptions.snapshotDirectory == nil && !launchOptions.openSettings
    }

    func postponeSetup() {
        UserDefaults.standard.set(true, forKey: DefaultsKey.setupPostponed)
    }

    func completeSetup() {
        UserDefaults.standard.set(true, forKey: DefaultsKey.setupCompleted)
        telemetry.capture(.setupCompleted)
    }

    /// Starts the engine, the launch check, Evergreen's own updater and the schedule loop once. Every caller,
    /// including the app delegate at launch, waits for the same start.
    func startIfNeeded() async {
        if startTask == nil { startTask = Task { await start() } }
        await startTask?.value
    }

    private func start() async {
        await bootstrap()
        if launchOptions.snapshotDirectory == nil {
            resignActiveObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.lastInUse = Date() }
            }
            client?.clearSelfUpdateInstall()
            appUpdater = AppUpdater { [weak self] version, install in
                self?.selfUpdate.ready(version: version) { self?.replaceEvergreen(using: install) }
            }
            watchForReturn()
            scheduleTask = Task { [weak self] in
                while !Task.isCancelled, self != nil {
                    await self?.refresh()
                    self?.selfUpdate.installIfQuiet()
                    try? await Task.sleep(for: .seconds(30))
                }
            }
            networkTask = Task { [weak self] in
                var disconnected = false
                for await path in NWPathMonitor() {
                    guard let self else { return }
                    if disconnected && path.status == .satisfied {
                        self.updates.requestCheck()
                        await self.refresh()
                    }
                    disconnected = path.status != .satisfied
                }
            }
        }
    }

    func refreshOnReturn(afterWake: Bool = false) {
        guard scheduleTask != nil else { return }
        let now = Date()
        if afterWake || lastReturn.map({ now.timeIntervalSince($0) >= 30 }) != false {
            updates.requestInventory()
            lastReturn = now
            if selection == .whitelist { Task { await inventory.refresh() } }
        }
        Task { await refresh() }
    }

    /// Check for work before starting a potentially long availability scan. The launch
    /// agent and CLI can finish runs even when automatic updates are disabled in this app.
    private func refresh() async {
        guard let client else { return }
        guard !refreshing else {
            refreshQueued = true
            return
        }
        refreshing = true
        defer { refreshing = false }
        repeat {
            refreshQueued = false
            let fingerprint = await client.updateConfigFingerprint()
            if let configFingerprint, fingerprint != configFingerprint {
                config.reload()
                // Enabling Store updates already checks the saved configuration and
                // verifies its fingerprint before acting on the approved offer.
                if !updates.isEnablingStoreUpdates { updates.requestCheck() }
            }
            configFingerprint = fingerprint
            await scheduler.runScheduledIfDue()
            await history.refresh(ifChangedOnly: true)
            updates.enableAutomaticChecks()
        } while refreshQueued
    }

    @ObservationIgnored private var returnObservers: [NSObjectProtocol] = []

    /// A schedule missed while the Mac was asleep or locked runs when someone is back. The schedule loop would
    /// notice within 30 seconds; these start the check right away on wake, unlock and fast user switching.
    private func watchForReturn() {
        let check: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor in self?.refreshOnReturn(afterWake: true) }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        returnObservers = [
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil,
                                                   queue: .main) { [weak self] notification in
                guard let window = notification.object as? NSWindow else { return }
                MainActor.assumeIsolated {
                    if window === self?.mainWindow { self?.updates.closeReview() }
                }
            },
            NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                                   queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refreshOnReturn() }
            },
            workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main, using: check),
            workspace.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main,
                                  using: check),
            DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main, using: check),
        ]
    }

    /// Custom `--state-dir` (empty = engine default ~/Library/Application Support/Evergreen).
    var stateDirectoryPath: String {
        didSet { if stateDirectoryPath != oldValue { UserDefaults.standard.set(stateDirectoryPath, forKey: DefaultsKey.stateDirectory) } }
    }

    var stateDirectory: URL { HistoryStore.resolveStateDirectory(preference: stateDirectoryPath) }

    /// Incremented to ask the main window to open Settings (used by the snapshot QA mode and sidebar schedule pill).
    var settingsRequest = 0
    var requestedSettingsTab: String?
    var whitelistAddRequest = 0

    func openSettings(tab: String? = nil) {
        requestedSettingsTab = tab
        settingsRequest += 1
    }

    private(set) var engineState: EngineState = .loading
    /// Homebrew's usual location answers at once; `refreshPackageManagerAvailability()` then checks every manager
    /// on the login shell's PATH.
    private(set) var hasPackageManagers = EngineClient.hasHomebrewInStandardLocation
    @ObservationIgnored private var requestedSelection: SidebarSection?
    var defaultUpdatesSection: SidebarSection { hasPackageManagers ? .all : .updates }
    var sidebarSections: [SidebarSection] {
        SidebarSection.allCases.filter { ($0 != .packages && $0 != .all) || hasPackageManagers }
    }
    private(set) var client: EngineClient?

    let configStore: ConfigStore
    let launchOptions: LaunchOptions
    let telemetry: TelemetryClient
    let loginItem = LoginItemModel()
    let backgroundUpdates = LoginItemModel(agentPlist: AppInfo.scheduleAgentPlist)
    private(set) var appUpdater: AppUpdater?
    var activity: Activity {
        if engineState == .loading { return .starting }
        if selfUpdate.isInstalling { return .installingSelfUpdate }
        if scheduler.isBusy { return .runningScheduledUpdates }
        if updates.isEnablingStoreUpdates { return .enablingStoreUpdates }
        if updates.installingID != nil {
            return .installingUpdates(cancelling: updates.isCancellingInstall,
                                      stoppingAfterCurrent: updates.isStoppingAfterCurrent)
        }
        if updates.isFinalizingInstall { return .finalizingInstall }
        if updates.isChecking { return .checkingUpdates(cancelling: updates.isCancellingCheck) }
        if updates.state.isLoading { return .loadingInventory }
        if updates.reviewState.selection != nil { return .reviewingUpdates }
        return .idle
    }

    var busyReason: String? {
        switch activity {
        case .starting: "Starting Evergreen…"
        case .idle: nil
        case .loadingInventory: "Loading installed apps and packages…"
        case .checkingUpdates(cancelling: true): "Stopping update check…"
        case .checkingUpdates(cancelling: false): "Checking for updates…"
        case .reviewingUpdates: "Finish reviewing updates in the main window."
        case .enablingStoreUpdates: "Enabling in-app App Store updates…"
        case .installingUpdates(cancelling: true, _): "Cancelling current update…"
        case .installingUpdates(_, stoppingAfterCurrent: true): "Finishing current update…"
        case .installingUpdates: "An update is in progress."
        case .finalizingInstall: "Finishing update…"
        case .runningScheduledUpdates: "A scheduled update run is in progress."
        case .installingSelfUpdate: "Installing Evergreen update…"
        }
    }

    var canEditConfiguration: Bool { config.canEdit && !activity.isBusy }

    var canRefreshCurrentPane: Bool {
        switch selection ?? defaultUpdatesSection {
        case .all, .updates, .packages: updates.canCheck
        case .history: isEngineReady && !history.state.isLoading
        case .whitelist: isEngineReady && !inventory.state.isLoading && !activity.isBusy
        }
    }

    var canCheckForEvergreenUpdates: Bool { appUpdater?.canCheck == true && !activity.isBusy }

    var evergreenUpdateAvailabilityMessage: String? {
        if !AppUpdater.hasFeed {
            return AppInfo.isDevelopmentBuild
                ? "Evergreen Dev builds don’t receive in-app updates."
                : "This build has no update feed for Evergreen."
        }
        if isApplying { return "Check again after the current update run finishes." }
        if activity.isBusy {
            return switch activity {
            case .starting, .loadingInventory, .reviewingUpdates: busyReason
            default: "Check again after the current update check finishes."
            }
        }
        return nil
    }

    func checkForEvergreenUpdates() {
        guard canCheckForEvergreenUpdates else { return }
        appUpdater?.check()
    }

    /// Installs a downloaded Evergreen update once no run is in progress and nobody is using Evergreen.
    @ObservationIgnored private(set) lazy var selfUpdate = SelfUpdateInstaller(
        isApplying: { [unowned self] in isApplying },
        isInUse: { [unowned self] in isInUse() },
        holdRunLock: { [unowned self] in client?.holdRunLock() },
        willInstall: { [unowned self] version, quietly in
            if quietly { SelfUpdateRelaunch.record(version: version, windowOpen: mainWindow?.isVisible == true) }
        })
    @ObservationIgnored private weak var mainWindow: NSWindow?
    @ObservationIgnored private var keepsWindowClosedAfterUpdate = false

    /// After a background self-update, Sparkle reopens Evergreen and SwiftUI shows the main window. Put it away
    /// again when it was closed before the update. Ordering it out keeps its views running, and reopening Evergreen
    /// or choosing Open Evergreen shows it as usual.
    func attachMainWindow(_ window: NSWindow) {
        mainWindow = window
        guard keepsWindowClosedAfterUpdate else { return }
        keepsWindowClosedAfterUpdate = false
        window.orderOut(nil)
        // SwiftUI can order the window in after handing it over.
        Task { @MainActor in
            for _ in 0..<20 {
                if window.isVisible {
                    window.orderOut(nil)
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    @ObservationIgnored private var lastInUse = Date()
    @ObservationIgnored private var resignActiveObserver: NSObjectProtocol?

    /// Evergreen counts as in use while it's the active app, for a minute after someone switches away, and for a
    /// minute after launch, so it never reopens itself under someone who just opened it or just looked at it.
    func isInUse(now: Date = Date(), isActive: Bool = NSApp.isActive) -> Bool {
        if isActive { lastInUse = now }
        return now.timeIntervalSince(lastInUse) < Self.inUseGrace
    }

    static let inUseGrace: TimeInterval = 60

    func installEvergreenUpdateNow() {
        selfUpdate.installNow()
    }

    static let selfUpdateCheckTimeout: Duration = .seconds(300)

    /// Before a scheduled run, here or in the background agent, Evergreen installs a newer version of itself first
    /// and reopens, and the run starts on the new version. True while the run has to wait for that.
    func updateEvergreenBeforeRun(scheduledFor slot: Date) async -> Bool {
        let check: (() async -> Void)? = if let appUpdater, AppUpdater.installsAutomatically {
            { await appUpdater.checkNow(timeout: Self.selfUpdateCheckTimeout) }
        } else {
            nil
        }
        let waits = await selfUpdate.updateBeforeRun(scheduledFor: slot, check: check)
        // Lets the background agent start the run.
        if !waits, let client, !client.checkedSelfUpdate(before: slot) { try? client.recordSelfUpdateCheck(before: slot) }
        return waits
    }

    /// Sparkle reopens Evergreen through Launch Services, which hands the request to a running background agent
    /// instead, since the agent runs from the same app. Agents quit once they see the install record, so give them a
    /// moment first.
    private func replaceEvergreen(using install: @escaping () -> Void) {
        try? client?.recordSelfUpdateInstall()
        Task { @MainActor in
            for _ in 0..<40 where Self.backgroundAgentIsRunning() { try? await Task.sleep(for: .milliseconds(250)) }
            install()
        }
    }

    private static func backgroundAgentIsRunning() -> Bool {
        let bundle = Bundle.main.bundleURL.resolvingSymlinksInPath().path
        return NSWorkspace.shared.runningApplications.contains {
            $0.bundleURL?.resolvingSymlinksInPath().path == bundle && $0.processIdentifier != getpid() && !$0.isTerminated
        }
    }

    @ObservationIgnored private(set) lazy var config = ConfigModel(store: configStore, app: self)
    @ObservationIgnored private(set) lazy var updates = UpdatesModel(app: self)
    @ObservationIgnored private(set) lazy var inventory = InventoryModel(app: self)
    @ObservationIgnored private(set) lazy var scheduler = ScheduledRunsModel(app: self)
    @ObservationIgnored private(set) lazy var history = HistoryModel(app: self)

    init(launchOptions: LaunchOptions = LaunchOptions(arguments: CommandLine.arguments)) {
        let defaults = UserDefaults.standard
        Self.migrateDaybreakPreferences(defaults)
        self.launchOptions = launchOptions
        telemetry = TelemetryClient(launchOptions: launchOptions)
        configStore = ConfigStore(url: launchOptions.configPath.map { URL(fileURLWithPath: $0) } ?? ConfigStore.defaultURL)
        let menuBar = defaults.object(forKey: DefaultsKey.menuBar) as? Bool ?? true
        let hideDock = menuBar && (defaults.object(forKey: DefaultsKey.hideDock) as? Bool ?? true)
        hideDockIcon = hideDock
        showMenuBar = menuBar
        stateDirectoryPath = defaults.string(forKey: DefaultsKey.stateDirectory) ?? ""
        var stored = defaults.string(forKey: DefaultsKey.selection).flatMap(SidebarSection.init(launchName:))
        if hasPackageManagers, launchOptions.snapshotDirectory == nil, !defaults.bool(forKey: DefaultsKey.migratedUniversalDefault) {
            if stored == .updates || stored == nil {
                stored = .all
                defaults.set(SidebarSection.all.rawValue, forKey: DefaultsKey.selection)
            }
            defaults.set(true, forKey: DefaultsKey.migratedUniversalDefault)
        }
        selection = launchOptions.pane.flatMap(SidebarSection.init(launchName:)) ?? stored ?? (hasPackageManagers ? .all : .updates)
        // Without Homebrew in its usual place, Packages and All Updates come back once the full check finds a manager.
        requestedSelection = selection
        if (selection == .packages || selection == .all) && !hasPackageManagers { selection = .updates }
        if launchOptions.snapshotDirectory == nil {
            keepsWindowClosedAfterUpdate = SelfUpdateRelaunch.keepsWindowClosed(
                version: AppInfo(infoDictionary: Bundle.main.infoDictionary).shortVersion, defaults: defaults)
        }
    }

    private static func migrateDaybreakPreferences(_ defaults: UserDefaults) {
        let bundleID = InventoryApp.ownBundleID
        guard Bundle.main.bundleIdentifier == bundleID else { return }
        let marker = "migratedDaybreakPreferences"
        let current = defaults.persistentDomain(forName: bundleID) ?? [:]
        guard current[marker] == nil else { return }
        let legacy = defaults.persistentDomain(forName: "co.kwon.daybreak") ?? [:]
        let keys = [DefaultsKey.stateDirectory, DefaultsKey.menuBar, DefaultsKey.hideDock,
                    DefaultsKey.selection, DefaultsKey.setupCompleted]
        for key in keys where current[key] == nil {
            if let value = legacy[key] { defaults.set(value, forKey: key) }
        }
        defaults.set(true, forKey: marker)
    }

    var isEngineReady: Bool { engineState == .ready }

    /// Loads local configuration, inventory and history through the native engine.
    /// Never runs while a run is in flight (it would swap the client underneath it).
    func bootstrap() async {
        guard !scheduler.isBusy, !updates.isBusy, !selfUpdate.isInstalling else { return }
        engineState = .loading
        await refreshPackageManagerAvailability()
        client = nil
        config.reload()

        let newClient = EngineClient(configURL: configStore.url, stateDirectory: stateDirectory)
        client = newClient
        configFingerprint = await newClient.updateConfigFingerprint()
        updates.requestCheck()
        showingSetup = shouldOfferSetup
        engineState = .ready
        async let inventoryLoad: Void = inventory.refresh()
        async let historyLoad: Void = history.refresh()
        _ = await (inventoryLoad, historyLoad)
    }

    /// ⌘R: refreshes whatever the selected pane shows.
    func refreshCurrentPane() async {
        guard canRefreshCurrentPane else { return }
        switch selection ?? defaultUpdatesSection {
        case .all, .updates, .packages: await updates.check()
        case .history: await history.refresh()
        case .whitelist:
            config.reload()
            await inventory.refresh()
        }
    }

    func refreshPackageManagerAvailability() async {
        hasPackageManagers = await EngineClient.packageManagersAvailable()
        if hasPackageManagers, let requestedSelection, selection == .updates,
           requestedSelection == .packages || requestedSelection == .all {
            selection = requestedSelection
        }
        requestedSelection = nil
        if (selection == .packages || selection == .all) && !hasPackageManagers { selection = .updates }
    }

    func revealStateDirectoryInFinder() {
        let directory = stateDirectory
        let target = FileManager.default.fileExists(atPath: directory.path) ? directory : directory.deletingLastPathComponent()
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    func revealConfigInFinder() {
        if configStore.exists {
            NSWorkspace.shared.activateFileViewerSelecting([configStore.url])
        } else {
            let directory = configStore.url.deletingLastPathComponent()
            if FileManager.default.fileExists(atPath: directory.path) {
                NSWorkspace.shared.activateFileViewerSelecting([directory])
            } else {
                NSWorkspace.shared.activateFileViewerSelecting([FileManager.default.homeDirectoryForCurrentUser])
            }
        }
    }

    /// True while an `--apply` run is in flight; quitting the app is refused meanwhile.
    var isApplying: Bool {
        scheduler.isBusy || updates.installingID != nil || updates.isFinalizingInstall || updates.isEnablingStoreUpdates
    }
}

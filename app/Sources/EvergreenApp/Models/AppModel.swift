import AppKit
import EvergreenKit
import Foundation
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
        case .updates: "Apps"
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
            // Snapshot/QA runs must not overwrite the user's remembered pane.
            if selection != oldValue, launchOptions.snapshotDirectory == nil {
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

    @ObservationIgnored private var hasStarted = false
    @ObservationIgnored private var scheduleTask: Task<Void, Never>?

    var hasCompletedSetup: Bool { UserDefaults.standard.bool(forKey: DefaultsKey.setupCompleted) }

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
    }

    func startIfNeeded() async {
        guard !hasStarted else { return }
        hasStarted = true
        await bootstrap()
        if launchOptions.snapshotDirectory == nil {
            appUpdater = AppUpdater()
            updates.checkOnLaunch()
            scheduleTask = Task { [weak self] in
                while !Task.isCancelled, self != nil {
                    await self?.scheduler.runScheduledIfDue()
                    try? await Task.sleep(for: .seconds(30))
                }
            }
        }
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
    var pendingCombinedBatch = false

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
    let loginItem = LoginItemModel()
    let backgroundUpdates = LoginItemModel(agentPlist: AppInfo.scheduleAgentPlist)
    private(set) var appUpdater: AppUpdater?
    var canCheckForEvergreenUpdates: Bool { appUpdater?.canCheck == true && !isApplying }

    var evergreenUpdateAvailabilityMessage: String? {
        if !AppUpdater.hasFeed {
            return AppInfo.isDevelopmentBuild
                ? "Evergreen Dev builds don’t receive in-app updates."
                : "This build has no update feed for Evergreen."
        }
        if isApplying { return "Check again after the current update run finishes." }
        return nil
    }

    func checkForEvergreenUpdates() {
        guard canCheckForEvergreenUpdates else { return }
        appUpdater?.check()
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
        guard !scheduler.isBusy, !updates.isBusy else { return }
        engineState = .loading
        await refreshPackageManagerAvailability()
        client = nil
        config.reload()

        client = EngineClient(configURL: configStore.url, stateDirectory: stateDirectory)
        engineState = .ready
        async let inventoryLoad: Void = inventory.refresh()
        async let historyLoad: Void = history.refresh()
        _ = await (inventoryLoad, historyLoad)
    }

    /// ⌘R: refreshes whatever the selected pane shows.
    func refreshCurrentPane() async {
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
    var isApplying: Bool { scheduler.isBusy || updates.installingID != nil }
}

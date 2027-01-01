import CryptoKit
import Darwin
import Foundation

/// Live progress reported while an interactive update is running.
public struct InstallProgress: Sendable, Equatable {
    public enum Phase: String, Sendable, Equatable {
        case preparing, downloading, verifying, installing, reopening

        public var title: String {
            switch self {
            case .preparing: "Preparing…"
            case .downloading: "Downloading…"
            case .verifying: "Verifying…"
            case .installing: "Installing…"
            case .reopening: "Reopening…"
            }
        }
    }

    public let phase: Phase
    public let fractionCompleted: Double?
    public let bytesCompleted: Int64?
    public let totalBytes: Int64?

    public init(phase: Phase, fractionCompleted: Double? = nil, bytesCompleted: Int64? = nil, totalBytes: Int64? = nil) {
        self.phase = phase
        self.fractionCompleted = fractionCompleted
        self.bytesCompleted = bytesCompleted
        self.totalBytes = totalBytes
    }

    public var summary: String {
        if phase == .downloading, let fractionCompleted {
            let percent = Int((fractionCompleted * 100).rounded())
            if let bytesCompleted, let totalBytes {
                let done = ByteCountFormatter.string(fromByteCount: bytesCompleted, countStyle: .file)
                let total = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
                return "Downloading \(percent)% · \(done) / \(total)"
            }
            return "Downloading \(percent)%…"
        }
        return phase.title
    }
}

/// An app install that failed after its report was saved. `recommendsHistory` is true only when the
/// message already sends the person to History. Errors from before the report was saved stay untyped.
public struct UpdateInstallFailure: LocalizedError, Equatable, Sendable {
    public let message: String
    public let recommendsHistory: Bool
    let problem: UpdateProblems.Problem.Reason?
    public var errorDescription: String? { message }
}

public struct UpdateItem: Identifiable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable, Equatable {
        case readyToCheck, available, current, newerRelease, checkInApp, managedElsewhere, openUpdater, excluded, inconclusive, failed
    }

    public enum Action: Sendable, Equatable {
        case install, enableStoreUpdates, openApp, openSystemSettings, openStore, openRelease(URL), openLink(URL)

        public var title: String {
            switch self {
            case .install: "Update"
            case .enableStoreUpdates: "Update…"
            case .openApp: "Open App"
            case .openSystemSettings, .openStore, .openLink: "Open Updater"
            case .openRelease: "View Release"
            }
        }
    }

    public let name: String
    public let bundleID: String?
    public let path: String?
    /// The package behind this row: a global package, or the Homebrew cask that installed an app.
    public internal(set) var package: ManagedPackage? = nil
    var packageCanUpgrade = false
    /// Why a package is left to the person, kept apart from `detail` so a check can show it again.
    var packageNote = ""
    var management: UpdateManagement? = nil
    var updater: UpdateBackend.Kind? = nil
    var routeID: String?
    var sourceID: String?

    package func hasSameUpdateRoute(as other: Self) -> Bool {
        updater == other.updater && routeID == other.routeID && sourceID == other.sourceID
    }

    /// A receipt alone doesn't select the Store when the user configured a different updater.
    package var usesStoreInstaller: Bool {
        isMacAppStoreApp && updater == nil && (action == .install || action == .enableStoreUpdates)
    }

    public var id: String { path ?? package?.id ?? "macos" }
    public let installedVersion: String
    public internal(set) var installedBuild = ""
    public internal(set) var isRunning: Bool
    public let isMacAppStoreApp: Bool
    public internal(set) var repository: ReleaseRepository?
    public internal(set) var status: Status
    public internal(set) var action: Action?
    public internal(set) var detail = ""
    public internal(set) var offeredVersion = ""
    public internal(set) var sourceLabel = ""

    public func withRunningStatus(_ isRunning: Bool) -> Self {
        var item = self
        item.isRunning = isRunning
        return item
    }
}

struct UpdateCatalog: Sendable {
    private enum Route: Sendable {
        case backend(UpdateBackend)
        case system, store, app
        case releases([ReleaseSource])
        case managed(UpdateManagement)
        case microsoft(String)

        /// Preserve argument boundaries without putting command lines or feed URLs in the cache.
        var identity: String? {
            let fields: [[String]]
            switch self {
            case .backend(let backend):
                fields = [[backend.kind.rawValue, backend.executable, backend.identifier,
                           backend.sparkleFeed?.absoluteString ?? "", backend.bundleFeed ?? ""],
                          backend.checkArguments, backend.applyArguments]
            case .microsoft(let id): fields = [["microsoft", id]]
            case .releases(let sources): fields = [["releases"]] + sources.map(\.identityFields)
            case .store: fields = [["store"]]
            case .system, .app, .managed: return nil
            }
            return Self.digest(fields)
        }

        static func digest(_ fields: [[String]]) -> String? {
            guard let data = try? JSONEncoder().encode(fields) else { return nil }
            return SHA256.hash(data: data).description
        }
    }

    /// Bind a running-app preview to the same route as catalog actions without returning
    /// command arguments, feed URLs or package names to the caller.
    static func previewIdentity(for app: ManagedApp, backend: UpdateBackend, cask: String?) -> String? {
        guard let route = Route.backend(backend).identity else { return nil }
        return Route.digest([[app.bundleID, app.path, app.metadata.version, app.metadata.build, route], cask.map { [$0] } ?? []])
    }

    private let config: EngineConfiguration
    private let configURL: URL?
    private let platform: any CatalogPlatform
    private let releaseInstaller: ReleaseInstaller
    private let process: UpdaterProcess
    private let registry: BackendRegistry
    private var packageManagers: [any PackageManager] { PackageManagers.available(process: process, homebrew: registry.brew) }
    private let state: NativeState

    init(configURL: URL?, stateDirectory: URL, process: UpdaterProcess = .forGUI(), skip: [String] = [],
         platform: (any CatalogPlatform)? = nil) throws {
        self.process = process
        self.configURL = configURL
        config = try EngineConfiguration(url: configURL, skip: skip)
        registry = BackendRegistry(process: process, config: config, includeBundledSparkle: true)
        let mac = MacApplications(process: process, quitTimeout: config.quitTimeout)
        self.platform = platform ?? mac
        releaseInstaller = ReleaseInstaller(platform: mac, process: process)
        state = NativeState(directory: stateDirectory)
    }

    static let installedOSVersion: String = {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }()

    private static let microsoftUpdater = "/Library/Application Support/Microsoft/MAU2.0/Microsoft AutoUpdate.app/Contents/MacOS/msupdate"

    /// Only include registered paths, never infer ownership from a vendor-looking bundle identifier.
    private func microsoftApps() -> [String: String] {
        guard FileManager.default.isExecutableFile(atPath: Self.microsoftUpdater),
              let result = try? process.checked([Self.microsoftUpdater, "--config", "--format", "plist"], 20),
              let start = result.range(of: "<?xml"), let end = result.range(of: "</plist>"),
              start.lowerBound < end.upperBound,
              let data = result[start.lowerBound..<end.upperBound].data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let apps = plist["RegisteredApplications"] as? [String: [String: Any]] else { return [:] }
        let applications: [(String, String)] = apps.compactMap { path, fields in
            guard let id = fields["Application ID"] as? String, id.wholeMatch(of: /[A-Za-z0-9]{3,16}/) != nil,
                  let resolved = canonicalPath(path) else { return nil }
            return (resolved, id)
        }
        let byUpdaterID = Dictionary(grouping: applications, by: { $0.1 })
        return Dictionary(byUpdaterID.values.compactMap { $0.count == 1 ? $0.first : nil },
                          uniquingKeysWith: { first, _ in first })
    }

    private var system: UpdateItem {
        UpdateItem(name: "macOS", bundleID: nil, path: nil, installedVersion: Self.installedOSVersion, isRunning: true,
                   isMacAppStoreApp: false, repository: nil, status: .readyToCheck, action: .openSystemSettings,
                   sourceLabel: "macOS Software Update")
    }

    private static func sourceLabel(for kind: UpdateBackend.Kind) -> String {
        switch kind {
        case .sparkle: "Sparkle Appcast"
        case .homebrew: "Homebrew Cask"
        case .appStore: "Mac App Store"
        case .docker: "Docker Desktop Updater"
        case .google: "Google Software Update"
        case .microsoft: "Microsoft AutoUpdate"
        case .command: "Custom Updater"
        case .release: "Direct Release"
        case .restart: "Built-in Updater"
        }
    }

    private func repository(for app: ManagedApp) -> ReleaseRepository? {
        config.repositories[app.bundleID]?.stringValue.flatMap(ReleaseRepository.init)
    }

    private struct AppRegistries: Sendable {
        let microsoft: [String: String]
        let google: [String: String]
    }

    private func discoveredRegistries() -> AppRegistries {
        AppRegistries(microsoft: microsoftApps(), google: registry.discoverGoogleApps())
    }

    private func route(for app: ManagedApp, registries: AppRegistries) throws -> Route {
        let spec = config.apps[app.bundleID] ?? [:]
        if let kind = spec["backend"]?.stringValue, !kind.isEmpty {
            if kind == "restart-only" {
                return repository(for: app).map { .releases([.github($0, explicit: true)]) } ?? .app
            }
            if kind == "app-store" { return .store }
            if kind == "docker", spec["allow_workload_interruption"]?.boolValue != true { return .app }
            return try scopedBackend(for: app, googleApps: registries.google)
        }
        if app.metadata.hints.contains("app-store") { return .store }
        if let appID = registries.microsoft[app.path] { return .microsoft(appID) }
        if let repository = repository(for: app) { return .releases([.github(repository, explicit: true)]) }
        let route = try scopedBackend(for: app, googleApps: registries.google)
        guard case .app = route else { return route }
        let sources = ReleaseResolver.sources(for: app, repositories: config.repositories, electronFeeds: config.electronFeeds)
        if sources.count == 1, sources[0].isPublicCatalog, let management = UpdateManagement(app: app) {
            return .managed(management)
        }
        return sources.isEmpty ? .app : .releases(sources)
    }

    private func scopedBackend(for app: ManagedApp, googleApps: [String: String] = [:]) throws -> Route {
        var backend = try registry.backend(for: app, googleApps: googleApps)
        if backend.kind == .restart { return .app }
        if backend.kind == .homebrew {
            guard registry.casks.values.count(where: { $0 == backend.identifier }) == 1 else { return .app }
            backend.preventVendorQuit = true
        }
        return .backend(backend)
    }

    private func item(for app: ManagedApp, registries: AppRegistries) -> (UpdateItem, Route) {
        var item = UpdateItem(name: app.name, bundleID: app.bundleID, path: app.path,
                              installedVersion: app.metadata.version.isEmpty ? app.metadata.build : app.metadata.version,
                              installedBuild: app.metadata.build, isRunning: !app.processes.isEmpty,
                              isMacAppStoreApp: app.metadata.hints.contains("app-store"),
                              repository: repository(for: app),
                              status: .readyToCheck, action: nil)
        if let name = registry.cask(for: app.path), !item.isMacAppStoreApp {
            item.package = ManagedPackage(name: name, kind: .cask)
        }
        if config.whitelisted(app.bundleID) {
            item.status = .excluded
            item.detail = "Excluded by your whitelist."
            return (item, .app)
        }
        let route: Route
        do { route = try self.route(for: app, registries: registries) }
        catch {
            item.status = .failed
            item.detail = "This app’s configured updater couldn’t be used."
            item.action = .openApp
            return (item, .app)
        }
        switch route {
        case .managed(let management):
            management.describe(&item)
        case .app:
            item.status = .checkInApp
            item.action = .openApp
            item.sourceLabel = "Built-in App Updater"
        case .releases(let sources):
            item.updater = .release
            if let primary = sources.first {
                item.repository = primary.repository ?? item.repository
                item.action = primary.defaultAction
                item.sourceLabel = primary.sourceLabel()
            } else {
                item.status = .checkInApp
                item.action = .openApp
                item.sourceLabel = "Built-in App Updater"
            }
        case .store:
            item.action = .openStore
            item.sourceLabel = "Mac App Store"
        case .microsoft:
            item.updater = .microsoft
            item.sourceLabel = "Microsoft AutoUpdate"
        case .backend(let backend):
            item.updater = backend.kind
            item.sourceLabel = Self.sourceLabel(for: backend.kind)
            if backend.kind == .google {
                item.action = app.bundleID == "com.google.Chrome"
                    ? .openLink(URL(string: "chrome://settings/help")!)
                    : .openApp
            }
        case .system:
            item.sourceLabel = "macOS Software Update"
        }
        if let registration = registry.registrationID(for: app.path), let action = route.identity {
            item.routeID = Route.digest([[action, registration]])
        } else {
            item.routeID = route.identity
        }
        return (item, route)
    }

    func inventory(problems: UpdateProblems? = nil) throws -> UpdateInventory {
        let registries = discoveredRegistries()
        let apps = try platform.installedApps().map { item(for: $0, registries: registries).0 }
        let matched = Set(apps.compactMap(\.package))
        let listing = PackageManagers.listing(packageManagers, problems: problems)
        let packages = listing.packages.values.filter { !matched.contains($0.package) }
        return UpdateInventory(items: [system] + apps + Self.sorted(packages).map(packageItem),
                               unavailableManagers: listing.unavailable)
    }

    private static func sorted(_ packages: some Collection<InstalledPackage>) -> [InstalledPackage] {
        let order = Dictionary(uniqueKeysWithValues: PackageManagerID.allCases.enumerated().map { ($1, $0) })
        return packages.sorted {
            ($0.package.name.lowercased(), order[$0.package.manager] ?? 0, $0.package.kind.rawValue)
                < ($1.package.name.lowercased(), order[$1.package.manager] ?? 0, $1.package.kind.rawValue)
        }
    }

    func scheduledCheckItems(scope: ScheduleScope, problems: UpdateProblems? = nil) throws -> [UpdateItem] {
        let registries = discoveredRegistries()
        let installed = try platform.installedApps()
        let apps = installed.map { app in (app, item(for: app, registries: registries)) }
        var rows = apps.compactMap { app, entry -> UpdateItem? in
            let (row, route) = entry
            if row.package != nil, scope != .apps, case .backend(let backend) = route, backend.kind == .homebrew {
                return row
            }
            guard scope != .brew, row.package == nil, !row.isMacAppStoreApp else { return nil }
            switch route {
            case .releases: return row
            case .backend(let backend) where !app.processes.isEmpty || backend.kind == .sparkle:
                return row
            default: return nil
            }
        }
        if scope != .apps {
            let matched = Set(apps.compactMap { $0.1.0.package })
            rows += Self.sorted(PackageManagers.installed(packageManagers, problems: problems).values.filter { !matched.contains($0.package) })
                .map(packageItem)
        }
        return rows
    }

    /// A fresh check can withdraw an offer, but a new version needs its own approval.
    static func recheck(_ app: ManagedApp, using backend: UpdateBackend, reviewedVersion: String) throws -> UpdateCheck {
        if backend.kind == .homebrew {
            return try BrewPackages(executable: backend.executable, process: backend.process)
                .recheckCask(backend.identifier, reviewedVersion: reviewedVersion)
        }
        let check = try backend.check(app, interactiveCatalog: true)
        if (backend.kind == .command || backend.kind == .google), check.state == .available, check.target != reviewedVersion {
            throw EngineFailure("This update changed. Check for updates again.")
        }
        return check
    }

    func install(_ target: UpdateItem, progress: (@Sendable (InstallProgress) -> Void)? = nil) async throws -> UpdateItem {
        try Task.checkCancellation()
        guard geteuid() != 0, target.action == .install else {
            throw EngineFailure("This update needs to be opened in its updater.")
        }
        progress?(InstallProgress(phase: .preparing))
        if target.path == nil, let package = target.package {
            return try await state.withAsyncLock {
                progress?(InstallProgress(phase: .installing))
                return try await installPackage(package, target: target)
            }
        }
        guard let path = target.path else { throw EngineFailure("This update needs to be opened in its updater.") }
        return try await state.withAsyncLock {
            let registries = discoveredRegistries()
            guard let discovered = try platform.installedApps().first(where: { $0.path == path && $0.bundleID == target.bundleID }),
                  !discovered.isProtected, !config.whitelisted(discovered.bundleID), target.isRunning == !discovered.processes.isEmpty,
                  discovered.metadata.build == target.installedBuild,
                  discovered.metadata.hints.contains("app-store") == target.isMacAppStoreApp,
                  (discovered.metadata.version.isEmpty ? discovered.metadata.build : discovered.metadata.version) == target.installedVersion
            else { throw EngineFailure("This app changed. Check for updates again.") }
            let app = try fingerprinted(discovered)
            let (live, route) = item(for: app, registries: registries)
            guard live.package == target.package, live.updater == target.updater,
                  live.routeID != nil, live.routeID == target.routeID else {
                throw EngineFailure("This app’s update action changed. Check again.")
            }
            try Task.checkCancellation()
            try registry.confirmConfiguration(for: app, at: configURL)
            if case .store = route { return try await installStoreApp(app, target: target, progress: progress) }
            let backend: UpdateBackend
            let check: UpdateCheck
            var stagedRelease: StagedRelease?
            defer { stagedRelease?.cleanUp() }
            switch route {
            case .releases(let sources):
                guard target.status == .newerRelease || target.status == .available else {
                    throw EngineFailure("This app’s update action changed. Check again.")
                }
                var manual = live
                manual.status = target.status
                manual.offeredVersion = target.offeredVersion
                let resolved = try await ReleaseResolver.resolve(
                    sources: sources,
                    for: app,
                    installedVersion: target.installedVersion
                ) { await HomebrewCatalog.fetch() }
                guard let resolved else { throw EngineFailure("Couldn’t confirm the release. Check for updates again.") }
                manual.repository = resolved.source.repository ?? manual.repository
                manual.action = resolved.manualAction
                manual.detail = resolved.manualDetail
                manual.sourceLabel = resolved.source.sourceLabel(for: resolved.release)
                guard manual.repository == target.repository, target.sourceID != nil,
                      target.sourceID == Route.digest([resolved.source.identityFields]),
                      resolved.release.version == target.offeredVersion,
                      resolved.release.compare(to: target.installedVersion) == .orderedDescending else {
                    throw EngineFailure("This update changed. Check for updates again.")
                }
                do {
                    guard let staged = try await prepareRelease(resolved.release, for: app, progress: progress) else { return manual }
                    stagedRelease = staged
                } catch is UpdateRequiresApp {
                    manual.detail = "Evergreen couldn’t verify this update. " + manual.detail
                    return manual
                }
                backend = UpdateBackend(kind: .release, process: process, stagedRelease: stagedRelease)
                check = try backend.check(app)
            case .backend(var adapter) where adapter.kind != .restart && adapter.kind != .appStore:
                adapter.interactiveInstallation = true
                backend = adapter
                check = try Self.recheck(app, using: adapter, reviewedVersion: target.offeredVersion)
            case .microsoft(let id):
                backend = UpdateBackend(kind: .microsoft, process: process, executable: Self.microsoftUpdater, identifier: id)
                guard let updates = microsoftUpdates() else {
                    throw EngineFailure("Couldn’t confirm an update. Open the app to check.")
                }
                if let version = updates[id], version != target.offeredVersion {
                    throw EngineFailure("This update changed. Check for updates again.")
                }
                check = UpdateCheck(state: updates[id] == nil ? .current : .available)
            default:
                throw EngineFailure("This app’s update action changed. Check again.")
            }

            try Task.checkCancellation()
            var result = target
            // Even a withdrawn offer describes only the copy and route that were checked.
            if check.requiresUserAction || check.state == .current {
                try confirmReviewedCopy(app, using: backend)
            }
            if check.requiresUserAction {
                result.status = .available
                result.action = .openApp
                result.detail = check.detail
                return result
            }
            if check.state == .current {
                result.status = .current
                result.action = nil
                result.detail = ""
                result.offeredVersion = ""
                return result
            }
            guard check.state == .available else { throw EngineFailure("Couldn’t confirm an update.") }
            progress?(InstallProgress(phase: .installing))
            let date = Date()
            let outcome = try applyConfirmed(app, using: backend, check: check, reviewedVersion: target.offeredVersion)
            if let failure = outcome.reviewFailure { throw failure }
            if outcome.status == .skipped { throw EngineFailure("This app changed. Check for updates again.") }
            if outcome.wasCancelled && Task.isCancelled && outcome.phase == .preparing {
                throw CancellationError()
            }
            try state.save(NativeState.json([
                "started_at": ISO8601DateFormatter().string(from: date), "apply": true,
                "timezone": config.timeZoneID, "results": [outcome.row],
            ]), at: date)
            if outcome.wasCancelled { throw CancellationError() }
            if outcome.needsApp {
                result.action = .openApp
                result.detail = UpdateRequiresApp().localizedDescription
                return result
            }
            switch outcome.status {
            case .updated, .updatedAndRelaunched, .unchanged, .checkedAndRelaunched, .current:
                result = UpdateItem(name: target.name, bundleID: target.bundleID, path: target.path,
                                    package: target.package, routeID: target.routeID,
                                    installedVersion: outcome.after.isEmpty ? target.installedVersion : outcome.after,
                                    installedBuild: outcome.afterBuild, isRunning: target.isRunning,
                                    isMacAppStoreApp: target.isMacAppStoreApp,
                                    repository: target.repository,
                                    status: .current, action: nil, sourceLabel: target.sourceLabel)
                if outcome.status == .unchanged || (outcome.status == .checkedAndRelaunched && outcome.updateOutcome != "no_update") {
                    result.status = .inconclusive
                    result.updater = target.updater
                    result.detail = "The updater finished. The installed version is unchanged."
                } else if outcome.status == .updated || outcome.status == .updatedAndRelaunched {
                    result.detail = "Update installed."
                }
                return result
            default:
                // The report is already saved here, so History has this attempt.
                throw Self.installFailure(for: outcome)
            }
        }
    }

    private func fingerprinted(_ app: ManagedApp) throws -> ManagedApp {
        let metadata = try BundleMetadata.read(app.path, observed: app.processes.map(\.executable))
        guard !metadata.fingerprint.isEmpty, metadata.version == app.metadata.version, metadata.build == app.metadata.build else {
            throw EngineFailure("Evergreen couldn’t verify this installed copy. Open the app to check.")
        }
        return ManagedApp(bundleID: app.bundleID, name: app.name, path: app.path,
                          processes: app.processes, metadata: metadata, stale: false)
    }

    private func prepareRelease(_ release: PublishedRelease, for app: ManagedApp,
                                progress: (@Sendable (InstallProgress) -> Void)? = nil) async throws -> StagedRelease? {
        guard release.compare(to: app.metadata.version) == .orderedDescending,
              let artifact = release.artifact, let team = releaseInstaller.publisher(of: app) else { return nil }
        return try await releaseInstaller.prepare(artifact, for: app, release: release, team: team, progress: progress)
    }

    private func applyConfirmed(_ app: ManagedApp, using backend: UpdateBackend, check: UpdateCheck,
                                reviewedVersion: String) throws -> AppOutcome {
        try Task.checkCancellation()
        if app.processes.isEmpty { return try installClosed(app, using: backend, check: check) }
        return UpdateCoordinator(platform: platform, config: config, backend: { _ in backend })
            .handle(app, apply: true, revalidateSelection: true, confirmedUpdate: check, validateBeforeQuit: { backend in
                try confirmReviewedCopy(app, using: backend)
            }) { backend in
                // A save prompt may have kept the app open, or quitting may have activated an update.
                try registry.confirmConfiguration(for: app, at: configURL)
                guard try platform.current(app).isEmpty else { throw EngineFailure("This app opened. Check for updates again.") }
                switch backend.kind {
                case .command, .homebrew:
                    guard try Self.recheck(app, using: backend, reviewedVersion: reviewedVersion).state == .available else {
                        throw EngineFailure("This update is no longer available. Check again.")
                    }
                case .microsoft:
                    guard microsoftApps()[app.path] == backend.identifier,
                          microsoftUpdates()?[backend.identifier] == reviewedVersion else {
                        throw EngineFailure("This update changed. Check for updates again.")
                    }
                default: break
                }
                try confirmReviewedCopy(app, using: backend)
            }
    }

    /// Run after slow provider checks. Cask ownership is separate from the selected updater:
    /// for example, an app installed by a cask can have a custom command configured.
    private func confirmReviewedCopy(_ app: ManagedApp, using backend: UpdateBackend? = nil) throws {
        try registry.confirmCaskOwnership(of: app.path, using: backend)
        try registry.confirmBundleRoute(for: app, using: backend)
        try registry.confirmConfiguration(for: app, at: configURL)
        try Task.checkCancellation()
    }

    /// The scheduler holds the run lock. Running Sparkle apps are handled by
    /// UpdateCoordinator with the original process identities from inventory.
    func scheduledReleases(_ installed: [ManagedApp], only: Set<String>, problems: UpdateProblems? = nil,
                           fetchCatalog: @Sendable () async -> HomebrewCatalog? = HomebrewCatalog.fetch) async throws -> [AppOutcome] {
        let eligible = installed.filter { app in
            (only.isEmpty || only.contains(app.bundleID)) && !app.isProtected && !config.whitelisted(app.bundleID) &&
                registry.cask(for: app.path) == nil && !app.metadata.hints.contains("app-store") &&
                canonicalPath(app.path) == app.path
        }
        guard !eligible.isEmpty else { return [] }
        let registries = discoveredRegistries()
        let candidates: [(app: ManagedApp, route: Route)] = eligible.compactMap { app in
            guard let route = try? route(for: app, registries: registries) else {
                if app.processes.isEmpty { problems?.scheduled(AppOutcome(app: app, status: .failed)) }
                return nil
            }
            switch route {
            case .releases: return (app, route)
            case .backend(let backend) where backend.kind == .sparkle && app.processes.isEmpty: return (app, route)
            default: return nil
            }
        }
        let publicCatalog: HomebrewCatalog?
        if candidates.contains(where: {
            guard case .releases(let sources) = $0.route else { return false }
            return sources.contains(where: \.isPublicCatalog)
        }) {
            publicCatalog = await fetchCatalog()
        } else {
            publicCatalog = nil
        }
        var outcomes: [AppOutcome] = []
        for (app, route) in candidates {
            try Task.checkCancellation()
            // Keep diagnostics out of the persisted run report.
            var failure = AppOutcome(app: app, status: .failed)
            failure.diagnosticBackend = .release
            do {
                if case .backend(let backend) = route {
                    failure.diagnosticBackend = backend.kind
                    let check = try backend.check(app, interactiveCatalog: true)
                    guard check.state == .available else { continue }
                    guard !check.requiresUserAction else { throw UpdateRequiresApp() }
                    try Task.checkCancellation()
                    outcomes.append(try installClosed(fingerprinted(app), using: backend, check: check))
                    continue
                }
                guard case .releases(let sources) = route else { continue }
                let installedVersion = app.metadata.version.isEmpty ? app.metadata.build : app.metadata.version
                let resolved = try await ReleaseResolver.resolve(
                    sources: sources,
                    for: app,
                    installedVersion: installedVersion
                ) { publicCatalog }
                guard let release = resolved?.release, let comparison = release.compare(to: installedVersion) else {
                    failure.status = .unsupported
                    if app.processes.isEmpty { problems?.scheduled(failure) }
                    continue
                }
                guard comparison == .orderedDescending else {
                    // Keep a successful check out of the unsupported fallback. Leave
                    // explicit restart-only requests to the running-app coordinator.
                    if !app.processes.isEmpty, !config.restartUnmanaged {
                        var current = AppOutcome(app: app, status: .current, detail: "No newer release was found.")
                        current.backend = UpdateBackend.Kind.release.rawValue
                        outcomes.append(current)
                    }
                    continue
                }
                let current = try fingerprinted(app)
                guard let staged = try await prepareRelease(release, for: current) else {
                    throw UpdateRequiresApp()
                }
                defer { staged.cleanUp() }
                let backend = UpdateBackend(kind: .release, process: process, stagedRelease: staged)
                outcomes.append(try applyConfirmed(current, using: backend, check: backend.check(current),
                                                   reviewedVersion: release.version))
            } catch is CancellationError {
                throw CancellationError()
            } catch is UpdateRequiresApp {
                failure.status = .unsupported
                failure.needsApp = true
                failure.detail = "A newer release needs to be installed manually."
                outcomes.append(failure)
            } catch {
                failure.detail = error.localizedDescription
                outcomes.append(failure)
            }
        }
        return outcomes
    }

    private func packageItem(_ installed: InstalledPackage) -> UpdateItem {
        let package = installed.package
        let registration = package.kind == .cask ? registry.standaloneID(for: installed) : nil
        let eligible = installed.canUpgrade && (package.kind != .cask || registration != nil)
        return UpdateItem(name: package.name, bundleID: nil, path: nil, package: package,
                          packageCanUpgrade: eligible, packageNote: installed.note, routeID: registration,
                          installedVersion: installed.version, isRunning: false, isMacAppStoreApp: false,
                          repository: nil, status: installed.pinned ? .excluded : .readyToCheck, action: nil,
                          detail: installed.pinned ? package.manager.pinnedDetail : installed.note,
                          sourceLabel: package.sourceLabel)
    }

    private func packageManager(_ id: PackageManagerID) -> (any PackageManager)? {
        packageManagers.first { $0.id == id }
    }

    private static func isInstallable(_ offer: PackageOffer, canUpgrade: Bool) -> Bool {
        canUpgrade && offer.installable && !["HEAD", "latest"].contains(offer.version)
    }

    private func packageResult(_ target: UpdateItem, offers: [String: PackageOffer]?,
                               canUpgrade: Bool) -> UpdateItem {
        var item = target
        guard let package = item.package, let offers else {
            item.status = .failed
            item.action = nil
            item.detail = "Couldn’t check \(item.package?.manager.title ?? "this package manager"). Try again."
            return item
        }
        if let offer = offers[package.offerID] {
            let canInstall = Self.isInstallable(offer, canUpgrade: canUpgrade)
            item.status = offer.pinned ? .excluded : .available
            item.offeredVersion = offer.version
            item.action = !offer.pinned && canInstall ? .install : nil
            item.detail = offer.pinned ? package.manager.pinnedDetail
                : canInstall ? "" : (target.packageNote.isEmpty ? "Update this package in Terminal." : target.packageNote)
        } else {
            item.status = .current
            item.action = nil
            item.offeredVersion = ""
            item.detail = target.packageNote
        }
        return item
    }

    private func recheckedOffer(_ package: ManagedPackage, version: String, manager: any PackageManager) async throws -> PackageOffer? {
        if package.kind == .cask, let brew = manager as? BrewPackages {
            return try brew.recheckedOffer(for: package.name, reviewedVersion: version)
        }
        return try await manager.outdated()[package.offerID]
    }

    private func installPackage(_ package: ManagedPackage, target: UpdateItem) async throws -> UpdateItem {
        guard let manager = packageManager(package.manager), let before = try manager.installed()[package] else {
            throw EngineFailure("This package is no longer installed. Check for updates again.")
        }
        if before.pinned { return packageItem(before) }
        let offer = try await recheckedOffer(package, version: target.offeredVersion, manager: manager)
        if package.kind == .cask { try registry.confirmStandalone(before, registrationID: target.routeID) }
        try Task.checkCancellation()
        guard let offer else {
            return packageResult(packageItem(before), offers: [:], canUpgrade: false)
        }
        guard Self.isInstallable(offer, canUpgrade: before.canUpgrade), !offer.pinned,
              before.version == target.installedVersion, offer.version == target.offeredVersion else {
            throw EngineFailure("This package changed. Check for updates again.")
        }
        try Task.checkCancellation()
        let date = Date()
        let (outcome, after) = upgradePackage(before, offer: offer, manager: manager)
        try state.save(NativeState.json([
            "started_at": ISO8601DateFormatter().string(from: date), "apply": true,
            "timezone": config.timeZoneID, "results": [outcome.row],
        ]), at: date)
        guard let after else {
            let message = outcome.status == .uncertain
                ? "The \(manager.id.title) update timed out. Check its status before retrying."
                : "Couldn’t complete the \(manager.id.title) update. See History for details."
            throw EngineFailure(message, problem: outcome.problem)
        }
        var result = packageItem(after)
        result.status = .current
        result.detail = "Update installed."
        return result
    }

    private func upgradePackage(_ before: InstalledPackage, offer: PackageOffer, manager: any PackageManager)
        -> (AppOutcome, InstalledPackage?) {
        var outcome = AppOutcome(package: before.package, before: before.version)
        do {
            guard ManagedPackage.isValidVersion(offer.version) else {
                throw EngineFailure("The offered version can’t be installed.")
            }
            outcome.phase = .installing
            try manager.upgrade(before.package, to: offer.version)
            outcome.phase = .verifying
            guard let after = try manager.installed()[before.package], after.versions != before.versions,
                  manager.verifies(after, reached: offer.version) else {
                throw EngineFailure("The installed package did not match the offered version.")
            }
            outcome.status = .updated
            outcome.after = after.version
            outcome.verification = "\(manager.id.title) reports the offered version installed."
            return (outcome, after)
        } catch {
            outcome.status = error is UpdaterTimeout ? .uncertain : .failed
            outcome.detail = error.localizedDescription
            return (outcome, nil)
        }
    }

    /// Called under the same run lock as the scheduled app updates. Package managers run one after another.
    func scheduledPackages(apply: Bool, only: Set<String>) async throws -> [AppOutcome] {
        let managers = packageManagers
        guard !managers.isEmpty else {
            return [AppOutcome(package: nil, status: .failed, detail: "No package manager is available.")]
        }
        var results: [AppOutcome] = []
        for manager in managers {
            try Task.checkCancellation()
            // `only` names apps. Homebrew casks can match one; other packages never do.
            if !only.isEmpty && manager.id != .homebrew { continue }
            do {
                let installed = try manager.installed()
                guard !installed.isEmpty else { continue }
                let offers = try await apply ? manager.freshOffers() : manager.outdated()
                results += try await scheduledPackages(installed, offers: offers, manager: manager, apply: apply, only: only)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                results.append(AppOutcome(package: nil, manager: manager.id, status: .failed, detail: error.localizedDescription))
            }
            if results.last?.status == .uncertain { break }
        }
        return results
    }

    private func scheduledPackages(_ installed: [ManagedPackage: InstalledPackage], offers: [String: PackageOffer],
                                   manager: any PackageManager, apply: Bool, only: Set<String>) async throws -> [AppOutcome] {
        let apps = manager.id != .homebrew || registry.casks.isEmpty ? [] : try platform.installedApps()
        let byCask = Dictionary(grouping: apps.compactMap { app in
            registry.cask(for: app.path).map { (name: $0, app: app) }
        }, by: \.name)
        var results: [AppOutcome] = []
        for before in installed.values.sorted(by: { $0.package.id < $1.package.id }) {
            let package = before.package
            guard let offer = offers[package.offerID] else { continue }
            let caskApps = package.kind == .cask ? byCask[package.name] ?? [] : []
            if !only.isEmpty && !caskApps.contains(where: { only.contains($0.app.bundleID) }) { continue }
            let outcome: AppOutcome
            if before.pinned || offer.pinned {
                outcome = AppOutcome(package: package, before: before.version, status: .excluded, detail: manager.id.pinnedDetail)
            } else if caskApps.count == 1, let app = caskApps.first?.app {
                outcome = try scheduledCask(app, package: package, offer: offer, apply: apply)
            } else {
                outcome = try await scheduledPackage(before, offer: offer, manager: manager, apply: apply)
            }
            results.append(outcome)
            if outcome.status == .uncertain { break }
        }
        return results
    }

    private func scheduledPackage(_ before: InstalledPackage, offer: PackageOffer,
                                  manager: any PackageManager, apply: Bool) async throws -> AppOutcome {
        let package = before.package
        guard Self.isInstallable(offer, canUpgrade: before.canUpgrade) else {
            return AppOutcome(package: package, before: before.version, status: .unsupported, detail: "Open Terminal to update this package.")
        }
        guard apply else {
            return AppOutcome(package: package, before: before.version, detail: "Update to \(offer.version).")
        }
        do {
            try Task.checkCancellation()
            guard let current = try manager.installed()[package], current.canUpgrade, !current.pinned else {
                return AppOutcome(package: package, before: before.version, status: .skipped, detail: "The update is no longer eligible.")
            }
            // Homebrew answers in one quick call, so its offer is confirmed again right before the upgrade.
            let currentOffer = manager.id == .homebrew
                ? try await recheckedOffer(package, version: offer.version, manager: manager) : offer
            if package.kind == .cask { try registry.confirmStandalone(current, registrationID: registry.standaloneID(for: before)) }
            try Task.checkCancellation()
            guard let currentOffer, !currentOffer.pinned else {
                return AppOutcome(package: package, before: before.version, status: .skipped, detail: "The update is no longer eligible.")
            }
            guard current.version == before.version, currentOffer.version == offer.version else {
                return AppOutcome(package: package, before: before.version, status: .skipped, detail: "The offered or installed version changed.")
            }
            try Task.checkCancellation()
            return upgradePackage(current, offer: currentOffer, manager: manager).0
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return AppOutcome(package: package, before: before.version, status: .failed, detail: error.localizedDescription)
        }
    }

    private func scheduledCask(_ app: ManagedApp, package: ManagedPackage, offer: PackageOffer, apply: Bool) throws -> AppOutcome {
        if config.whitelisted(app.bundleID) {
            return AppOutcome(app: app, status: .excluded, detail: "Whitelisted by configuration.")
        }
        do {
            guard case .backend(var backend) = try scopedBackend(for: app), backend.kind == .homebrew,
                  backend.identifier == package.name else {
                var result = AppOutcome(app: app, status: .unsupported, detail: "This cask needs to be updated manually.")
                result.needsApp = true
                result.diagnosticBackend = .homebrew
                return result
            }
            guard apply else { return AppOutcome(app: app, detail: "Install the available update.") }
            backend.interactiveInstallation = true
            let updater = backend
            let current = try fingerprinted(app)
            let check = try Self.recheck(app, using: updater, reviewedVersion: offer.version)
            try Task.checkCancellation()
            guard check.state == .available else {
                try confirmReviewedCopy(current, using: updater)
                return AppOutcome(app: app, status: .current)
            }
            return try applyConfirmed(current, using: updater, check: check, reviewedVersion: offer.version)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            var result = AppOutcome(app: app, status: .failed, detail: error.localizedDescription)
            result.diagnosticBackend = .homebrew
            return result
        }
    }

    static func installFailure(for outcome: AppOutcome) -> UpdateInstallFailure {
        UpdateInstallFailure(message: installFailureMessage(for: outcome),
                             recommendsHistory: outcome.status != .deferred && outcome.status != .uncertain,
                             problem: outcome.problem)
    }

    static func installFailureMessage(for outcome: AppOutcome) -> String {
        if outcome.status == .deferred, !outcome.verification.isEmpty { return outcome.detail }
        if outcome.status == .deferred { return "The app couldn’t close. Save your work and try again." }
        if outcome.status == .uncertain { return "The update took too long. Check the app before trying again." }
        switch outcome.phase {
        case .preparing: return "Evergreen couldn’t prepare this app for the update. See History for details."
        case .installing: return "The update couldn’t finish installing. See History for details."
        case .verifying: return "Evergreen couldn’t verify the installed copy. See History for details."
        case .reopening: return "Evergreen couldn’t verify the app reopened after the update. See History for details."
        }
    }

    private func installStoreApp(_ app: ManagedApp, target: UpdateItem,
                                 progress: (@Sendable (InstallProgress) -> Void)? = nil) async throws -> UpdateItem {
        guard config.directAppStoreUpdates, target.status == .available, canInstallStoreApp(app) else {
            throw EngineFailure("Direct updates are unavailable for this copy. Open the App Store to update it.")
        }
        let id = try await confirmStoreOffer(app, target: target)
        let date = Date()
        var outcome = AppOutcome(app: app)
        outcome.backend = "app-store"
        let signer = try platform.signer(app)
        try confirmReviewedCopy(app)
        let running = try platform.current(app)
        guard app.processes.isEmpty ? running.isEmpty : app.stillMatches(running) else {
            throw EngineFailure("The app’s running state changed. Check for updates again.")
        }
        let wasRunning = !running.isEmpty
        try Task.checkCancellation()
        guard try !wasRunning || platform.quit(app) else {
            throw EngineFailure("The app couldn’t close. Save your work and try again.")
        }
        var installerError: (any Error)?
        var requestedInstall = false
        do {
            try Task.checkCancellation()
            if wasRunning {
                try platform.checkSignature(app, expectedTeam: signer)
                _ = try await confirmStoreOffer(app, target: target)
                try confirmReviewedCopy(app)
            }
            progress?(InstallProgress(phase: .installing))
            try registry.confirmConfiguration(for: app, at: configURL)
            guard try platform.current(app).isEmpty else { throw EngineFailure("This app opened. Check for updates again.") }
            try Task.checkCancellation()
            requestedInstall = true
            try await NativeStoreUpdate.install(id: id, reviewedVersion: target.offeredVersion, app: app, process: process)
            progress?(InstallProgress(phase: .verifying))
            try platform.checkSignature(app, expectedTeam: signer)
            let installed = try BundleMetadata.read(app.path, observed: [])
            let receipt = try StoreReceipt(verified: StoreBundleInstaller.readReceipt(app.path + "/Contents/_MASReceipt/receipt"))
            guard receipt.bundleID == app.bundleID, receipt.version == installed.version,
                  StoreBundleInstaller.isStoreSigned(app.path, bundleID: app.bundleID) else {
                throw EngineFailure("The updated App Store copy couldn’t be verified.")
            }
            guard StoreBundleInstaller.versionIncreases(oldVersion: app.metadata.version, oldBuild: app.metadata.build,
                                                        newVersion: installed.version, newBuild: installed.build) else {
                throw EngineFailure("The installed version hasn’t changed. Check the App Store before trying again.")
            }
            guard StoreBundleInstaller.matchesReview(installed.version, reviewedVersion: target.offeredVersion) else {
                throw EngineFailure("The App Store installed a different version. Check the app before reopening it.")
            }
            outcome.after = installed.version
            outcome.afterBuild = installed.build
            outcome.status = .updated
            outcome.verification = "The App Store bundle identity, signing team, receipt and newer version were checked."
            if wasRunning {
                progress?(InstallProgress(phase: .reopening))
                if try platform.current(app).isEmpty { try platform.relaunch(app) }
                let (_, pids) = try platform.verify(app, since: date, target: installed.version)
                outcome.newPIDs = pids
                outcome.status = .updatedAndRelaunched
            }
        } catch {
            installerError = error
            outcome.status = error is CancellationError ? .deferred : .failed
            outcome.detail = error is CancellationError
                ? (Task.isCancelled ? "Update cancelled." : "Administrator approval was cancelled.") : error.localizedDescription
            if wasRunning, !requestedInstall || !outcome.after.isEmpty || error is CancellationError {
                // Reopen only if the copy still verifies. A timed-out store request can finish later.
                if (try? platform.current(app).isEmpty) == true,
                   (try? platform.checkSignature(app, expectedTeam: signer)) != nil {
                    try? platform.relaunch(app)
                }
            }
        }
        try state.save(NativeState.json([
            "started_at": ISO8601DateFormatter().string(from: date), "apply": true,
            "timezone": config.timeZoneID, "results": [outcome.row],
        ]), at: date)
        if let installerError { throw installerError }
        return UpdateItem(name: target.name, bundleID: target.bundleID, path: target.path,
                          routeID: target.routeID, installedVersion: outcome.after, installedBuild: outcome.afterBuild,
                          isRunning: wasRunning, isMacAppStoreApp: true,
                          repository: target.repository, status: .current, action: .openStore,
                          detail: "Update installed.", sourceLabel: target.sourceLabel)
    }

    private func confirmStoreOffer(_ app: ManagedApp, target: UpdateItem) async throws -> UInt64 {
        try Task.checkCancellation()
        let fresh = await storeResults([target], apps: [app.path: app])
        try Task.checkCancellation()
        return try Self.confirmedStoreID(for: target, liveID: storeID(for: app), fresh: fresh[app.path])
    }

    private func canInstallStoreApp(_ app: ManagedApp) -> Bool {
        app.metadata.hints.contains("app-store")
            && StoreBundleInstaller.supportedDestination(app.path) && NativeStoreUpdate.isAvailable
            && StoreBundleInstaller.isStoreSigned(app.path, bundleID: app.bundleID)
    }

    private func installClosed(_ app: ManagedApp, using backend: UpdateBackend, check: UpdateCheck) throws -> AppOutcome {
        guard try platform.current(app).isEmpty else { throw EngineFailure("This app opened. Check for updates again.") }
        var outcome = AppOutcome(app: app)
        outcome.backend = backend.kind.rawValue
        do {
            let before = app.metadata
            let signer = try backend.stagedRelease?.team ?? platform.signer(app)
            if let rejection = try UpdateCoordinator.reviewRejection(for: app, {
                try confirmReviewedCopy(app, using: backend)
            }) { return rejection }
            guard try platform.current(app).isEmpty else { throw EngineFailure("This app opened. Check for updates again.") }
            try Task.checkCancellation()
            outcome.phase = .installing
            let result = try backend.apply(app, reviewedTarget: check.target)
            outcome.phase = .verifying
            try platform.checkSignature(app, expectedTeam: signer)
            let after = try BundleMetadata.read(app.path, observed: [])
            outcome.after = after.version
            outcome.afterBuild = after.build
            outcome.updateOutcome = result?.outcome ?? ""
            let appIsClosed = try platform.current(app).isEmpty
            outcome.verification = "Installed bundle identity and signing team verified."
            if let remaining = backend.remainingUpdate(app) {
                outcome.status = .deferred
                outcome.detail = remaining
            } else if let result, result.outcome == "no_update" {
                outcome.status = .current
                outcome.detail = "No update was offered."
            } else {
                guard check.target.isEmpty || check.target == after.version || check.target == after.build else {
                    throw EngineFailure("The installed bundle did not match the offered version.")
                }
                let changed = (before.version, before.build, before.fingerprint) != (after.version, after.build, after.fingerprint)
                outcome.status = changed ? .updated : .unchanged
                outcome.detail = changed ? (appIsClosed ? "Installed update. App was left closed." : "Installed update.")
                    : "Updater finished. Version unchanged."
            }
        } catch is CancellationError {
            outcome.status = .deferred
            outcome.wasCancelled = true
            outcome.detail = Task.isCancelled ? "Update cancelled." : "Update authorization was cancelled."
        } catch is UpdateRequiresApp {
            outcome.status = .deferred
            outcome.needsApp = true
            outcome.detail = UpdateRequiresApp().localizedDescription
        } catch let error as UpdaterTimeout {
            outcome.status = .uncertain
            outcome.detail = error.localizedDescription
        } catch {
            outcome.status = .failed
            outcome.detail = error.localizedDescription
        }
        return outcome
    }

    func check(_ items: [UpdateItem], progress: @Sendable (UpdateItem) async -> Void) async throws {
        let registries = discoveredRegistries()
        let apps = try Dictionary(uniqueKeysWithValues: platform.installedApps().map { ($0.path, $0) })
        let discovered = Dictionary(items.compactMap { target -> (String, (app: ManagedApp, item: UpdateItem, route: Route))? in
            guard let path = target.path, let app = apps[path], target.bundleID == app.bundleID else { return nil }
            let (row, route) = item(for: app, registries: registries)
            return (path, (app, row, route))
        }, uniquingKeysWith: { first, _ in first })
        let needsPublicCatalog = discovered.values.contains { candidate in
            if case .releases(let sources) = candidate.route { return sources.contains(where: \.isPublicCatalog) }
            return false
        }
        let publicCatalog = needsPublicCatalog ? Task.detached(priority: .utility) { await HomebrewCatalog.fetch() } : nil
        let stores = discovered.values.map(\.item).filter { $0.action == .openStore }
        let store = stores.isEmpty ? nil : Task.detached(priority: .utility) { await storeResults(stores, apps: apps) }
        let microsoftAvailable = apps.values.contains { registries.microsoft[$0.path] != nil }
            ? Task.detached(priority: .utility) { microsoftUpdates() } : nil
        // Each package manager answers once for all of its packages.
        let neededManagers = Set(items.compactMap { $0.package?.manager })
        let packageOffers = Dictionary(uniqueKeysWithValues: packageManagers.filter { neededManagers.contains($0.id) }.map { manager in
            (manager.id, Task.detached(priority: .utility) { try? await manager.freshOffers() })
        })
        defer {
            store?.cancel()
            microsoftAvailable?.cancel()
            publicCatalog?.cancel()
            packageOffers.values.forEach { $0.cancel() }
        }
        // Use bounded parallelism. Each app can run an independent network probe.
        for offset in stride(from: 0, to: items.count, by: 6) {
            try Task.checkCancellation()
            let batch = Array(items[offset..<min(offset + 6, items.count)])
            try await withThrowingTaskGroup(of: UpdateItem.self) { group in
                for target in batch {
                    if let path = target.path, let entry = discovered[path], target.bundleID == entry.app.bundleID {
                        group.addTask {
                            try await self.check(entry.item, app: entry.app, route: entry.route, store: store,
                                                 microsoft: microsoftAvailable, publicCatalog: publicCatalog,
                                                 brewOffers: packageOffers[.homebrew])
                        }
                    } else if target.path == nil, let package = target.package {
                        group.addTask {
                            guard target.status != .excluded else { return target }
                            return self.packageResult(target, offers: await packageOffers[package.manager]?.value,
                                                      canUpgrade: target.packageCanUpgrade)
                        }
                    } else if target.path == nil {
                        group.addTask { self.checkSystem() }
                    } else {
                        var missing = target
                        missing.status = .inconclusive
                        missing.detail = "This app moved or was removed."
                        missing.action = nil
                        await progress(missing)
                    }
                }
                for try await result in group { await progress(result) }
            }
        }
    }

    private func check(_ item: UpdateItem, app: ManagedApp, route: Route, store: Task<[String: StoreResult], Never>?,
                       microsoft: Task<[String: String]?, Never>?,
                       publicCatalog: Task<HomebrewCatalog?, Never>?,
                       brewOffers: Task<[String: PackageOffer]?, Never>?) async throws -> UpdateItem {
        guard item.status == .readyToCheck else { return item }
        var item = item
        do {
            switch route {
            case .app, .system, .managed: break
            case .releases(let sources):
                let resolved = try await ReleaseResolver.resolve(
                    sources: sources,
                    for: app,
                    installedVersion: item.installedVersion
                ) { await publicCatalog?.value }
                guard let resolved else {
                    if sources.count == 1, case .github(_, explicit: true) = sources[0] {
                        item.status = .inconclusive
                        item.detail = "No public stable release was found."
                    } else {
                        item.status = .checkInApp
                    }
                    break
                }
                let source = resolved.source
                let release = resolved.release
                item.sourceID = Route.digest([source.identityFields])
                item.repository = source.repository ?? item.repository
                item.action = resolved.manualAction
                item.sourceLabel = source.sourceLabel(for: release)
                if let comparison = release.compare(to: item.installedVersion) {
                    if comparison == .orderedDescending {
                        item.status = source.updateStatus
                        item.offeredVersion = release.version
                        item.detail = resolved.manualDetail
                        offerReleaseInstall(release, for: app, item: &item)
                    } else {
                        item.status = .current
                        if case .github(_, explicit: true) = source {
                            item.offeredVersion = release.version
                        } else {
                            item.action = nil
                        }
                    }
                } else if case .github(_, explicit: true) = source {
                    item.offeredVersion = release.version
                    item.status = .inconclusive
                    item.detail = "The published version uses a different format."
                } else {
                    item.status = .checkInApp
                }
            case .backend(let backend):
                switch backend.kind {
                case .homebrew:
                    return packageResult(item, offers: await brewOffers?.value, canUpgrade: true)
                default:
                    let result = try backend.check(app, interactiveCatalog: true)
                    switch result.state {
                    case .available:
                        item.status = .available
                        item.action = result.requiresUserAction ? .openApp : .install
                        item.offeredVersion = result.target
                        if result.requiresUserAction { item.detail = result.detail }
                    case .current:
                        item.status = .current
                        item.action = nil
                    case .unknown:
                        item.status = .checkInApp
                        // Unknown native availability is not an install offer.
                        if backend.kind != .google || item.action == nil { item.action = .openApp }
                        item.detail = result.detail
                    }
                }
            case .store:
                switch await store?.value[app.path] {
                case .available(let id, let version, let direct):
                    item.status = .available
                    item.offeredVersion = version
                    item.sourceID = id
                    if direct && canInstallStoreApp(app) && storeID(for: app) == id {
                        item.action = config.directAppStoreUpdates ? .install : .enableStoreUpdates
                    }
                case .current:
                    item.status = .current
                case nil:
                    item.status = .openUpdater
                }
            case .microsoft(let id):
                guard let microsoft = await microsoft?.value else {
                    item.status = .openUpdater
                    item.action = .openApp
                    item.detail = "Open the app to check for updates."
                    break
                }
                item.status = microsoft[id] != nil ? .available : .current
                item.offeredVersion = microsoft[id] ?? ""
                item.action = item.status == .available ? .install : nil
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            item.status = .failed
            item.detail = "Couldn’t check this app. Try again or open it to check."
            if item.action == nil { item.action = .openApp }
        }
        return item
    }

    private func offerReleaseInstall(_ release: PublishedRelease, for app: ManagedApp, item: inout UpdateItem) {
        guard release.artifact != nil, releaseInstaller.publisher(of: app) != nil else { return }
        item.action = .install
        item.detail = ""
    }

    private func checkSystem() -> UpdateItem {
        var item = system
        do {
            let result = try process.run(["/usr/sbin/softwareupdate", "--list"], 120)
            guard result.exitCode == 0 else { throw EngineFailure("Software Update could not complete the check.") }
            let output = String(decoding: result.stdout, as: UTF8.self) + "\n" + result.stderrText
            let updates = Self.systemLabels(output)
            if !updates.isEmpty {
                item.status = .available
                item.detail = updates.joined(separator: ", ")
            } else if output.localizedCaseInsensitiveContains("No new software available") {
                item.status = .current
            } else {
                item.status = .inconclusive
                item.detail = "Open System Settings to check."
            }
        } catch {
            item.status = .failed
            item.detail = "Couldn’t check for system updates. Open System Settings to retry."
        }
        return item
    }

    static func systemLabels(_ output: String) -> [String] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("* Label:") else { return nil }
            return text.dropFirst("* Label:".count).trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }
    }

    static func dockerStatus(_ output: String) -> UpdateItem.Status? {
        let lines = output.lowercased().split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!")))
        }
        let current = lines.contains { line in
            ["docker desktop is up to date", "docker desktop is already up to date", "already up to date",
             "up to date", "no update available", "no updates available", "no update is available",
             "your docker desktop is up to date"].contains(line) ||
                line.wholeMatch(of: /docker desktop [0-9]+(?:\.[0-9]+){1,3} is (?:already the latest version|(?:already )?up to date)/) != nil
        }
        let available = lines.contains { line in
            ["an update is available", "a new update is available", "update available", "update is available", "docker desktop update available"].contains {
                line == $0 || line.hasPrefix($0 + ": ")
            }
        }
        guard current != available else { return nil }
        return current ? .current : .available
    }

    enum StoreResult: Sendable { case current, available(id: String, version: String, direct: Bool) }

    static func confirmedStoreID(for target: UpdateItem, liveID: String?, fresh: StoreResult?) throws -> UInt64 {
        guard case .available(let id, let version, true) = fresh, id == target.sourceID, id == liveID,
              let numericID = UInt64(id), numericID > 0, String(numericID) == id,
              StoreBundleInstaller.matchesReview(version, reviewedVersion: target.offeredVersion) else {
            throw EngineFailure("This App Store update couldn’t be confirmed. Check for updates again.")
        }
        return numericID
    }

    private func storeResults(_ items: [UpdateItem], apps: [String: ManagedApp]) async -> [String: StoreResult] {
        let local = items.compactMap { item -> (ManagedApp, String)? in
            guard let path = item.path, let app = apps[path], let id = storeListingID(for: app) else { return nil }
            return (app, id)
        }
        guard !local.isEmpty else { return [:] }
        let listings = await AppStoreCatalog.listings(for: Array(Set(local.map(\.1))).sorted())
        var results: [String: StoreResult] = [:]
        for (app, id) in local {
            if let listing = listings[id],
               let comparison = listing.compareMacVersion(bundleID: app.bundleID, installed: app.metadata.version,
                                                           macOS: Self.installedOSVersion) {
                if comparison == .orderedDescending { results[app.path] = .available(id: id, version: listing.version, direct: true) }
                else { results[app.path] = .current }
            }
        }
        let unresolved = local.filter { results[$0.0.path] == nil }
        for offset in stride(from: 0, to: unresolved.count, by: 4) {
            if Task.isCancelled { break }
            await withTaskGroup(of: (String, StoreResult?).self) { group in
                for (app, id) in unresolved[offset..<min(offset + 4, unresolved.count)] {
                    group.addTask {
                        guard let version = await AppStoreCatalog.macStorefrontVersion(id: id),
                              let comparison = ReleaseRepository.compare(version, installed: app.metadata.version)
                        else { return (app.path, nil) }
                        let direct = listings[id]?.matchesUniversalPurchase(bundleID: app.bundleID) == true
                        let offer = StoreResult.available(id: id, version: version, direct: direct)
                        return (app.path, comparison == .orderedDescending ? offer : .current)
                    }
                }
                for await (path, result) in group { results[path] = result }
            }
        }
        return results
    }

    private func storeListingID(for app: ManagedApp) -> String? {
        guard let output = try? process.checked(["/usr/bin/mdls", "-raw", "-name", "kMDItemAppStoreAdamID", app.path], 10)
        else { return nil }
        let id = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return id.wholeMatch(of: /[0-9]+/) != nil ? id : nil
    }

    private func storeID(for app: ManagedApp) -> String? {
        guard let id = storeListingID(for: app) else { return nil }
        let aliases = (try? process.checked(["/usr/bin/mdfind", "kMDItemAppStoreAdamID == \(id)"], 10)) ?? ""
        let paths = Set(aliases.split(whereSeparator: \.isNewline).compactMap { canonicalPath(String($0)) })
        return paths == [app.path] ? id : nil
    }

    private func microsoftUpdates() -> [String: String]? {
        guard let output = try? process.checked([Self.microsoftUpdater, "--list", "--format", "plist"], 120) else { return nil }
        return Self.microsoftVersions(output)
    }

    static func microsoftVersions(_ output: String) -> [String: String]? {
        if let start = output.range(of: "<?xml"), let end = output.range(of: "</plist>"),
           start.lowerBound < end.upperBound,
           let plist = try? PropertyListSerialization.propertyList(
            from: Data(output[start.lowerBound..<end.upperBound].utf8), format: nil
           ) {
            func updates(_ value: Any) -> [(String, String)] {
                if let list = value as? [Any] { return list.flatMap(updates) }
                guard let fields = value as? [String: Any] else { return [] }
                let id = (fields["Application ID"] ?? fields["AppID"] ?? fields["ApplicationID"]) as? String
                if let id {
                    return [(id, (fields["Version"] ?? fields["UpdateVersion"]) as? String ?? "")]
                }
                return fields.values.flatMap(updates)
            }
            let rows = updates(plist)
            if !rows.isEmpty { return Dictionary(rows, uniquingKeysWith: { first, _ in first }) }
        }
        return output.localizedCaseInsensitiveContains("No updates available") ? [:] : nil
    }
}

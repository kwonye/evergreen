import Darwin
import Foundation

struct NativeEngine {
    enum Command: String { case inventory, run, status }
    let configURL: URL?
    let stateDirectory: URL

    var process = UpdaterProcess()
    var platform: (any ApplicationPlatform)?
    var isPresent: @Sendable () -> Bool = UserPresence.isAtMac
    var includePreviewIDs = true

    func execute(_ command: Command, apply: Bool = false, due: Bool = false, only: [String] = [], skip: [String] = [],
                 confirmed: [RunResult]? = nil, requireAutomaticRuns: Bool = false,
                 scheduledFor: ScheduleSlot? = nil, problems: UpdateProblems? = nil,
                 now: @escaping () -> Date = Date.init) async throws -> (data: Data, exitCode: Int32) {
        let state = NativeState(directory: stateDirectory)
        if command == .status { return (try state.status(), 0) }
        if apply && geteuid() == 0 { throw EngineFailure("Run as the logged-in desktop user, never root") }
        if command == .inventory {
            let config = try EngineConfiguration(url: configURL, skip: skip)
            let platform = self.platform ?? MacApplications(process: process, quitTimeout: config.quitTimeout)
            return (try NativeState.json(platform.inventory().map { $0.inventoryRow(config: configURL == nil ? nil : config) }), 0)
        }
        let run = { () async throws -> (Data, Int32) in
            // A schedule can be edited between a wake notification and admission.
            // Read it under the same lock that protects the once-per-date marker.
            let config = try EngineConfiguration(url: configURL, skip: skip)
            let platform = self.platform ?? MacApplications(process: process, quitTimeout: config.quitTimeout)
            let date = now()
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let started = formatter.string(from: date).replacingOccurrences(of: "Z", with: "+00:00")
            var scheduledApps: [ManagedApp]?
            if due {
                if requireAutomaticRuns && !config.automaticRuns {
                    return (try NativeState.json(["status": "not_due", "timezone": config.timeZoneID, "hour": config.hour]), Int32(0))
                }
                if let scheduledFor, try state.serviceSlot(at: date, config: config, isPresent: isPresent) != scheduledFor {
                    return (try NativeState.json(["status": "not_due"]), Int32(0))
                }
                let gate = try state.due(at: scheduledFor?.date ?? date, config: config)
                guard gate.isDue else {
                    return (try NativeState.json(["status": "not_due", "timezone": config.timeZoneID, "hour": config.hour]), Int32(0))
                }
                if apply {
                    // At login the desktop inventory may not be ready yet. Discovery is
                    // read-only. Claim the slot before the first possible updater action.
                    if scheduledFor != nil, config.scheduleScope != .brew {
                        scheduledApps = try platform.inventory()
                        try Task.checkCancellation()
                    }
                    try state.consume(date: gate.localDate, startedAt: started)
                }
            }

            let allowed = Set(only)
            let scope: ScheduleScope = due ? config.scheduleScope : .apps
            var results: [AppOutcome] = []
            if scope != .brew {
                do {
                    let inventory = try scheduledApps ?? platform.inventory()
                    results = try await appResults(inventory, platform: platform, config: config, apply: apply, due: due,
                                                   only: allowed, skip: skip, confirmed: confirmed, problems: problems)
                } catch where scope == .both {
                    results = [AppOutcome(name: "Apps", bundleID: "apps", status: .failed, detail: error.localizedDescription)]
                }
            }
            if scope != .apps {
                do {
                    let catalog = try UpdateCatalog(configURL: configURL, stateDirectory: stateDirectory, process: process, skip: skip)
                    results += try await catalog.scheduledPackages(apply: apply, only: allowed)
                } catch {
                    results.append(AppOutcome(package: nil, status: .failed, detail: error.localizedDescription))
                }
            }
            var rows = results.map(\.row)
            // Only the in-process preview client needs this binding. Keep CLI and stored reports unchanged.
            if !apply && includePreviewIDs {
                for index in rows.indices { rows[index]["preview_id"] = results[index].previewID }
            }
            let data = try NativeState.json(["started_at": started, "apply": apply, "timezone": config.timeZoneID,
                                            "results": rows])
            if apply { try state.save(data) }
            if let problems, due && apply { results.forEach(problems.scheduled) }
            return (data, Int32(results.contains(where: { $0.status.needsAttention }) ? 2 : 0))
        }
        return try await apply ? state.withAsyncLock(run) : run()
    }

    private func appResults(_ inventory: [ManagedApp], platform: any ApplicationPlatform, config: EngineConfiguration,
                            apply: Bool, due: Bool, only: Set<String>, skip: [String],
                            confirmed: [RunResult]?, problems: UpdateProblems?) async throws -> [AppOutcome] {
        let registry = BackendRegistry(process: process, config: config, includeBundledSparkle: due && apply,
                                       resolveCaskroom: apply)
        let googleApps = due && apply ? registry.discoverGoogleApps() : [:]
        let coordinator = UpdateCoordinator(platform: platform, config: config) {
            try registry.backend(for: $0, googleApps: googleApps)
        }
        func handle(_ app: ManagedApp, preview: RunResult? = nil) -> AppOutcome {
            func validate(_ backend: UpdateBackend) throws {
                try registry.confirmCaskOwnership(of: app.path, using: backend)
                if backend.kind == .sparkle || backend.kind == .homebrew {
                    try registry.confirmBundleRoute(for: app, using: backend)
                }
                try registry.confirmConfiguration(for: app, at: configURL)
            }
            return coordinator.handle(app, apply: apply, revalidateSelection: true,
                                      preview: preview, cask: registry.registrationID(for: app.path),
                                      validateBeforeQuit: validate, validateAfterQuit: validate)
        }
        let apps = inventory.filter { !due || registry.cask(for: $0.path) == nil }
        if let confirmed {
            let byIdentity = Dictionary(uniqueKeysWithValues: apps.map { ($0.identity, $0) })
            return confirmed.map { target in
                guard let app = byIdentity[ApplicationIdentity(bundleID: target.bundleID, path: target.path)],
                      app.matchesPreview(target) else { return AppOutcome(skipping: target) }
                return handle(app, preview: target)
            }
        }
        let selected = apps.filter { only.isEmpty || only.contains($0.bundleID) }
        guard due && apply else { return selected.map { handle($0) } }
        var releases: [AppOutcome] = []
        do {
            let catalog = try UpdateCatalog(configURL: configURL, stateDirectory: stateDirectory, process: process, skip: skip)
            let installed = if let mac = platform as? MacApplications { try mac.installedApps() } else { selected }
            releases = try await catalog.scheduledReleases(installed, only: only, problems: problems)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            releases = [AppOutcome(name: "App releases", bundleID: "releases", status: .failed, detail: error.localizedDescription)]
        }
        let checkedPaths = Set(releases.map(\.path))
        return releases + selected.filter { !checkedPaths.contains($0.path) }.map { handle($0) }
    }
}

/// CLI parsing and JSON output are shared by the standalone binary and checkout launcher.
public enum EvergreenCommandLine {
    public struct Output {
        public let stdout: Data
        public let stderr: Data
        public let exitCode: Int32
    }

    private static let usage = """
        usage: evergreen {inventory,run,status} [--apply] [--due]
                        [--config PATH] [--state-dir PATH] [--only BUNDLE_ID]
                        [--skip BUNDLE_ID_OR_PATTERN]

        Check, update, relaunch and verify running macOS apps. Run without --apply to preview proposed actions.
        --due applies the once-per-local-date schedule gate and update scope from the config.

        """

    private struct ArgumentError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
        init(_ message: String) { self.message = message }
    }

    public static func run(_ arguments: [String]) async -> Output {
        if arguments.contains("-h") || arguments.contains("--help") {
            return Output(stdout: Data(usage.utf8), stderr: Data(), exitCode: 0)
        }
        do {
            let options = try parse(arguments)
            let engine = NativeEngine(configURL: options.config, stateDirectory: options.stateDirectory, includePreviewIDs: false)
            let outcome = try await engine.execute(options.command, apply: options.apply, due: options.due,
                                             only: options.only, skip: options.skip)
            return Output(stdout: outcome.data, stderr: Data(), exitCode: outcome.exitCode)
        } catch let error as ArgumentError {
            return Output(stdout: Data(), stderr: Data((usage + "evergreen: error: " + error.message + "\n").utf8), exitCode: 2)
        } catch {
            let data = (try? NativeState.json(["status": "error", "detail": error.localizedDescription])) ?? Data()
            return Output(stdout: Data(), stderr: data, exitCode: 1)
        }
    }

    private static func parse(_ arguments: [String]) throws -> (command: NativeEngine.Command, apply: Bool, due: Bool,
                                                                config: URL?, stateDirectory: URL,
                                                                only: [String], skip: [String]) {
        var command: NativeEngine.Command?
        var apply = false
        var due = false
        var config: URL? = AppInfo.isDevelopmentBuild ? ConfigStore.defaultURL : nil
        var state = HistoryStore.defaultStateDirectory

        var only: [String] = []
        var skip: [String] = []
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            index += 1
            let pieces = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let flag = String(pieces[0])
            switch flag {
            case "--apply":
                guard pieces.count == 1 else { throw ArgumentError("unexpected value for \(flag)") }
                apply = true
            case "--due" where pieces.count == 1:
                due = true
            case "--config", "--state-dir", "--only", "--skip":
                let value: String
                if pieces.count == 2 { value = String(pieces[1]) }
                else {
                    guard index < arguments.count, !arguments[index].hasPrefix("--") else {
                        throw ArgumentError("\(flag) requires a value")
                    }
                    value = arguments[index]
                    index += 1
                }
                switch flag {
                case "--config": config = URL(fileURLWithPath: value)
                case "--state-dir": state = URL(fileURLWithPath: value)
                case "--only": only.append(value)
                default: skip.append(value)
                }
            default:
                guard command == nil, let parsed = NativeEngine.Command(rawValue: argument) else {
                    throw ArgumentError("unrecognized argument: \(argument)")
                }
                command = parsed
            }
        }
        guard let command else { throw ArgumentError("a command is required") }
        return (command, apply, due, config, state, only, skip)
    }
}

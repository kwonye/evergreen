import Foundation

struct UpdateCheck {
    enum State: String { case available, current, unknown }
    let state: State
    var target = ""
    var detail = ""
    var requiresUserAction = false
}

struct UpdateRequiresApp: LocalizedError {
    var errorDescription: String? { "Open the app to finish updating." }
}

struct UpdateBackend: Sendable {
    enum Kind: String, Sendable {
        case restart = "restart-only"
        case sparkle
        case homebrew
        case appStore = "app-store"
        case docker
        case google
        case microsoft
        case command
        case release
    }

    let kind: Kind
    let process: UpdaterProcess
    var executable = ""
    var identifier = ""
    var checkArguments: [String] = []
    var applyArguments: [String] = []
    var preventVendorQuit = false
    var sparkleFeed: URL?
    /// A declared appcast remains part of the reviewed route even when Sparkle reads it directly.
    var bundleFeed: String?
    var interactiveInstallation = false
    var stagedRelease: StagedRelease?

    var managesLifecycle: Bool { kind == .docker }

    private func sparkleArguments(for app: ManagedApp, mode: String) -> [String] {
        var arguments = [executable, app.path, mode, "--user-agent-name", "Evergreen"]
        if let sparkleFeed { arguments += ["--feed-url", sparkleFeed.absoluteString] }
        return arguments
    }

    func check(_ app: ManagedApp, interactiveCatalog: Bool = false) throws -> UpdateCheck {
        switch kind {
        case .release:
            return stagedRelease.map { UpdateCheck(state: .available, target: $0.version) } ?? UpdateCheck(state: .unknown)
        case .restart:
            return UpdateCheck(state: .unknown, detail: "No supported updater configured; restart may apply a staged update")
        case .sparkle:
            let result = try process.run(sparkleArguments(for: app, mode: "--probe"), 120)
            switch result.exitCode {
            case 0: return UpdateCheck(state: .available, detail: "Sparkle found an update")
            case 2 where interactiveCatalog:
                return UpdateCheck(state: .available, detail: "Open the app to review this upgrade.", requiresUserAction: true)
            case 2: throw UpdateRequiresApp()
            case 4: return UpdateCheck(state: .current, detail: "Sparkle reports no update")
            default: throw EngineFailure("Sparkle probe exited \(result.exitCode); needs attention")
            }
        case .homebrew:
            let output = try process.checked([executable, "outdated", "--cask", "--json=v2", identifier], 180)
            let data = try object(output)
            guard let casks = data["casks"] as? [[String: Any]] else {
                throw EngineFailure("Homebrew returned an invalid cask list")
            }
            let token = identifier.split(separator: "/").last.map(String.init)
            let listed = casks.contains { $0["name"] as? String == token && $0["pinned"] as? Bool != true }
            return UpdateCheck(state: listed ? .available : .current, detail: "Homebrew cask catalog result")
        case .appStore:
            let output = try process.checked([executable, "outdated"], 180)
            let listed = output.split(whereSeparator: \.isNewline).contains {
                $0.split(whereSeparator: \.isWhitespace).first == identifier[...]
            }
            return UpdateCheck(state: listed ? .available : .current,
                               detail: listed ? "mas reports an update" : "mas did not list this app as outdated")
        case .docker:
            return UpdateCheck(state: .available, detail: "Request native check/apply; availability unknown until finished")
        case .microsoft:
            return UpdateCheck(state: .unknown)
        case .google:
            let productID = identifier.isEmpty ? app.bundleID : identifier
            var contents = URL(fileURLWithPath: executable)
            for _ in 0..<5 { contents.deleteLastPathComponent() }
            guard isFile(executable), isFile(contents.appendingPathComponent("MacOS/GoogleUpdater").path) else {
                throw EngineFailure("Existing user-scope Google updater/helper missing")
            }
            let output = try process.checked([executable, "--print-tickets", "--productid", productID, "--user-store"], 60)
            guard let product = Self.field(#"(?m)^\s*productID=(.+)$"#, in: output),
                  product.trimmingCharacters(in: .whitespaces).lowercased() == productID.lowercased(),
                  Self.field(#"(?m)^\s*xc=<[^\n]* path=(.*)>$"#, in: output) == app.path,
                  Self.field(#"(?m)^\s*version=(.+)$"#, in: output) != nil else {
                throw EngineFailure("Google registration does not match this app path")
            }
            return UpdateCheck(state: .available, detail: "Scoped native check/apply; availability unknown until finished")
        case .command:
            let output = try process.checked(expand(checkArguments, app: app), 180)
            let data = try object(output)
            guard let raw = data["state"] as? String, let state = UpdateCheck.State(rawValue: raw) else {
                throw EngineFailure("Adapter returned an invalid state")
            }
            guard let target = (data["target_version"] ?? "") as? String,
                  state != .available || (!target.isEmpty && target == target.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw EngineFailure("Available adapter update must include target_version")
            }
            return UpdateCheck(state: state, target: target)
        }
    }

    /// Returns Sparkle's explicit outcome when available. Other commands expose only exit status.
    func apply(_ app: ManagedApp) throws -> (outcome: String, detail: String)? {
        try Task.checkCancellation()
        switch kind {
        case .release:
            guard let stagedRelease else { throw UpdateRequiresApp() }
            try stagedRelease.install(over: app)
            return ("completed", "Installed verified release.")
        case .restart: break
        case .sparkle:
            var arguments = sparkleArguments(for: app, mode: "--check-immediately")
            if interactiveInstallation { arguments.append("--interactive") }
            let result = try process.run(arguments, 900)
            switch result.exitCode {
            case 0: return ("completed", "")
            case 3: throw UpdateRequiresApp()
            case 8 where interactiveInstallation: throw UpdateRequiresApp()
            case 4: return ("no_update", "No update was offered at install time")
            case 5 where interactiveInstallation: throw CancellationError()
            default: throw EngineFailure("Sparkle install exited \(result.exitCode); needs attention")
            }
        case .homebrew:
            if interactiveInstallation, let package = ManagedPackage(name: identifier, kind: .cask) {
                try BrewPackages(executable: executable, process: process).upgrade(package)
            } else {
                let flags = preventVendorQuit ? ["--no-quit"] : []
                _ = try process.checked([executable, "upgrade", "--cask"] + flags + [identifier], 900)
            }
        case .appStore:
            _ = try process.checked([executable, "update", identifier], 900)
        case .docker:
            _ = try process.checked([executable, "desktop", "update", "--quiet"], 1200)
        case .google:
            let productID = identifier.isEmpty ? app.bundleID : identifier
            _ = try check(app)
            try Task.checkCancellation()
            _ = try process.checked([executable, "--install", "--productid", productID, "--user-store"], 900)
        case .microsoft:
            _ = try process.checked([executable, "--install", "--apps", identifier, "--wait", "840"], 900)
        case .command:
            _ = try process.checked(expand(applyArguments, app: app), 900)
        }
        return nil
    }

    /// A successful installer exit does not prove the offer was consumed. Never
    /// invoke an installer a second time as a verification step.
    func remainingUpdate(_ app: ManagedApp) -> String? {
        do {
            switch kind {
            case .sparkle:
                let result = try check(app, interactiveCatalog: true)
                if result.requiresUserAction { return result.detail }
                if result.state == .current { return nil }
            case .docker:
                let output = try process.checked([executable, "desktop", "update", "--check-only"], 120)
                guard let status = UpdateCatalog.dockerStatus(output) else {
                    return "Couldn’t confirm whether the update finished."
                }
                if status == .current { return nil }
            default: return nil
            }
            return "An update is still available. Check for updates again."
        } catch {
            return "Couldn’t confirm whether the update finished."
        }
    }

    func verifyHealth() throws {
        guard kind == .docker else { return }
        let until = DispatchTime.now() + 90
        repeat {
            let output = try process.run([executable, "info", "--format", "{{.ServerVersion}}"], 10)
            if output.exitCode == 0, !String(decoding: output.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return
            }
            Thread.sleep(forTimeInterval: 1)
        } while DispatchTime.now() < until
        throw EngineFailure("Docker GUI relaunched but engine did not become ready")
    }

    private func expand(_ arguments: [String], app: ManagedApp) -> [String] {
        arguments.map {
            $0.replacingOccurrences(of: "{app_path}", with: app.path)
                .replacingOccurrences(of: "{bundle_id}", with: app.bundleID)
        }
    }

    private func object(_ output: String) throws -> [String: Any] {
        guard let decoded = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any] else {
            throw EngineFailure("Updater returned invalid JSON")
        }
        return decoded
    }

    static func field(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }
}

struct BackendRegistry: Sendable {
    let process: UpdaterProcess
    let config: EngineConfiguration
    let brew: String?
    let casks: [String: String]
    let includeBundledSparkle: Bool

    static var defaultGoogleUpdater: String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Application Support/Google/GoogleUpdater/Current/GoogleUpdater.app/Contents/Helpers/GoogleSoftwareUpdate.bundle/Contents/Helpers/ksadmin"
        ).path
    }

    private var sparkleCLI: String? {
        if let configured = config.sparkleCLI, !configured.isEmpty { return configured }
        guard includeBundledSparkle else { return nil }
        let bundle = Bundle.main.executableURL?.deletingLastPathComponent().deletingLastPathComponent()
        let bundled = bundle?.appendingPathComponent("Helpers/sparkle.app/Contents/MacOS/sparkle").path
        return bundled.flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil }
    }

    init(process: UpdaterProcess, config: EngineConfiguration, includeBundledSparkle: Bool = false, resolveCaskroom: Bool = false) {
        self.process = process
        self.config = config
        self.includeBundledSparkle = includeBundledSparkle
        brew = process.executable(named: "brew")
        casks = brew.map { Self.installedCasks(brew: $0, process: includeBundledSparkle || resolveCaskroom ? process : nil) } ?? [:]
    }

    func discoverGoogleApps() -> [String: String] {
        guard isFile(Self.defaultGoogleUpdater),
              let output = try? process.checked([Self.defaultGoogleUpdater, "--print-tickets", "--user-store"], 20)
        else { return [:] }
        return Self.googleTickets(in: output)
    }

    /// Parses user-scope Google Updater tickets into a unique canonical-path to product-ID map.
    static func googleTickets(in output: String, resolvePath: (String) -> String? = canonicalPath) -> [String: String] {
        var entries: [(path: String, productID: String)] = []
        for block in output.components(separatedBy: "<KSTicket:").dropFirst() {
            let body = block.components(separatedBy: "\n>").first ?? block
            guard let rawProduct = UpdateBackend.field(#"(?m)^\s*productID=(.+)$"#, in: body)?
                    .trimmingCharacters(in: .whitespaces),
                  rawProduct.wholeMatch(of: /[A-Za-z0-9._-]+/) != nil,
                  UpdateBackend.field(#"(?m)^\s*version=(.+)$"#, in: body) != nil,
                  let rawPath = UpdateBackend.field(#"(?m)^\s*xc=<[^\n]* path=(.*)>$"#, in: body),
                  !rawPath.isEmpty,
                  let resolved = resolvePath(rawPath) else { continue }
            entries.append((resolved, rawProduct))
        }
        let byProduct = Dictionary(grouping: entries, by: { $0.productID.lowercased() })
        let uniqueProducts = byProduct.values.compactMap { $0.count == 1 ? $0.first : nil }
        let byPath = Dictionary(grouping: uniqueProducts, by: \.path)
        return byPath.compactMapValues { $0.count == 1 ? $0.first?.productID : nil }
    }

    func backend(for app: ManagedApp, googleApps: [String: String] = [:]) throws -> UpdateBackend {
        let spec = config.apps[app.bundleID] ?? [:]
        let kind = spec["backend"]?.stringValue
        let automatic = kind?.isEmpty != false
        let executable = spec["executable"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        if kind == "command" {
            return UpdateBackend(kind: .command, process: process, checkArguments: try argv("check", spec: spec),
                                 applyArguments: try argv("apply", spec: spec))
        }
        if kind == "sparkle" || (automatic && app.metadata.hints.contains("sparkle") && sparkleCLI != nil
                                 && (!includeBundledSparkle || casks[app.path] == nil)) {
            let declared = try? BundleMetadata.info(app.path)["SUFeedURL"] as? String
            let publicFeed = app.metadata.hints.contains("sparkle") && isPublicSparkleFeed(declared)
            let feed = publicFeed ? nil : knownSparkleFeed(for: app)
            if kind == "sparkle" || !includeBundledSparkle || publicFeed || feed != nil {
                guard let command = executable ?? sparkleCLI, isFile(command) else {
                    throw EngineFailure("Official Sparkle CLI not configured or missing")
                }
                return UpdateBackend(kind: .sparkle, process: process, executable: command, sparkleFeed: feed, bundleFeed: declared)
            }
        }
        if kind == "homebrew" || (automatic && casks[app.path] != nil) {
            guard let brew, let token = casks[app.path],
                  spec["cask"]?.stringValue.flatMap({ $0.isEmpty ? nil : $0 }).map({ $0 == token }) ?? true else {
                throw EngineFailure("Exact app path is not an installed Homebrew cask")
            }
            guard ManagedPackage(name: token, kind: .cask) != nil else {
                throw EngineFailure("Invalid Homebrew cask token")
            }
            return UpdateBackend(kind: .homebrew, process: process, executable: brew, identifier: token)
        }
        if kind == "app-store" {
            guard let command = executable ?? process.executable(named: "mas"), app.metadata.hints.contains("app-store") else {
                throw EngineFailure("mas missing or app has no App Store receipt")
            }
            let id = spec["app_id"]?.stringValue ?? spec["app_id"]?.intValue.map(String.init) ?? ""
            guard !id.isEmpty, id.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                throw EngineFailure("App Store ID must be numeric")
            }
            return UpdateBackend(kind: .appStore, process: process, executable: command, identifier: id)
        }
        if kind == "docker" {
            guard app.bundleID == "com.docker.docker", spec["allow_workload_interruption"]?.boolValue == true else {
                throw EngineFailure("Docker workload interruption must be explicitly enabled")
            }
            return UpdateBackend(kind: .docker, process: process, executable: app.path + "/Contents/Resources/bin/docker")
        }
        let registeredGoogleProduct = googleApps[app.path].flatMap {
            $0.lowercased() == app.bundleID.lowercased() ? $0 : nil
        }
        if kind == "google" || (automatic && (registeredGoogleProduct != nil
                                              || (!includeBundledSparkle && app.bundleID == "com.google.Chrome"))) {
            let command = executable ?? Self.defaultGoogleUpdater
            if isFile(command) {
                return UpdateBackend(kind: .google, process: process, executable: command,
                                     identifier: registeredGoogleProduct ?? app.bundleID)
            }
            if kind != nil { throw EngineFailure("Existing user-scope Google updater helper missing") }
        } else if let kind, kind != "restart-only" {
            throw EngineFailure("Unknown backend: \(kind)")
        }
        return UpdateBackend(kind: .restart, process: process)
    }

    private func knownSparkleFeed(for app: ManagedApp) -> URL? {
        guard app.metadata.hints.contains("sparkle"), !app.metadata.hints.contains("app-store") else { return nil }
        if app.bundleID == "com.openai.codex", let architectures = Bundle(path: app.path)?.executableArchitectures {
            return Self.chatGPTFeed(architectures: architectures)
        }
        guard let key = try? BundleMetadata.info(app.path)["SUPublicEDKey"] as? String,
              Data(base64Encoded: key)?.count == 32 else { return nil }
        return Self.stableSparkleFeed(bundleID: app.bundleID, version: app.metadata.version)
    }

    /// These standalone apps select their appcasts in code. Keep development
    /// builds on their own channels and let Sparkle verify the signed enclosure.
    static func stableSparkleFeed(bundleID: String, version: String) -> URL? {
        guard let match = version.wholeMatch(of: /[0-9]+\.([0-9]+)\.[0-9]+/) else { return nil }
        switch bundleID {
        case "io.tailscale.ipn.macsys" where Int(match.1)?.isMultiple(of: 2) == true:
            return URL(string: "https://pkgs.tailscale.com/stable/appcast.xml")
        case "com.mitchellh.ghostty":
            return URL(string: "https://release.files.ghostty.org/appcast.xml")
        default:
            return nil
        }
    }

    // ChatGPT chooses its feed in code. Use the published feeds for its installed architectures.
    static func chatGPTFeed(architectures: [NSNumber]) -> URL? {
        let suffix: String
        if architectures.contains(NSNumber(value: NSBundleExecutableArchitectureARM64)) {
            suffix = ""
        } else if architectures.contains(NSNumber(value: NSBundleExecutableArchitectureX86_64)) {
            suffix = "-x64"
        } else {
            return nil
        }
        return URL(string: "https://persistent.oaistatic.com/codex-app-prod/appcast\(suffix).xml")
    }

    private func isPublicSparkleFeed(_ value: String?) -> Bool {
        guard let value, let url = URL(string: value) else { return false }
        return url.scheme == "https" && url.host != nil && url.user == nil && url.password == nil
    }

    private func argv(_ key: String, spec: [String: JSONValue]) throws -> [String] {
        guard let items = spec[key]?.arrayValue, !items.isEmpty else {
            throw EngineFailure("\(key) must be a nonempty argv array")
        }
        let args = try items.map {
            guard let string = $0.stringValue, !string.isEmpty, !string.contains("\0") else {
                throw EngineFailure("\(key) must be a nonempty argv array")
            }
            return string
        }
        guard args[0].hasPrefix("/") else { throw EngineFailure("\(key) executable must be an absolute path") }
        return args
    }

    func confirmConfiguration(for app: ManagedApp, at configURL: URL?) throws {
        guard let configURL else { return }
        guard let current = try? EngineConfiguration(url: configURL),
              !current.whitelisted(app.bundleID), current.apps[app.bundleID] == config.apps[app.bundleID],
              current.repositories[app.bundleID] == config.repositories[app.bundleID],
              current.electronFeeds[app.bundleID] == config.electronFeeds[app.bundleID],
              current.sparkleCLI == config.sparkleCLI,
              !app.metadata.hints.contains("app-store") || current.directAppStoreUpdates == config.directAppStoreUpdates else {
            throw EngineFailure("Update settings changed. Check for updates again.")
        }
    }

    func confirmBundleRoute(for app: ManagedApp, using backend: UpdateBackend?) throws {
        let current = try BundleMetadata.read(app.path, observed: app.processes.map(\.executable))
        let info = try BundleMetadata.info(app.path)
        let changed = EngineFailure("This app changed. Check for updates again.")
        guard !current.fingerprint.isEmpty, current.fingerprint == app.metadata.fingerprint,
              current.version == app.metadata.version, current.build == app.metadata.build,
              current.hints == app.metadata.hints, current.executable == app.metadata.executable,
              info["CFBundleIdentifier"] as? String == app.bundleID else { throw changed }
        guard let backend, backend.kind == .sparkle else { return }
        // Some apps choose their feed in code. A stable channel can disappear without SUFeedURL changing.
        let live = try self.backend(for: app)
        guard live.kind == .sparkle, live.executable == backend.executable,
              live.bundleFeed == backend.bundleFeed, live.sparkleFeed == backend.sparkleFeed else { throw changed }
    }

    static let ownershipUnavailable = EngineFailure("Evergreen couldn’t confirm how this app is managed. Check for updates again.")

    /// Only discovery can use the conventional location as a fallback. Missing evidence
    /// and conflicting registrations must never confirm that an app is unmanaged.
    func confirmCaskOwnership(of path: String, using backend: UpdateBackend? = nil) throws {
        try Task.checkCancellation()
        let changed = EngineFailure("This app changed. Check for updates again.")
        guard process.executable(named: "brew") == brew else { throw changed }
        guard let brew else { return }
        let root = Self.caskroom(brew: brew, process: process)
        try Task.checkCancellation()
        guard let root else { throw Self.ownershipUnavailable }
        let live = Self.caskInventory(at: root)
        try Task.checkCancellation()
        let reviewed = casks[path]
        guard live.complete else { throw Self.ownershipUnavailable }
        guard live.owners[path] == reviewed.map({ Set([$0]) }) else { throw changed }
        if let backend, backend.kind == .homebrew {
            guard reviewed == backend.identifier,
                  live.owners.values.count(where: { $0.contains(backend.identifier) }) == 1 else { throw changed }
        }
    }

    private static func caskroom(brew: String, process: UpdaterProcess?) -> URL? {
        guard let path = try? process?.checked([brew, "--caskroom"], 15).trimmingCharacters(in: .whitespacesAndNewlines),
              path.hasPrefix("/"), path != "/", path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return URL(fileURLWithPath: path)
    }

    static func installedCasks(brew: String, process: UpdaterProcess?) -> [String: String] {
        let base = URL(fileURLWithPath: brew).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
        let prefix = base.lastPathComponent == "Homebrew" ? base.deletingLastPathComponent() : base
        let root = caskroom(brew: brew, process: process) ?? prefix.appendingPathComponent("Caskroom")
        return caskInventory(at: root).owners.compactMapValues { $0.count == 1 ? $0.first : nil }
    }

    private static func caskInventory(at root: URL) -> (owners: [String: Set<String>], complete: Bool) {
        var complete = true
        func children(_ url: URL) -> [URL] {
            do {
                return try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                // A fresh installation can have no casks, and not every version has JSON metadata.
                return []
            } catch {
                complete = false
                return []
            }
        }
        var casks: [String: Set<String>] = [:]
        for cask in children(root) where cask.hasDirectoryPath {
            let metadata = children(cask.appendingPathComponent(".metadata")).filter(\.hasDirectoryPath).flatMap(children)
            for version in metadata where version.hasDirectoryPath {
                for file in children(version.appendingPathComponent("Casks")) where file.pathExtension == "json" {
                    guard let raw = try? Data(contentsOf: file),
                          let object = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
                          let artifacts = object["artifacts"] as? [[String: Any]] else {
                        complete = false
                        continue
                    }
                    for artifact in artifacts where artifact["app"] != nil {
                        guard let app = artifact["app"] as? [Any], let name = app.first as? String, !name.isEmpty else {
                            complete = false
                            continue
                        }
                        let options = app.dropFirst().first as? [String: Any]
                        let destination = options?["target"] as? String ?? artifact["target"] as? String ?? name
                        let path = destination.hasPrefix("/") ? destination : "/Applications/" + destination
                        let token = object["full_token"] as? String ?? cask.lastPathComponent
                        casks[path, default: []].insert(token)
                    }
                }
            }
        }
        return (casks, complete)
    }
}

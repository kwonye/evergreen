import Foundation

struct UpdateCheck {
    enum State: String { case available, current, unknown }
    let state: State
    var target = ""
    /// The cask version can differ from the installed app’s marketing version.
    var caskVersion: String?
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
            let brew = BrewPackages(executable: executable, process: process)
            let offer = try brew.recheckedOffer(for: identifier, reviewedVersion: nil)
            return UpdateCheck(state: offer == nil ? .current : .available, caskVersion: offer?.version,
                               detail: "Homebrew cask catalog result")
        case .appStore:
            let output = try process.checked([executable, "outdated"], 180)
            let listed = output.split(whereSeparator: \.isNewline).contains {
                $0.split(whereSeparator: \.isWhitespace).first == identifier[...]
            }
            return UpdateCheck(state: listed ? .available : .current,
                               detail: listed ? "mas reports an update" : "mas did not list this app as outdated")
        case .docker:
            let output = try process.checked([executable, "desktop", "update", "--check-only"], 120)
            switch UpdateCatalog.dockerStatus(output) {
            case .current: return UpdateCheck(state: .current)
            case .available: return UpdateCheck(state: .available)
            default: return UpdateCheck(state: .unknown, detail: "Open the app to confirm whether an update is available.")
            }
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
            let list = try process.checked([executable, "--list", "--productid", productID, "--user-store"], 120)
            return Self.googleUpdateList(list, productID: productID) ?? UpdateCheck(
                state: .unknown, detail: "Open the app to confirm whether an update is available.")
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

    /// Chromium's ksadmin prints an OpenStep array after this exact header.
    /// A successful command with unexpected data is not evidence of an update.
    static func googleUpdateList(_ output: String, productID: String) -> UpdateCheck? {
        let lines = output.split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        guard lines.first == "Available updates: (", lines.last == ")" else { return nil }
        if lines.count == 2 { return UpdateCheck(state: .current) }
        guard lines.count == 7, lines[1] == "{", lines[5] == "}",
              let product = lines[2].wholeMatch(of: /kServerProductID = "([A-Za-z0-9.-]+)";/),
              product.1.lowercased() == productID.lowercased(),
              let display = lines[3].wholeMatch(of: /kServerDisplayVersion = "([0-9]+(?:\.[0-9]+){1,3})";/),
              let version = lines[4].wholeMatch(of: /kServerVersion = "([0-9]+(?:\.[0-9]+){1,3})";/),
              display.1 == version.1 else { return nil }
        return UpdateCheck(state: .available, target: String(version.1))
    }

    /// Returns explicit outcomes when available. Never infer an upgrade solely from exit status.
    func apply(_ app: ManagedApp, reviewedTarget: String? = nil) throws -> (outcome: String, detail: String)? {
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
            let fresh = try check(app)
            if fresh.state == .current { return ("no_update", "No update was offered at install time") }
            guard fresh.state == .available, !fresh.target.isEmpty,
                  reviewedTarget == nil || fresh.target == reviewedTarget else {
                throw EngineFailure("This update changed. Check for updates again.")
            }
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
            case .docker, .google:
                let result = try check(app)
                if result.state == .current { return nil }
                if result.state == .unknown { return "Couldn’t confirm whether the update finished." }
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
    private let inventory: CaskInventory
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
        inventory = brew.map {
            Self.inventory(brew: $0, process: includeBundledSparkle || resolveCaskroom ? process : nil)
        } ?? CaskInventory()
        casks = inventory.names
    }

    func cask(for path: String) -> String? {
        guard !casks.isEmpty else { return nil }
        return casks[path] ?? canonicalPath(path).flatMap { casks[$0] }
    }

    func registrationID(for path: String) -> String? {
        guard inventory.complete else { return "unconfirmed" }
        guard !casks.isEmpty else { return nil }
        return (inventory.owners[path] ?? canonicalPath(path).flatMap { inventory.owners[$0] })?.registrationID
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
                                 && (!includeBundledSparkle || cask(for: app.path) == nil)) {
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
        if kind == "homebrew" || (automatic && cask(for: app.path) != nil) {
            guard let brew, let token = cask(for: app.path),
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
        let changed = EngineFailure("This app changed. Check for updates again.")
        let live = try currentInventory()
        let key = inventory.owners[path] == nil ? canonicalPath(path) ?? path : path
        let reviewed = inventory.owners[key]
        guard live.root == inventory.root, live.owners[key] == reviewed else { throw changed }
        if let backend, backend.kind == .homebrew {
            guard reviewed?.name == backend.identifier,
                  live.owners.values.count(where: { $0.name == backend.identifier }) == 1 else { throw changed }
        }
    }

    func standaloneID(for installed: InstalledPackage) -> String? {
        guard inventory.complete, let registration = inventory.standalone[installed.package.name],
              registration.version == installed.version else { return nil }
        return registration.registrationID
    }

    /// A stale package listing must not turn an app update into an unattended tool upgrade.
    func confirmStandalone(_ installed: InstalledPackage, registrationID: String?) throws {
        let live = try currentInventory()
        guard live.root == inventory.root, let registrationID, registrationID == standaloneID(for: installed),
              live.standalone[installed.package.name] == inventory.standalone[installed.package.name] else {
            throw EngineFailure("This package changed. Check for updates again.")
        }
    }

    private func currentInventory() throws -> CaskInventory {
        try Task.checkCancellation()
        guard process.executable(named: "brew") == brew else {
            throw EngineFailure("This app changed. Check for updates again.")
        }
        guard let brew else { return CaskInventory() }
        let root = Self.caskroom(brew: brew, process: process)
        try Task.checkCancellation()
        guard let root else { throw Self.ownershipUnavailable }
        let live = CaskInventory(at: root)
        try Task.checkCancellation()
        guard inventory.complete, live.complete else { throw Self.ownershipUnavailable }
        return live
    }

    private static func caskroom(brew: String, process: UpdaterProcess?) -> URL? {
        guard let path = try? process?.checked([brew, "--caskroom"], 15).trimmingCharacters(in: .whitespacesAndNewlines),
              path.hasPrefix("/"), path != "/", path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return URL(fileURLWithPath: path)
    }

    static func installedCasks(brew: String, process: UpdaterProcess?) -> [String: String] {
        inventory(brew: brew, process: process).names
    }

    private static func inventory(brew: String, process: UpdaterProcess?) -> CaskInventory {
        if let root = caskroom(brew: brew, process: process) { return CaskInventory(at: root) }
        let base = URL(fileURLWithPath: brew).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
        let prefix = base.lastPathComponent == "Homebrew" ? base.deletingLastPathComponent() : base
        return CaskInventory(at: prefix.appendingPathComponent("Caskroom"), resolved: process == nil)
    }
}

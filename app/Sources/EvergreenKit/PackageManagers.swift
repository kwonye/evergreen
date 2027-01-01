import Foundation
import os

/// A command-line package manager whose globally installed packages Evergreen lists, checks and updates.
/// The order of the cases is the order the Packages pane and scheduled runs use.
public enum PackageManagerID: String, CaseIterable, Sendable, Codable {
    case homebrew = "brew", npm, pnpm, yarn, bun, uv, pipx, cargo, go, composer
    case pip, gem, luarocks, volta, mise, dotnet, gh, macports = "port"

    public var title: String {
        switch self {
        case .homebrew: "Homebrew"
        case .npm: "npm"
        case .pnpm: "pnpm"
        case .yarn: "Yarn"
        case .bun: "Bun"
        case .uv: "uv"
        case .pipx: "pipx"
        case .cargo: "Cargo"
        case .go: "Go"
        case .composer: "Composer"
        case .pip: "pip"
        case .gem: "RubyGems"
        case .luarocks: "LuaRocks"
        case .volta: "Volta"
        case .mise: "mise"
        case .dotnet: ".NET"
        case .gh: "GitHub CLI"
        case .macports: "MacPorts"
        }
    }

    func executable(in process: UpdaterProcess) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        if self == .pip {
            // Pick one interpreter. Don't launch Apple's developer-tools installer shim.
            for name in ["pip3", "pip"] {
                if let path = process.executable(named: name), path != "/usr/bin/pip3" { return path }
            }
            return nil
        }
        let path = process.executable(named: rawValue)
        if self == .gem, path == "/usr/bin/gem",
           !FileManager.default.fileExists(atPath: home.appendingPathComponent(".gem/ruby").path) { return nil }
        return path
    }

    var pinnedDetail: String { "Pinned in \(title)." }
}

/// A package installed globally by one package manager: a Homebrew formula or cask, an npm global, a uv tool, …
public struct ManagedPackage: Hashable, Sendable {
    public enum Kind: String, Sendable { case formula, cask, global }

    public let manager: PackageManagerID
    public let name: String
    public let kind: Kind

    /// Stable across releases: Homebrew IDs keep the `brew:formula:` and `brew:cask:` form saved in history.
    public var id: String {
        manager == .homebrew ? "brew:\(kind.rawValue):\(name)" : "\(manager.rawValue):\(name)"
    }

    /// Homebrew reports outdated casks without their tap.
    var offerID: String {
        kind == .cask ? "brew:cask:" + (name.split(separator: "/").last.map(String.init) ?? name) : id
    }

    var flag: String { "--" + kind.rawValue }

    /// "Formula", "Cask", or the package manager's name.
    public var kindTitle: String {
        switch kind {
        case .formula: "Formula"
        case .cask: "Cask"
        case .global: manager.title
        }
    }

    public var sourceLabel: String {
        switch manager {
        case .homebrew: kind == .cask ? "Homebrew Cask" : "Homebrew Formula"
        case .npm, .pnpm, .yarn, .bun, .composer, .volta: "\(manager.title) global package"
        case .uv: "uv tool"
        case .pipx: "pipx app"
        case .cargo: "Cargo crate"
        case .go: "Go program"
        case .pip: "pip user package"
        case .gem: "RubyGems user gem"
        case .luarocks: "LuaRocks user rock"
        case .mise: "mise global tool"
        case .dotnet: ".NET global tool"
        case .gh: "GitHub CLI extension"
        case .macports: "MacPorts port"
        }
    }

    /// A Homebrew formula or cask.
    init?(name: String, kind: Kind) {
        guard kind != .global, Self.isValidName(name, for: .homebrew) else { return nil }
        manager = .homebrew
        self.name = name
        self.kind = kind
    }

    /// A global package from any other manager. Names that a command line could read as an option are rejected.
    init?(manager: PackageManagerID, name: String) {
        guard manager != .homebrew, Self.isValidName(name, for: manager) else { return nil }
        self.manager = manager
        self.name = name
        kind = .global
    }

    static func isValidName(_ name: String, for manager: PackageManagerID) -> Bool {
        guard !name.isEmpty, name.count <= 214 else { return false }
        switch manager {
        case .homebrew:
            return name.wholeMatch(of: /(?:[a-zA-Z0-9][a-zA-Z0-9_.-]*\/[a-zA-Z0-9][a-zA-Z0-9_.-]*\/)?[a-z0-9][a-z0-9@+_.-]*/) != nil
        case .npm, .pnpm, .yarn, .bun, .volta:
            return name.wholeMatch(of: /(?:@[A-Za-z0-9][A-Za-z0-9._~-]*\/)?[A-Za-z0-9][A-Za-z0-9._~-]*/) != nil
        case .uv, .pipx, .pip, .gem, .luarocks, .dotnet:
            return name.wholeMatch(of: /[A-Za-z0-9](?:[A-Za-z0-9._-]*[A-Za-z0-9])?/) != nil
        case .macports:
            return name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._+-]*/) != nil
        case .gh:
            return name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9-]*\/gh-[A-Za-z0-9][A-Za-z0-9._-]*/) != nil
        case .mise:
            return name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]*/) != nil
        case .cargo:
            return name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_-]*/) != nil
        case .go:
            return name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._~+-]*(?:\/[A-Za-z0-9._~+-]+)*/) != nil
                && !name.split(separator: "/").contains { $0 == "." || $0 == ".." }
        case .composer:
            return name.wholeMatch(of: /[a-z0-9][a-z0-9_.-]*\/[a-z0-9][a-z0-9_.-]*/) != nil
        }
    }

    func acceptsOfferVersion(_ version: String) -> Bool {
        // Homebrew upgrades a cask by name. Its version can include separate
        // build fields, all of which must still match after installation.
        guard kind == .cask else { return Self.isValidVersion(version) }
        guard version.count <= 128 else { return false }
        let fields = version.split(separator: ",", omittingEmptySubsequences: false)
        return fields.first != "latest" && fields.first != "HEAD" && fields.allSatisfy { Self.isValidVersion(String($0)) }
    }

    /// Versions are passed to package managers as `name@version`, so they must not carry options or ranges.
    static func isValidVersion(_ version: String) -> Bool {
        version.count <= 128 && version.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9.+_-]*/) != nil
    }
}

struct InstalledPackage: Sendable {
    let package: ManagedPackage
    let versions: [String]
    let pinned: Bool
    let canUpgrade: Bool
    /// Why Evergreen leaves an installed package to the person, shown on its row.
    var note = ""
    var version: String { versions.joined(separator: ", ") }
}

struct PackageOffer: Sendable {
    let version: String
    let pinned: Bool
    /// False when the manager can't move to this version in place, for example outside a version constraint.
    var installable = true
}

/// One package manager's view of its global packages. Every command runs without a shell.
protocol PackageManager: Sendable {
    var id: PackageManagerID { get }
    /// True when `upgrade` installs exactly the offered version. Otherwise the manager resolves the newest
    /// version it allows, and the result only has to reach the offer.
    var installsExactVersion: Bool { get }
    func installed() throws -> [ManagedPackage: InstalledPackage]
    /// Newer versions keyed by `ManagedPackage.offerID`. Packages left out are current.
    func outdated() async throws -> [String: PackageOffer]
    /// Start a scan with fresh metadata. Per-item confirmation can reuse that metadata.
    func freshOffers() async throws -> [String: PackageOffer]
    func upgrade(_ package: ManagedPackage, to version: String) throws
}

extension PackageManager {
    var installsExactVersion: Bool { true }

    func freshOffers() async throws -> [String: PackageOffer] { try await outdated() }

    func verifies(_ installed: InstalledPackage, reached offer: String) -> Bool {
        if installed.versions.contains(offer) { return true }
        guard !installsExactVersion else { return false }
        return installed.versions.contains { ReleaseRepository.compare($0, installed: offer).map { $0 != .orderedAscending } == true }
    }
}

enum PackageManagers {
    /// The package managers on the search path, in display order.
    static func available(process: UpdaterProcess, homebrew: String? = nil) -> [any PackageManager] {
        PackageManagerID.allCases.compactMap { id -> (any PackageManager)? in
            if id == .homebrew {
                return (homebrew ?? process.executable(named: "brew")).map { BrewPackages(executable: $0, process: process) }
            }
            guard let executable = id.executable(in: process) else { return nil }
            return make(id, executable: executable, process: process)
        }
    }

    static func make(_ id: PackageManagerID, executable: String, process: UpdaterProcess) -> any PackageManager {
        switch id {
        case .homebrew: BrewPackages(executable: executable, process: process)
        case .npm: NPMPackages(executable: executable, process: process)
        case .pnpm: PNPMPackages(executable: executable, process: process)
        case .yarn: YarnPackages(executable: executable, process: process)
        case .bun: BunPackages(executable: executable, process: process)
        case .uv: UVTools(executable: executable, process: process)
        case .pipx: PipxApps(executable: executable, process: process)
        case .cargo: CargoCrates(executable: executable, process: process)
        case .go: GoPrograms(executable: executable, process: process)
        case .composer: ComposerPackages(executable: executable, process: process)
        case .pip: PipUserPackages(executable: executable, process: process.forGlobalTools())
        case .gem: UserGems(executable: executable, process: process.forGlobalTools())
        case .luarocks: UserRocks(executable: executable, process: process.forGlobalTools())
        case .volta: VoltaPackages(executable: executable, process: process.forGlobalTools())
        case .mise: MiseTools(executable: executable, process: process.forGlobalTools())
        case .dotnet: DotnetTools(executable: executable, process: process.forGlobalTools())
        case .gh: GitHubExtensions(executable: executable, process: process.forGlobalTools())
        case .macports: MacPorts(executable: executable, process: process.forGlobalTools())
        }
    }

    struct Listing: Sendable {
        var packages = [ManagedPackage: InstalledPackage]()
        var unavailable = Set<PackageManagerID>()
    }

    static func installed(_ managers: [any PackageManager], problems: UpdateProblems? = nil) -> [ManagedPackage: InstalledPackage] {
        listing(managers, problems: problems).packages
    }

    /// A failed listing has no rows to carry its status. Keep that coverage local to this inventory.
    static func listing(_ managers: [any PackageManager], problems: UpdateProblems? = nil) -> Listing {
        let results = OSAllocatedUnfairLock(initialState: Listing())
        DispatchQueue.concurrentPerform(iterations: managers.count) { index in
            let manager = managers[index]
            guard let packages = try? manager.installed() else {
                results.withLock { _ = $0.unavailable.insert(manager.id) }
                problems?.listingFailed(manager.id)
                return
            }
            results.withLock { $0.packages.merge(packages, uniquingKeysWith: { first, _ in first }) }
        }
        return results.withLock { $0 }
    }
}

// MARK: - Shared parsing

extension UpdaterProcess {
    /// Runs a listing command. npm, pnpm and Yarn exit 1 to say something is outdated, so callers name the codes they accept.
    func output(_ argv: [String], _ timeout: TimeInterval, accepting codes: Set<Int32> = [0]) throws -> String {
        let result = try run(argv, timeout)
        guard codes.contains(result.exitCode) else {
            throw EngineFailure("\(Self.commandName(argv)) exited \(result.exitCode)")
        }
        return String(decoding: result.stdout, as: UTF8.self)
    }

    /// The program a command runs, skipping `/usr/bin/env` and its variable assignments.
    static func commandName(_ argv: [String]) -> String {
        let program = argv.first == "/usr/bin/env" ? argv.dropFirst().first { !$0.contains("=") } : argv.first
        return URL(fileURLWithPath: program ?? "command").lastPathComponent
    }
}

private func jsonObject(_ text: String, from manager: PackageManagerID) throws -> Any {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return [String: Any]() }
    guard let object = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) else {
        throw EngineFailure("\(manager.title) returned invalid package data.")
    }
    return object
}

private func isSymbolicLink(_ path: String) -> Bool {
    (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil
}

/// Python package names compare after PEP 503 normalization.
func normalizedPythonName(_ name: String) -> String {
    name.lowercased().replacing(/[-_.]+/, with: "-")
}

private func entries(_ installed: [InstalledPackage]) -> [ManagedPackage: InstalledPackage] {
    Dictionary(installed.map { ($0.package, $0) }, uniquingKeysWith: { first, _ in first })
}

/// `{"name": {"current": …, "latest": …}}`, the shape `npm outdated --json` and `pnpm outdated --format json` share.
private func javaScriptOffers(_ output: ProcessOutput, manager: PackageManagerID,
                              linkedPackages: () throws -> Set<String> = { [] }) throws -> [String: PackageOffer] {
    guard let rows = try? JSONSerialization.jsonObject(with: output.stdout) as? [String: Any],
          output.exitCode == 0 || (output.exitCode == 1 && !rows.isEmpty) else { throw manager.invalidListing }
    var offers: [String: PackageOffer] = [:]
    var missingCurrent = Set<String>()
    for (name, value) in rows {
        guard let fields = value as? [String: Any], let package = ManagedPackage(manager: manager, name: name),
              let latest = fields["latest"] as? String, ManagedPackage.isValidVersion(latest) else { throw manager.invalidListing }
        // npm omits "current" for some linked checkouts. Confirm the link before ignoring such a row.
        if fields["current"] == nil, let wanted = fields["wanted"] as? String, ManagedPackage.isValidVersion(wanted) {
            missingCurrent.insert(name)
            continue
        }
        guard let current = fields["current"] as? String, ManagedPackage.isValidVersion(current) else { throw manager.invalidListing }
        if latest != current {
            offers[package.offerID] = PackageOffer(version: latest, pinned: false)
        }
    }
    if !missingCurrent.isEmpty, try !missingCurrent.isSubset(of: linkedPackages()) { throw manager.invalidListing }
    return offers
}

// MARK: - JavaScript

private func globalDependencies(_ project: [String: Any], manager: PackageManagerID) throws -> [String: Any] {
    guard let dependencies = (project["dependencies"] ?? [:]) as? [String: Any] else { throw manager.invalidListing }
    if let error = project["error"] {
        // npm can describe invalid peers and still list the installed packages.
        guard manager == .npm, !dependencies.isEmpty,
              (error as? [String: Any])?["code"] as? String == "ELSPROBLEMS" else { throw manager.invalidListing }
    }
    return dependencies
}

struct NPMPackages: PackageManager {
    let executable: String
    let process: UpdaterProcess
    var id: PackageManagerID { .npm }

    private func dependencies() throws -> [String: Any] {
        // `npm ls` exits 1 for problems such as an invalid peer dependency but still prints the tree.
        let result = try process.run([executable, "ls", "--global", "--depth=0", "--json", "--long"], 180)
        guard let root = try? JSONSerialization.jsonObject(with: result.stdout) as? [String: Any],
              result.exitCode == 0 || (result.exitCode == 1 && root["dependencies"] != nil) else { throw id.invalidListing }
        return try globalDependencies(root, manager: id)
    }

    private func isLinked(_ fields: [String: Any]) -> Bool {
        fields["link"] as? Bool == true || (fields["path"] as? String).map(isSymbolicLink) == true
    }

    func installed() throws -> [ManagedPackage: InstalledPackage] {
        try entries(dependencies().compactMap { name, value -> InstalledPackage? in
            // Linked packages are local checkouts; reinstalling from the registry would replace the link.
            guard let fields = value as? [String: Any], let version = fields["version"] as? String,
                  ManagedPackage.isValidVersion(version), !isLinked(fields),
                  let package = ManagedPackage(manager: .npm, name: name) else { return nil }
            return InstalledPackage(package: package, versions: [version], pinned: false, canUpgrade: true)
        })
    }

    func outdated() async throws -> [String: PackageOffer] {
        try javaScriptOffers(process.run([executable, "outdated", "--global", "--json"], 180), manager: id) {
            Set(try dependencies().compactMap { name, value in
                guard let fields = value as? [String: Any], isLinked(fields) else { return nil }
                return name
            })
        }
    }

    func upgrade(_ package: ManagedPackage, to version: String) throws {
        _ = try process.checked([executable, "install", "--global", "\(package.name)@\(version)"], 900)
    }
}

struct PNPMPackages: PackageManager {
    let executable: String
    let process: UpdaterProcess
    var id: PackageManagerID { .pnpm }

    func installed() throws -> [ManagedPackage: InstalledPackage] {
        let text = try process.output([executable, "list", "--global", "--json"], 180)
        let object = try jsonObject(text, from: .pnpm)
        guard let projects = (object as? [[String: Any]]) ?? (object as? [String: Any]).map({ [$0] }) else {
            throw id.invalidListing
        }
        return try entries(projects.flatMap { project -> [InstalledPackage] in
            try globalDependencies(project, manager: id).compactMap { name, value in
                // Linked and local packages report `link:` or `file:` in place of a version.
                guard let fields = value as? [String: Any], let version = fields["version"] as? String,
                      ManagedPackage.isValidVersion(version), version.first?.isNumber == true,
                      let package = ManagedPackage(manager: .pnpm, name: name) else { return nil }
                return InstalledPackage(package: package, versions: [version], pinned: false, canUpgrade: true)
            }
        })
    }

    func outdated() async throws -> [String: PackageOffer] {
        try javaScriptOffers(process.run([executable, "outdated", "--global", "--format", "json"], 180), manager: id)
    }

    func upgrade(_ package: ManagedPackage, to version: String) throws {
        _ = try process.checked([executable, "add", "--global", "\(package.name)@\(version)"], 900)
    }
}

/// Yarn 1 keeps global packages in an ordinary project folder. Later Yarn releases have no global packages.
struct YarnPackages: PackageManager {
    let executable: String
    let process: UpdaterProcess
    var id: PackageManagerID { .yarn }

    /// Corepack would otherwise wait for an answer before downloading Yarn.
    private var command: [String] { ["/usr/bin/env", "COREPACK_ENABLE_DOWNLOAD_PROMPT=0", executable] }

    private func globalFolder() throws -> URL? {
        let result = try process.run(command + ["global", "dir"], 60)
        // Yarn versions without a global directory reject this command.
        if result.exitCode == 1 {
            let message = result.stderrText + String(decoding: result.stdout, as: UTF8.self)
            if message.contains("yarn global") && message.contains("have been removed") { return nil }
        }
        let path = String(decoding: result.stdout, as: UTF8.self)
            .split(whereSeparator: \.isNewline).last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        guard result.exitCode == 0, path.hasPrefix("/") else { throw id.invalidListing }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    func installed() throws -> [ManagedPackage: InstalledPackage] {
        guard let folder = try globalFolder() else { return [:] }
        let data: Data
        do { data = try Data(contentsOf: folder.appendingPathComponent("package.json")) }
        catch CocoaError.fileReadNoSuchFile { return [:] }
        catch { throw id.invalidListing }
        guard let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dependencies = (manifest["dependencies"] ?? [:]) as? [String: Any] else { throw id.invalidListing }
        return entries(dependencies.keys.compactMap { name in
            guard let package = ManagedPackage(manager: .yarn, name: name) else { return nil }
            let installed = folder.appendingPathComponent("node_modules").appendingPathComponent(name)
            guard !isSymbolicLink(installed.path),
                  let data = try? Data(contentsOf: installed.appendingPathComponent("package.json")),
                  let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let version = fields["version"] as? String, ManagedPackage.isValidVersion(version) else { return nil }
            return InstalledPackage(package: package, versions: [version], pinned: false, canUpgrade: true)
        })
    }

    func outdated() async throws -> [String: PackageOffer] {
        guard let folder = try globalFolder() else { throw EngineFailure("Yarn couldn’t find its global packages.") }
        let result = try process.run(command + ["--cwd", folder.path, "outdated", "--json"], 180)
        return try Self.offers(fromJSONLines: String(decoding: result.stdout, as: UTF8.self),
                               stderr: result.stderrText, exitCode: result.exitCode)
    }

    /// `yarn outdated --json` prints one JSON object per line; the table holds Package, Current, Wanted, Latest.
    static func offers(fromJSONLines text: String, stderr: String = "", exitCode: Int32 = 0) throws -> [String: PackageOffer] {
        let failure = PackageManagerID.yarn.invalidListing
        guard exitCode == 0 || exitCode == 1 else { throw failure }
        var offers: [String: PackageOffer] = [:]
        var seen = Set<String>()
        var unrecognized = false
        for line in (text + "\n" + stderr).split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let type = object["type"] as? String else {
                if trimmed.hasPrefix("{") || trimmed.lowercased().hasPrefix("error") { throw failure }
                if !trimmed.hasPrefix("warning ") { unrecognized = true }
                continue
            }
            if ["info", "warning", "success", "verbose", "step", "log"].contains(type) { continue }
            guard type == "table", let table = object["data"] as? [String: Any],
                  let head = table["head"] as? [String], let body = table["body"] as? [[String]],
                  Set(head).count == head.count,
                  let nameColumn = head.firstIndex(of: "Package"), let currentColumn = head.firstIndex(of: "Current"),
                  let latestColumn = head.firstIndex(of: "Latest") else { throw failure }
            for row in body {
                guard row.count > max(nameColumn, currentColumn, latestColumn),
                      let package = ManagedPackage(manager: .yarn, name: row[nameColumn]),
                      seen.insert(package.offerID).inserted,
                      ManagedPackage.isValidVersion(row[currentColumn]),
                      ManagedPackage.isValidVersion(row[latestColumn]) else { throw failure }
                let latest = row[latestColumn]
                if latest != row[currentColumn] { offers[package.offerID] = PackageOffer(version: latest, pinned: false) }
            }
        }
        if seen.isEmpty && (exitCode != 0 || unrecognized) { throw failure }
        return offers
    }

    func upgrade(_ package: ManagedPackage, to version: String) throws {
        _ = try process.checked(command + ["global", "add", "\(package.name)@\(version)"], 900)
    }
}

struct BunPackages: PackageManager {
    let executable: String
    let process: UpdaterProcess
    var id: PackageManagerID { .bun }

    func installed() throws -> [ManagedPackage: InstalledPackage] {
        Self.installed(fromTree: try process.output([executable, "pm", "ls", "--global"], 120))
    }

    /// `bun pm ls -g` prints the global folder, then one `├── name@version` line per top-level package.
    static func installed(fromTree text: String) -> [ManagedPackage: InstalledPackage] {
        entries(text.split(whereSeparator: \.isNewline).compactMap { line -> InstalledPackage? in
            guard let match = line.trimmingCharacters(in: .whitespaces).wholeMatch(of: /[├└]── (.+)@([^@\s]+)/),
                  ManagedPackage.isValidVersion(String(match.2)),
                  let package = ManagedPackage(manager: .bun, name: String(match.1)) else { return nil }
            return InstalledPackage(package: package, versions: [String(match.2)], pinned: false, canUpgrade: true)
        })
    }

    func outdated() async throws -> [String: PackageOffer] {
        Self.offers(fromTable: try process.output([executable, "outdated", "--global"], 180))
    }

    /// `bun outdated` prints a table with Package, Current, Update and Latest columns.
    static func offers(fromTable text: String) -> [String: PackageOffer] {
        var columns: [String: Int]?
        var offers: [String: PackageOffer] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let cells = line.split(whereSeparator: { $0 == "|" || $0 == "│" }).map { $0.trimmingCharacters(in: .whitespaces) }
            guard cells.count >= 3, !cells.allSatisfy({ $0.allSatisfy { "-─┼┬┴".contains($0) } }) else { continue }
            if columns == nil {
                if cells.contains("Package") && cells.contains("Latest") {
                    columns = Dictionary(cells.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
                }
                continue
            }
            guard let columns, let nameColumn = columns["Package"], let currentColumn = columns["Current"],
                  let latestColumn = columns["Latest"], cells.count > max(nameColumn, currentColumn, latestColumn) else { continue }
            // Workspace output can append the dependency type, as in "name (dev)".
            let name = String(cells[nameColumn].split(separator: " ").first ?? "")
            let latest = cells[latestColumn]
            guard latest != cells[currentColumn], ManagedPackage.isValidVersion(latest),
                  let package = ManagedPackage(manager: .bun, name: name) else { continue }
            offers[package.offerID] = PackageOffer(version: latest, pinned: false)
        }
        return offers
    }

    func upgrade(_ package: ManagedPackage, to version: String) throws {
        _ = try process.checked([executable, "add", "--global", "\(package.name)@\(version)"], 900)
    }
}

// MARK: - Python

struct UVTools: PackageManager {
    let executable: String
    let process: UpdaterProcess
    var id: PackageManagerID { .uv }
    var installsExactVersion: Bool { false }

    func installed() throws -> [ManagedPackage: InstalledPackage] {
        Self.installed(fromList: try process.output([executable, "tool", "list", "--show-version-specifiers"], 60))
    }

    /// `uv tool list` prints `name vVERSION [required: SPEC]` for each tool and `- command` for its executables.
    static func installed(fromList text: String) -> [ManagedPackage: InstalledPackage] {
        entries(text.split(whereSeparator: \.isNewline).compactMap { line -> InstalledPackage? in
            guard let match = line.wholeMatch(of: /(\S+) v(\S+)(?: \[required: ([^\]]*)\])?.*/),
                  ManagedPackage.isValidVersion(String(match.2)),
                  let package = ManagedPackage(manager: .uv, name: String(match.1)) else { return nil }
            let requirement = match.3.map(String.init) ?? ""
            // `uv tool upgrade` keeps the requirement the tool was installed with. Lower bounds don't stop it.
            let bounded = requirement.split(separator: ",").contains { !$0.trimmingCharacters(in: .whitespaces).hasPrefix(">") }
            return InstalledPackage(package: package, versions: [String(match.2)], pinned: false, canUpgrade: !bounded,
                                    note: bounded ? "Installed with the requirement \(requirement). Update it in Terminal." : "")
        })
    }

    func outdated() async throws -> [String: PackageOffer] {
        let packages = try installed().keys
        guard !packages.isEmpty else { return [:] }
        let directory = try process.checked([executable, "tool", "dir"], 30).trimmingCharacters(in: .whitespacesAndNewlines)
        guard directory.hasPrefix("/") else { throw EngineFailure("uv couldn’t find its tools.") }
        var offers: [String: PackageOffer] = [:]
        for package in packages.sorted(by: { $0.name < $1.name }) {
            try Task.checkCancellation()
            let environment = URL(fileURLWithPath: directory).appendingPathComponent(package.name).path
            let text = try process.checked([executable, "pip", "list", "--outdated", "--format", "json", "--python", environment], 120)
            if let offer = pipOffer(text, for: package) { offers[package.offerID] = offer }
        }
        return offers
    }

    func upgrade(_ package: ManagedPackage, to version: String) throws {
        _ = try process.checked([executable, "tool", "upgrade", package.name], 900)
    }
}

/// `pip list --outdated --format json`: `[{"name": …, "version": …, "latest_version": …}]` for one environment.
func pipOffer(_ text: String, for package: ManagedPackage) -> PackageOffer? {
    guard let rows = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]] else { return nil }
    let name = normalizedPythonName(package.name)
    guard let row = rows.first(where: { ($0["name"] as? String).map(normalizedPythonName) == name }),
          let latest = row["latest_version"] as? String, latest != row["version"] as? String,
          ManagedPackage.isValidVersion(latest) else { return nil }
    return PackageOffer(version: latest, pinned: false)
}

struct PipxApps: PackageManager {
    let executable: String
    let process: UpdaterProcess
    var id: PackageManagerID { .pipx }
    var installsExactVersion: Bool { false }

    func installed() throws -> [ManagedPackage: InstalledPackage] {
        try Self.installed(fromJSON: process.output([executable, "list", "--json"], 120))
    }

    static func installed(fromJSON text: String) throws -> [ManagedPackage: InstalledPackage] {
        guard let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let venvs = root["venvs"] as? [String: Any] else { throw PackageManagerID.pipx.invalidListing }
        return entries(venvs.compactMap { venv, value -> InstalledPackage? in
            guard let metadata = (value as? [String: Any])?["metadata"] as? [String: Any],
                  let main = metadata["main_package"] as? [String: Any],
                  let version = main["package_version"] as? String, ManagedPackage.isValidVersion(version),
                  let package = ManagedPackage(manager: .pipx, name: venv) else { return nil }
            let pinned = main["pinned"] as? Bool == true || metadata["pinned"] as? Bool == true
            // Apps installed from a URL, a path or a version specifier don't follow the index on upgrade.
            let source = (main["package_or_url"] as? String) ?? venv
            let fromIndex = normalizedPythonName(source) == normalizedPythonName((main["package"] as? String) ?? venv)
            return InstalledPackage(package: package, versions: [version], pinned: pinned, canUpgrade: fromIndex,
                                    note: fromIndex ? "" : "Installed from \(source). Update it in Terminal.")
        })
    }

    func outdated() async throws -> [String: PackageOffer] {
        var offers: [String: PackageOffer] = [:]
        for installed in try installed().values.sorted(by: { $0.package.name < $1.package.name }) {
            try Task.checkCancellation()
            let package = installed.package
            let text = try process.checked([executable, "runpip", package.name, "list", "--outdated", "--format", "json",
                                            "--disable-pip-version-check"], 120)
            if let offer = pipOffer(text, for: package) {
                offers[package.offerID] = PackageOffer(version: offer.version, pinned: installed.pinned)
            }
        }
        return offers
    }

    func upgrade(_ package: ManagedPackage, to version: String) throws {
        _ = try process.checked([executable, "upgrade", package.name], 900)
    }
}

// MARK: - Rust, Go and PHP

struct CargoCrates: PackageManager {
    let executable: String
    let process: UpdaterProcess
    /// Looks up the newest published version of a crate. Tests replace it.
    var latestVersion: @Sendable (String) async -> String? = CargoCrates.sparseIndexVersion
    var id: PackageManagerID { .cargo }

    func installed() throws -> [ManagedPackage: InstalledPackage] {
        Self.installed(fromList: try process.output([executable, "install", "--list"], 60))
    }

    /// `cargo install --list` prints `name vVERSION:` for crates.io installs and adds `(source)` for git or path installs.
    static func installed(fromList text: String) -> [ManagedPackage: InstalledPackage] {
        entries(text.split(whereSeparator: \.isNewline).compactMap { line -> InstalledPackage? in
            guard !line.hasPrefix(" "), let match = line.wholeMatch(of: /(\S+) v(\S+?)(?: \((.+)\))?:/),
                  ManagedPackage.isValidVersion(String(match.2)),
                  let package = ManagedPackage(manager: .cargo, name: String(match.1)) else { return nil }
            let source = match.3.map(String.init)
            return InstalledPackage(package: package, versions: [String(match.2)], pinned: false, canUpgrade: source == nil,
                                    note: source.map { "Installed from \($0). Update it in Terminal." } ?? "")
        })
    }

    func outdated() async throws -> [String: PackageOffer] {
        var offers: [String: PackageOffer] = [:]
        for installed in try installed().values where installed.canUpgrade {
            try Task.checkCancellation()
            guard let version = installed.versions.first, let latest = await latestVersion(installed.package.name),
                  ReleaseRepository.compare(latest, installed: version) == .orderedDescending else { continue }
            offers[installed.package.offerID] = PackageOffer(version: latest, pinned: false)
        }
        return offers
    }

    func upgrade(_ package: ManagedPackage, to version: String) throws {
        // Builds from source, which can take a while for large crates.
        _ = try process.checked([executable, "install", "--locked", "\(package.name)@\(version)"], 3600)
    }

    /// The crates.io sparse index lists one JSON object per published version.
    static func sparseIndexVersion(_ name: String) async -> String? {
        let lowered = name.lowercased()
        let prefix = switch lowered.count {
        case 1: "1"
        case 2: "2"
        case 3: "3/" + String(lowered.prefix(1))
        default: String(lowered.prefix(2)) + "/" + String(lowered.dropFirst(2).prefix(2))
        }
        guard let url = URL(string: "https://index.crates.io/\(prefix)/\(lowered)") else { return nil }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return newestStableVersion(inIndex: String(decoding: data, as: UTF8.self))
    }

    static func newestStableVersion(inIndex text: String) -> String? {
        text.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            guard let entry = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  entry["yanked"] as? Bool != true, let version = entry["vers"] as? String,
                  !version.contains("-"), ManagedPackage.isValidVersion(version) else { return nil }
            return version
        }.max { ReleaseRepository.compare($0, installed: $1) == .orderedAscending }
    }
}

/// Programs built with `go install` record their package and module in the binary.
struct GoPrograms: PackageManager {
    let executable: String
    let process: UpdaterProcess
    var id: PackageManagerID { .go }

    struct Program {
        let installed: InstalledPackage
        let module: String
    }

    func programs() throws -> [Program] {
        let lines = try process.checked([executable, "env", "GOBIN", "GOPATH"], 30)
            .split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        let gobin = lines.first ?? ""
        let gopath = lines.dropFirst().first?.split(separator: ":").first.map(String.init) ?? ""
        let directory = gobin.isEmpty ? (gopath.isEmpty ? "" : gopath + "/bin") : gobin
        var isDirectory: ObjCBool = false
        guard directory.hasPrefix("/"), FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory),
              isDirectory.boolValue else { return [] }
        // Files that aren't Go programs make `go version` exit 1 after it prints the rest.
        return Self.programs(fromVersionOutput: try process.output([executable, "version", "-m", directory], 60, accepting: [0, 1]))
    }

    /// `go version -m DIR` prints `FILE: goVERSION`, then tab-separated `path` and `mod` lines for each program.
    static func programs(fromVersionOutput text: String) -> [Program] {
        var programs: [Program] = []
        var path: String?
        func add(module: String, version: String) {
            guard let path, let package = ManagedPackage(manager: .go, name: path),
                  ManagedPackage.isValidName(module, for: .go) else { return }
            let devel = version == "(devel)"
            guard devel || ManagedPackage.isValidVersion(version) else { return }
            programs.append(Program(installed: InstalledPackage(package: package, versions: [version], pinned: false, canUpgrade: !devel,
                                                                note: devel ? "Built from a local checkout. Update it in Terminal." : ""),
                                    module: module))
        }
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "\t").map { $0.trimmingCharacters(in: .whitespaces) }
            if !line.hasPrefix("\t") {
                path = nil
            } else if fields.count >= 2, fields[0] == "path" {
                path = fields[1]
            } else if fields.count >= 3, fields[0] == "mod" {
                add(module: fields[1], version: fields[2])
                path = nil
            }
        }
        return programs
    }

    func installed() throws -> [ManagedPackage: InstalledPackage] {
        entries(try programs().map(\.installed))
    }

    func outdated() async throws -> [String: PackageOffer] {
        var latest: [String: String] = [:]
        var offers: [String: PackageOffer] = [:]
        for program in try programs() where program.installed.canUpgrade {
            try Task.checkCancellation()
            if latest[program.module] == nil {
                let text = (try? process.checked([executable, "list", "-m", "-json", program.module + "@latest"], 120)) ?? ""
                let fields = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
                latest[program.module] = fields?["Version"] as? String ?? ""
            }
            guard let version = latest[program.module], ManagedPackage.isValidVersion(version),
                  let current = program.installed.versions.first,
                  ReleaseRepository.compare(version, installed: current) == .orderedDescending else { continue }
            offers[program.installed.package.offerID] = PackageOffer(version: version, pinned: false)
        }
        return offers
    }

    func upgrade(_ package: ManagedPackage, to version: String) throws {
        _ = try process.checked([executable, "install", "\(package.name)@\(version)"], 1800)
    }
}

struct ComposerPackages: PackageManager {
    let executable: String
    let process: UpdaterProcess
    var id: PackageManagerID { .composer }
    var installsExactVersion: Bool { false }

    private var command: [String] { ["/usr/bin/env", "COMPOSER_NO_INTERACTION=1", executable, "global"] }

    func installed() throws -> [ManagedPackage: InstalledPackage] {
        // Composer exits 1 when there is no global composer.json yet, which means nothing is installed.
        let result = try process.run(command + ["show", "--direct", "--format=json"], 120)
        if result.exitCode == 1, result.stderrText.contains("could not find a composer.json") { return [:] }
        guard result.exitCode == 0,
              let root = try? JSONSerialization.jsonObject(with: result.stdout) as? [String: Any],
              let rows = root["installed"] as? [[String: Any]] else { throw id.invalidListing }
        return entries(rows.compactMap { row in
            guard let name = row["name"] as? String, let version = row["version"] as? String,
                  ManagedPackage.isValidVersion(version),
                  let package = ManagedPackage(manager: .composer, name: name) else { return nil }
            return InstalledPackage(package: package, versions: [version], pinned: false, canUpgrade: true)
        })
    }

    func outdated() async throws -> [String: PackageOffer] {
        let text = try process.checked(command + ["outdated", "--direct", "--format=json"], 180)
        guard let root = try jsonObject(text, from: .composer) as? [String: Any] else {
            throw EngineFailure("Composer returned invalid package data.")
        }
        return Dictionary((root["installed"] as? [[String: Any]] ?? []).compactMap { row -> (String, PackageOffer)? in
            guard let name = row["name"] as? String, let latest = row["latest"] as? String,
                  latest != row["version"] as? String, ManagedPackage.isValidVersion(latest),
                  let package = ManagedPackage(manager: .composer, name: name) else { return nil }
            // A major release outside the constraint in composer.json needs that constraint changed first.
            let status = row["latest-status"] as? String
            return (package.offerID, PackageOffer(version: latest, pinned: false, installable: status != "update-possible"))
        }, uniquingKeysWith: { first, _ in first })
    }

    func upgrade(_ package: ManagedPackage, to version: String) throws {
        _ = try process.checked(command + ["update", package.name, "--with-dependencies"], 900)
    }
}

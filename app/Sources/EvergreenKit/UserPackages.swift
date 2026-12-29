import Foundation

/// Preserve manager ownership, reject unparseable output, and never guess which of two
/// installations of the same tool the user meant to update.
struct PackageListing {
    let manager: PackageManagerID
    private(set) var installed: [ManagedPackage: InstalledPackage] = [:]
    private(set) var offers: [String: PackageOffer] = [:]

    init(_ manager: PackageManagerID) { self.manager = manager }

    mutating func add(_ name: String, version: String, pinned: Bool = false, manual: String = "") {
        guard let package = ManagedPackage(manager: manager, name: name), ManagedPackage.isValidVersion(version) else { return }
        if let previous = installed[package] {
            let versions = Set(previous.versions + [version]).sorted()
            installed[package] = InstalledPackage(package: package, versions: versions, pinned: previous.pinned || pinned,
                                                  canUpgrade: false, note: "Multiple installations. Update in Terminal.")
        } else {
            installed[package] = InstalledPackage(package: package, versions: [version], pinned: pinned,
                                                  canUpgrade: !pinned && manual.isEmpty, note: manual)
        }
    }

    mutating func offer(_ name: String, current: String, latest: String) throws {
        guard let package = ManagedPackage(manager: manager, name: name) else { return }
        guard ManagedPackage.isValidVersion(current), ManagedPackage.isValidVersion(latest) else {
            throw manager.invalidListing
        }
        // MacPorts also requests same-version rebuilds after an OS or architecture change.
        guard current != latest || manager == .macports else { return }
        guard offers[package.offerID] == nil else { throw manager.invalidListing }
        offers[package.offerID] = PackageOffer(version: latest, pinned: false)
    }
}

extension PackageManagerID {
    var invalidListing: EngineFailure { EngineFailure("\(title) returned invalid package data.") }

    func decode<T: Decodable>(_ type: T.Type, _ text: String) throws -> T {
        guard let result = try? JSONDecoder().decode(type, from: Data(text.utf8)) else { throw invalidListing }
        return result
    }
}

/// pip 22.2+ records direct, explicit installs in its inspection report. A direct_url
/// entry includes editable, local, Git and wheel URL installs that must stay on their source.
struct PipUserPackages: PackageManager {
    let executable: String
    let process: UpdaterProcess
    var id: PackageManagerID { .pip }
    private var command: [String] { [executable, "--disable-pip-version-check", "--no-input", "--no-cache-dir"] }

    private struct Report: Decodable {
        struct Distribution: Decodable {
            struct Metadata: Decodable { let name, version: String }
            struct Source: Decodable {}
            let metadata: Metadata
            let installer: String?
            let requested: Bool?
            let direct_url: Source?
            var eligible: Bool { installer == "pip" && requested == true && direct_url == nil }
        }
        let installed: [Distribution]
    }

    private func distributions() throws -> [Report.Distribution] {
        let text = try process.checked(command + ["inspect", "--user"], 60)
        return try id.decode(Report.self, text).installed
    }

    func installed() throws -> [ManagedPackage: InstalledPackage] {
        var result = PackageListing(id)
        for row in try distributions() where row.eligible {
            result.add(normalizedPythonName(row.metadata.name), version: row.metadata.version)
        }
        return result.installed
    }

    func outdated() async throws -> [String: PackageOffer] {
        struct Row: Decodable { let name, version, latest_version: String }
        // Avoid sending the names of local or VCS installs to a registry.
        let excluded = try distributions().filter { !$0.eligible }.map { "--exclude=" + $0.metadata.name }
        let response = try process.run(command + ["list", "--user", "--outdated", "--exclude-editable", "--format=json"] + excluded, 180)
        // pip can exit successfully with an empty list on a network failure.
        guard response.exitCode == 0, !response.stderrText.contains("WARNING: Retrying"),
              !response.stderrText.contains("Could not fetch URL") else { throw EngineFailure("pip couldn’t check its index.") }
        var result = PackageListing(id)
        for row in try id.decode([Row].self, String(decoding: response.stdout, as: UTF8.self)) {
            try result.offer(normalizedPythonName(row.name), current: row.version, latest: row.latest_version)
        }
        return result.offers
    }

    func upgrade(_ package: ManagedPackage, to version: String) throws {
        // pip also takes install arguments from its config files and PIP_* variables.
        // Reject extra targets and overrides while retaining private index settings.
        let config = try process.checked(command + ["config", "list"], 30)
        let unsafe: Set<String> = ["requirement", "editable", "group", "target", "root", "prefix",
                                   "python", "break-system-packages", "ignore-installed", "force-reinstall"]
        for line in config.split(whereSeparator: \.isNewline) {
            let key = line.prefix { $0 != "=" }.lowercased().replacingOccurrences(of: "_", with: "-")
            guard let option = key.split(separator: ".").last, !unsafe.contains(String(option)) else {
                throw EngineFailure("pip settings could change the install scope. Update this package in Terminal.")
            }
        }
        _ = try process.checked(command + ["install", "--user", "--upgrade", "\(package.name)==\(version)"], 900)
    }
}

/// Use the active Ruby's user gem directory for both discovery and installation.
/// The system Ruby and Homebrew Ruby also expose bundled gems in an otherwise empty tree.
struct UserGems: PackageManager {
    let executable: String
    let process: UpdaterProcess
    var id: PackageManagerID { .gem }

    private func command() throws -> [String] {
        let environment = try process.checked([executable, "env"], 30)
        let prefix = "- USER INSTALLATION DIRECTORY: "
        guard let line = environment.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) })
            .first(where: { $0.hasPrefix(prefix) }) else { throw id.invalidListing }
        let home = String(line.dropFirst(prefix.count))
        let user = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
        guard home.hasPrefix("/"), !home.contains(":"),
              URL(fileURLWithPath: home).resolvingSymlinksInPath().path.hasPrefix(user + "/") else { throw id.invalidListing }
        return ["/usr/bin/env", "GEM_HOME=\(home)", "GEM_PATH=\(home)", executable]
    }

    func installed() throws -> [ManagedPackage: InstalledPackage] {
        let text = try process.checked(command() + ["list", "--local"], 60)
        var result = PackageListing(id)
        for row in text.split(whereSeparator: \.isNewline) {
            guard let match = row.wholeMatch(of: /(\S+) \((.+)\)/) else { throw id.invalidListing }
            // RubyGems lists the newest version first, optionally followed by platform and old versions.
            guard let entry = match.2.split(separator: ",").first, !entry.hasPrefix("default:"),
                  let version = entry.split(separator: " ").first else { continue }
            result.add(String(match.1), version: String(version))
        }
        return result.installed
    }

    func outdated() async throws -> [String: PackageOffer] {
        let output = try process.run(command() + ["outdated"], 180)
        guard output.exitCode == 0, !output.stderrText.contains("ERROR:") else { throw id.invalidListing }
        var result = PackageListing(id)
        for row in String(decoding: output.stdout, as: UTF8.self).split(whereSeparator: \.isNewline) {
            guard let match = row.wholeMatch(of: /(\S+) \((\S+) < (\S+)\)/) else { throw id.invalidListing }
            try result.offer(String(match.1), current: String(match.2), latest: String(match.3))
        }
        return result.offers
    }

    func upgrade(_ package: ManagedPackage, to version: String) throws {
        _ = try process.checked(command() + ["install", "--user-install", "--no-document", "--remote",
                                             package.name, "--version", version], 1800)
    }
}

struct UserRocks: PackageManager {
    let executable: String
    let process: UpdaterProcess
    var id: PackageManagerID { .luarocks }
    private var command: [String] {
        [executable, "--tree", FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".luarocks").path]
    }

    func installed() throws -> [ManagedPackage: InstalledPackage] {
        let text = try process.checked(command + ["list", "--porcelain"], 60)
        var result = PackageListing(id)
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count >= 4 else { throw id.invalidListing }
            guard fields[2] == "installed", fields.count == 4 || fields[4].isEmpty else { continue }
            result.add(String(fields[0]), version: String(fields[1]))
        }
        return result.installed
    }

    func outdated() async throws -> [String: PackageOffer] {
        let response = try process.run(command + ["list", "--outdated", "--porcelain"], 180)
        guard response.exitCode == 0, !response.stderrText.contains("Failed searching") else { throw id.invalidListing }
        var result = PackageListing(id)
        for line in String(decoding: response.stdout, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "\t")
            guard fields.count >= 4 else { throw id.invalidListing }
            try result.offer(String(fields[0]), current: String(fields[1]), latest: String(fields[2]))
        }
        return result.offers
    }

    func upgrade(_ package: ManagedPackage, to version: String) throws {
        _ = try process.checked(command + ["install", package.name, version], 900)
    }
}

/// Only active versions are part of the current MacPorts installation. An upgrade can
/// require administrator access, rebuild dependencies and change variants. Leave it to Terminal.
struct MacPorts: PackageManager {
    let executable: String
    let process: UpdaterProcess
    var id: PackageManagerID { .macports }

    func installed() throws -> [ManagedPackage: InstalledPackage] {
        let text = try process.checked([executable, "-q", "installed", "active"], 120)
        var result = PackageListing(id)
        for row in text.split(whereSeparator: \.isNewline) {
            guard let match = row.wholeMatch(of: /\s*(\S+) @(\S+)\s+\(active\)\s*/) else { throw id.invalidListing }
            result.add(String(match.1), version: String(match.2), manual: "Update this port in Terminal with MacPorts.")
        }
        return result.installed
    }

    func outdated() async throws -> [String: PackageOffer] {
        let text = try process.checked([executable, "-q", "outdated"], 180)
        var result = PackageListing(id)
        for line in text.split(whereSeparator: \.isNewline) {
            guard let match = line.wholeMatch(of: /\s*(\S+)\s+(\S+)\s+<\s+(\S+).*/) else { throw id.invalidListing }
            try result.offer(String(match.1), current: String(match.2), latest: String(match.3))
        }
        return result.offers
    }

    func upgrade(_ package: ManagedPackage, to version: String) throws {
        throw EngineFailure("Update this port in Terminal with MacPorts.")
    }
}

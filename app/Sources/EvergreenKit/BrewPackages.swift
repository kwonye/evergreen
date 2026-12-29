import Foundation

struct BrewPackages: PackageManager {
    let executable: String
    let process: UpdaterProcess
    var id: PackageManagerID { .homebrew }

    func installed() throws -> [ManagedPackage: InstalledPackage] {
        let data = try json(["info", "--json=v2", "--installed"])
        let formulae = try rows(data, for: "formulae").compactMap { row -> InstalledPackage? in
            guard let name = (row["full_name"] ?? row["name"]) as? String,
                  let package = ManagedPackage(name: name, kind: .formula),
                  let versions = row["installed"] as? [[String: Any]] else { return nil }
            let pinned = row["pinned"] as? Bool == true
            return InstalledPackage(package: package, versions: versions.compactMap { $0["version"] as? String }.sorted(),
                                    pinned: pinned, canUpgrade: true)
        }
        let casks = try rows(data, for: "casks").compactMap { row -> InstalledPackage? in
            guard let name = (row["full_token"] ?? row["token"]) as? String,
                  let package = ManagedPackage(name: name, kind: .cask), let version = row["installed"] as? String else { return nil }
            let artifacts = (row["artifacts"] as? [[String: Any]]) ?? []
            let canUpgrade = Self.isStandalone(artifacts, token: name)
            return InstalledPackage(package: package, versions: [version], pinned: row["pinned"] as? Bool == true,
                                    canUpgrade: canUpgrade)
        }
        return Dictionary((formulae + casks).filter { !$0.versions.isEmpty }.map { ($0.package, $0) },
                          uniquingKeysWith: { first, _ in first })
    }

    private static func isStandalone(_ artifacts: [[String: Any]], token: String) -> Bool {
        let files = ["binary", "font", "manpage", "bash_completion", "zsh_completion", "fish_completion"]
        let hasBinary = artifacts.contains { $0["binary"] != nil }
        guard artifacts.contains(where: { $0.keys.contains(where: files.contains) }),
              let name = token.split(separator: "/").last else { return false }
        return artifacts.allSatisfy { artifact in
            let keys = artifact.keys.filter { $0 != "target" }
            guard keys.count == 1, let key = keys.first else { return false }
            switch key {
            case "generate_completions_from_executable": return hasBinary
            case "artifact":
                // Allow command-line payloads under the package's own share directory.
                guard hasBinary, let target = artifact["target"] as? String,
                      (target as NSString).standardizingPath == target,
                      !target.lowercased().contains(".app") else { return false }
                return ["/opt/homebrew", "/usr/local"].contains { target.hasPrefix("\($0)/share/\(name)/") }
            case "postflight_steps":
                guard hasBinary, let groups = artifact[key] as? [[String: Any]], !groups.isEmpty else { return false }
                return groups.allSatisfy { group in
                    guard let steps = group["steps"] as? [[String: Any]], !steps.isEmpty else { return false }
                    return steps.allSatisfy { step in
                        guard step["type"] as? String == "set_permissions", step["permissions"] as? String == "0755",
                              let paths = step["paths"] as? [[String: String]], !paths.isEmpty else { return false }
                        return paths.allSatisfy { $0["base"] == "staged_path" && $0["path"] == String(name) }
                    }
                }
            default: return files.contains(key) || key == "zap"
            }
        }
    }

    func freshOffers() async throws -> [String: PackageOffer] {
        // Request current API metadata while preserving Homebrew’s normal tap update policy.
        try offers(environment: ["/usr/bin/env", "HOMEBREW_FORCE_API_AUTO_UPDATE=1", "HOMEBREW_API_AUTO_UPDATE_SECS=0"])
    }

    func outdated() async throws -> [String: PackageOffer] {
        try offers(environment: [])
    }

    private func offers(environment: [String]) throws -> [String: PackageOffer] {
        let data = try json(["outdated", "--json=v2"], environment: environment)
        let lists: [(ManagedPackage.Kind, [[String: Any]])] = [
            (.formula, try rows(data, for: "formulae")), (.cask, try rows(data, for: "casks")),
        ]
        return Dictionary(lists.flatMap { kind, entries in
            entries.compactMap { row -> (String, PackageOffer)? in
                guard let name = row["name"] as? String, let package = ManagedPackage(name: name, kind: kind),
                      let version = row["current_version"] as? String, !version.isEmpty else { return nil }
                return (package.offerID, PackageOffer(version: version, pinned: row["pinned"] as? Bool == true))
            }
        }, uniquingKeysWith: { first, _ in first })
    }

    /// Homebrew installs its newest version, which is the version `outdated` offered.
    func upgrade(_ package: ManagedPackage, to version: String) throws {
        try upgrade(package)
    }

    func upgrade(_ package: ManagedPackage) throws {
        let flags = package.kind == .cask ? ["--no-quit"] : []
        let command = ["/usr/bin/env", "HOMEBREW_NO_ASK=1", "HOMEBREW_NO_AUTO_UPDATE=1", executable, "upgrade", package.flag]
        _ = try process.checked(command + flags + [package.name], 900)
    }

    private func json(_ arguments: [String], environment: [String] = []) throws -> [String: Any] {
        let output = try process.checked(environment + [executable] + arguments, 180)
        guard let decoded = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any] else {
            throw EngineFailure("Homebrew returned invalid package data.")
        }
        return decoded
    }

    private func rows(_ data: [String: Any], for key: String) throws -> [[String: Any]] {
        guard let entries = data[key] as? [[String: Any]] else {
            throw EngineFailure("Homebrew returned an incomplete package list.")
        }
        return entries
    }
}

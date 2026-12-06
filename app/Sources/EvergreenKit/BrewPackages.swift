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
            let standalone = ["binary", "font", "manpage", "bash_completion", "zsh_completion", "fish_completion", "zap"]
            let canUpgrade = !artifacts.isEmpty && artifacts.allSatisfy { artifact in
                artifact.keys.allSatisfy { standalone.contains($0) || $0 == "target" }
            }
            return InstalledPackage(package: package, versions: [version], pinned: row["pinned"] as? Bool == true,
                                    canUpgrade: canUpgrade)
        }
        return Dictionary((formulae + casks).filter { !$0.versions.isEmpty }.map { ($0.package, $0) },
                          uniquingKeysWith: { first, _ in first })
    }

    func outdated() async throws -> [String: PackageOffer] {
        let data = try json(["outdated", "--json=v2"])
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

    private func json(_ arguments: [String]) throws -> [String: Any] {
        let output = try process.checked([executable] + arguments, 180)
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

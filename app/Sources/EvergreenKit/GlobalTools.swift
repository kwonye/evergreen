import Foundation

/// Volta's default toolchain owns the package. npm provides registry metadata only.
struct VoltaPackages: PackageManager {
    let executable: String
    let process: UpdaterProcess
    var id: PackageManagerID { .volta }

    func installed() throws -> [ManagedPackage: InstalledPackage] {
        let text = try process.checked([executable, "list", "--default", "--format", "plain", "all"], 60)
        var result = PackageListing(id)
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("runtime ") || line.hasPrefix("package-manager ") { continue }
            guard line.hasPrefix("package ") else { throw id.invalidListing }
            guard line.hasSuffix(" (default)") else { continue }
            guard let match = line.wholeMatch(of: /package (\S+)@(\S+) .+ \(default\)/) else { throw id.invalidListing }
            // These selectors install toolchains, even if a package happens to have the same name.
            guard !["node", "npm", "yarn", "pnpm"].contains(String(match.1)) else { continue }
            result.add(String(match.1), version: String(match.2))
        }
        return result.installed
    }

    func outdated() async throws -> [String: PackageOffer] {
        guard let npm = process.executable(named: "npm") else { throw EngineFailure("Volta needs npm to check for updates.") }
        var result = PackageListing(id)
        for (package, entry) in try installed() where entry.canUpgrade {
            try Task.checkCancellation()
            let text = try process.checked([npm, "view", "\(package.name)@latest", "version", "--json", "--global", "--prefer-online"], 60)
            let latest = try id.decode(String.self, text)
            guard ReleaseRepository.compare(latest, installed: entry.version) == .orderedDescending else { continue }
            try result.offer(package.name, current: entry.version, latest: latest)
        }
        return result.offers
    }

    func upgrade(_ package: ManagedPackage, to version: String) throws {
        _ = try process.checked([executable, "install", "\(package.name)@\(version)"], 900)
    }
}

/// Constrain both checks and upgrades to a single, user-configured global version.
/// An exact request is a pin. Leave system configs, links and multi-version tools alone.
struct MiseTools: PackageManager {
    let executable: String
    let process: UpdaterProcess
    var id: PackageManagerID { .mise }
    var installsExactVersion: Bool { false }

    private struct Tool: Decodable {
        struct Source: Decodable { let path: String? }
        let version: String
        let requested_version, symlinked_to: String?
        let source: Source?
        let active, installed: Bool
    }

    func installed() throws -> [ManagedPackage: InstalledPackage] {
        let text = try process.checked([executable, "ls", "--global", "--json"], 60)
        let tools = try id.decode([String: [Tool]].self, text)
        var result = PackageListing(id)
        let home = FileManager.default.homeDirectoryForCurrentUser.path + "/"
        for (name, versions) in tools {
            guard versions.count == 1, let tool = versions.first, tool.active, tool.installed, tool.symlinked_to == nil,
                  let request = tool.requested_version, !request.isEmpty, request != "system",
                  let path = tool.source?.path, URL(fileURLWithPath: path).standardizedFileURL.path.hasPrefix(home) else { continue }
            result.add(name, version: tool.version, pinned: request == tool.version)
        }
        return result.installed
    }

    func outdated() async throws -> [String: PackageOffer] {
        struct Row: Decodable { let current, latest: String? }
        let response = try process.run([executable, "outdated", "--global", "--json"], 180)
        // A partial backend failure may still return a successful, empty JSON object.
        guard response.exitCode == 0, !response.stderrText.localizedCaseInsensitiveContains("could not check"),
              !response.stderrText.localizedCaseInsensitiveContains("failed to fetch") else { throw id.invalidListing }
        let text = String(decoding: response.stdout, as: UTF8.self)
        var result = PackageListing(id)
        for (name, row) in try id.decode([String: Row].self, text) {
            guard let current = row.current, let latest = row.latest else { continue }
            try result.offer(name, current: current, latest: latest)
        }
        return result.offers
    }

    func upgrade(_ package: ManagedPackage, to version: String) throws {
        _ = try process.checked([executable, "upgrade", "--global", "--no-prune", package.name], 1800)
    }
}

/// Use the SDK's configured NuGet sources. Never substitute the public search
/// service for a user's private feed or pick between ambiguous matches.
struct DotnetTools: PackageManager {
    let executable: String
    let process: UpdaterProcess
    var id: PackageManagerID { .dotnet }
    private var command: [String] {
        ["/usr/bin/env", "DOTNET_CLI_TELEMETRY_OPTOUT=1", "DOTNET_NOLOGO=1", "DOTNET_CLI_UI_LANGUAGE=en",
         "DOTNET_GENERATE_ASPNET_CERTIFICATE=0", "DOTNET_ADD_GLOBAL_TOOLS_TO_PATH=0", executable]
    }

    func installed() throws -> [ManagedPackage: InstalledPackage] {
        // Runtime-only installations also ship the dotnet executable.
        let sdks = try process.checked(command + ["--list-sdks"], 30)
        guard !sdks.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [:] }
        let text = try process.checked(command + ["tool", "list", "--global"], 60)
        let lines = text.split(whereSeparator: \.isNewline)
        guard let separator = lines.firstIndex(where: { $0.hasPrefix("---") }) else { throw id.invalidListing }
        var result = PackageListing(id)
        for line in lines.suffix(from: separator + 1) {
            let columns = line.split(whereSeparator: \.isWhitespace)
            guard columns.count >= 2 else { throw id.invalidListing }
            result.add(columns[0].lowercased(), version: String(columns[1]))
        }
        return result.installed
    }

    func outdated() async throws -> [String: PackageOffer] {
        struct Search: Decodable {
            struct Source: Decodable {
                struct Hit: Decodable { let id, latestVersion: String }
                let packages: [Hit]
            }
            let searchResult: [Source]
        }
        // Search sends the query to every enabled feed. With mixed feeds a private
        // tool name could be sent to a public index, even when only one feed matches.
        let sources = try process.checked(command + ["nuget", "list", "source", "--format", "Short"], 30)
        let enabled = sources.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("E ") }
        guard enabled.count == 1 else { throw EngineFailure("Checking .NET tools requires a single enabled NuGet source.") }
        var result = PackageListing(id)
        for (package, entry) in try installed() where entry.canUpgrade {
            try Task.checkCancellation()
            let text = try process.checked(command + ["package", "search", package.name, "--format", "json"], 90)
            let search = try id.decode(Search.self, text)
            let matches = search.searchResult.flatMap(\.packages).filter { $0.id.lowercased() == package.name }
            guard matches.count == 1, let latest = matches.first?.latestVersion else { throw id.invalidListing }
            guard ReleaseRepository.compare(latest, installed: entry.version) == .orderedDescending else { continue }
            try result.offer(package.name, current: entry.version, latest: latest)
        }
        return result.offers
    }

    func upgrade(_ package: ManagedPackage, to version: String) throws {
        _ = try process.checked(command + ["tool", "update", "--global", package.name, "--version", version], 900)
    }
}

/// Keep the owner/repository identity through preflight and post-install verification.
/// gh itself handles extension pins, the configured host and binary versus Git installs.
struct GitHubExtensions: PackageManager {
    let executable: String
    let process: UpdaterProcess
    var id: PackageManagerID { .gh }
    var extensionDirectory: URL = {
        let env = ProcessInfo.processInfo.environment
        let home = env["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
        let root = env["XDG_DATA_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? home + "/.local/share"
        return URL(fileURLWithPath: root).appendingPathComponent("gh/extensions")
    }()

    private var command: [String] {
        ["/usr/bin/env", "GH_PROMPT_DISABLED=1", "GH_NO_UPDATE_NOTIFIER=1", executable, "extension"]
    }

    func installed() throws -> [ManagedPackage: InstalledPackage] {
        let response = try process.run(command + ["list"], 60)
        // gh can require login before listing even an empty extension directory.
        if response.exitCode == 4 {
            do {
                let files = try FileManager.default.contentsOfDirectory(atPath: extensionDirectory.path)
                if !files.contains(where: { $0.hasPrefix("gh-") }) { return [:] }
            } catch CocoaError.fileReadNoSuchFile { return [:] }
        }
        guard response.exitCode == 0 else { throw EngineFailure("GitHub CLI couldn’t list extensions.") }
        let text = String(decoding: response.stdout, as: UTF8.self)
        var result = PackageListing(id)
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 3, fields[0].hasPrefix("gh ") else { throw id.invalidListing }
            guard fields[1].hasSuffix("/gh-" + fields[0].dropFirst(3)) else { continue }
            result.add(String(fields[1]), version: String(fields[2]))
        }
        return result.installed
    }

    func outdated() async throws -> [String: PackageOffer] {
        var result = PackageListing(id)
        for (package, entry) in try installed() where entry.canUpgrade {
            try Task.checkCancellation()
            let line = try process.checked(command + ["upgrade", package.name, "--dry-run"], 90)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let match = line.wholeMatch(of: /\[\s*([^\]]+)\]: (.+)/),
                  package.name.hasSuffix("/gh-" + match.1) else { throw id.invalidListing }
            if match.2 == "already up to date" || match.2 == "pinned extensions can not be upgraded" { continue }
            guard let versions = match.2.wholeMatch(of: /would have upgraded from (\S+) to (\S+)/),
                  versions.1 == entry.version else { throw id.invalidListing }
            try result.offer(package.name, current: entry.version, latest: String(versions.2))
        }
        return result.offers
    }

    func upgrade(_ package: ManagedPackage, to version: String) throws {
        _ = try process.checked(command + ["upgrade", package.name], 900)
    }
}

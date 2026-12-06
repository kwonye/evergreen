import Foundation

/// Matches published releases to manually installed app bundles.
struct HomebrewCatalog: Sendable {
    private struct ArtifactKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    private struct Identity: Hashable, Sendable {
        let bundleID: String
        let appName: String
    }

    private struct Artifact: Decodable {
        enum CodingKeys: String, CodingKey { case app, target, uninstall }

        struct Target: Decodable { let target: String? }

        struct Uninstall: Decodable {
            enum CodingKeys: String, CodingKey { case quit }
            let bundleIDs: [String]

            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                if let id = try? values.decode(String.self, forKey: .quit) {
                    bundleIDs = [id]
                } else {
                    bundleIDs = (try? values.decode([String].self, forKey: .quit)) ?? []
                }
            }
        }

        let isApp: Bool
        let appName: String?
        let isSimple: Bool
        let uninstall: [Uninstall]

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            isApp = values.contains(.app)
            uninstall = (try? values.decode([Uninstall].self, forKey: .uninstall)) ?? []
            var app = try? values.nestedUnkeyedContainer(forKey: .app)
            let source = try? app?.decode(String.self)
            let options = try? app?.decode(Target.self)
            let declaredTarget = try? values.decode(String.self, forKey: .target)
            appName = source.map { ((options?.target ?? declaredTarget ?? $0) as NSString).lastPathComponent }
            let keys = try decoder.container(keyedBy: ArtifactKey.self).allKeys
            // Command links and completion generation are Homebrew integration for a standalone app.
            let appAndCommandIntegration = ["app", "target", "uninstall", "zap", "binary",
                                            "command_wrapper", "generate_completions_from_executable"]
            isSimple = keys.allSatisfy { appAndCommandIntegration.contains($0.stringValue) }
                && (!isApp || (source?.contains("/") == false && app?.isAtEnd == true))
        }
    }

    private struct Cask: Decodable {
        struct Variation: Decodable {
            let version: String?
            let artifacts: [Artifact]?
            let disabled: Bool?
            let deprecated: Bool?
            let url: URL?
            let sha256: String?
        }

        let version: String
        let deprecated: Bool
        let disabled: Bool
        let artifacts: [Artifact]
        let variations: [String: Variation]?
        let url: URL?
        let sha256: String?

        // A cask may mention helpers in its uninstall stanza. Only trust the
        // association when it contains exactly one app and one quit identity.
        static func identity(in artifacts: [Artifact]) -> Identity? {
            let apps = artifacts.filter(\.isApp)
            let ids = Set(artifacts.flatMap(\.uninstall).flatMap(\.bundleIDs))
            guard apps.count == 1, let appName = apps.first?.appName,
                  appName.hasSuffix(".app"), ids.count == 1, let bundleID = ids.first else { return nil }
            return Identity(bundleID: bundleID, appName: appName)
        }

        var hasMatchingMacVariations: Bool {
            let base = Self.identity(in: artifacts)
            return (variations ?? [:]).allSatisfy { platform, variation in
                platform.hasSuffix("_linux") ||
                    (variation.version.map { $0 == version } != false &&
                     variation.artifacts.map { Self.identity(in: $0) == base } != false &&
                     variation.disabled != true && variation.deprecated != true)
            }
        }

        func releaseArtifact(architecture: String) -> ReleaseArtifact? {
            let macVariations = (variations ?? [:]).filter { !$0.key.hasSuffix("_linux") }.values
            guard artifacts.allSatisfy(\.isSimple),
                  macVariations.allSatisfy({ $0.artifacts?.allSatisfy(\.isSimple) ?? true }),
                  let url else { return nil }
            func archive(_ download: URL, hash: String?) -> ReleaseArtifact? {
                var format: ReleaseArtifact.Format?
                if download.pathExtension.isEmpty {
                    let hints = URLComponents(url: download, resolvingAgainstBaseURL: false)?.queryItems?
                        .filter { ["extension", "format"].contains($0.name.lowercased()) } ?? []
                    if hints.count == 1, let value = hints.first?.value {
                        format = ReleaseArtifact.Format(rawValue: value.lowercased())
                    }
                }
                return ReleaseArtifact(catalogURL: download, hash: hash, format: format)
            }
            guard let base = archive(url, hash: sha256) else { return nil }
            let variants = macVariations.compactMap { variation -> ReleaseArtifact? in
                // A changed URL needs its own digest unless the catalog explicitly declares a rolling download.
                let url = variation.url ?? url
                let hash = variation.sha256 ?? (url == self.url || sha256 == "no_check" ? sha256 : nil)
                return archive(url, hash: hash)
            }
            guard variants.count == macVariations.count else { return nil }
            let artifacts = Set(variants + [base])
            if artifacts.count == 1 { return base }
            let matches = artifacts.filter { $0.matchesArchitecture(architecture) }
            if matches.count == 1 { return matches.first }
            // Cask variations with unprefixed macOS tags describe Intel builds.
            // Some vendors put the architecture only in the Apple Silicon filename.
            let baseStem = base.url.deletingPathExtension().lastPathComponent.lowercased()
            if artifacts.count == 2, baseStem.hasSuffix("arm64"),
               (variations ?? [:]).keys.allSatisfy({ $0.hasSuffix("_linux") || !$0.hasPrefix("arm64_") }),
               let intel = artifacts.first(where: { $0 != base && $0.url != base.url }) {
                return architecture == "arm64" ? base : intel
            }
            return nil
        }
    }

    private let releases: [Identity: PublishedRelease]

    init(data: Data, architecture: String = ReleaseArtifact.nativeArchitecture) throws {
        let casks = try JSONDecoder().decode([Cask].self, from: data)
        var matches: [Identity: [Cask]] = [:]
        for cask in casks where !cask.disabled && !cask.deprecated {
            if let identity = Cask.identity(in: cask.artifacts) {
                matches[identity, default: []].append(cask)
            }
        }
        releases = matches.compactMapValues { candidates in
            guard candidates.count == 1, let cask = candidates.first, cask.hasMatchingMacVariations else { return nil }
            // Casks can publish a marketing version followed by a comma-separated build identifier.
            let fields = cask.version.components(separatedBy: ",")
            let version = fields.count == 2 && !fields[1].isEmpty ? fields[0] : cask.version
            return PublishedRelease(version: version, artifact: cask.releaseArtifact(architecture: architecture))
        }
    }

    func newerRelease(bundleID: String, appPath: String, installed: String) -> PublishedRelease? {
        let key = Identity(bundleID: bundleID, appName: (appPath as NSString).lastPathComponent)
        guard var release = releases[key],
              ReleaseRepository.compare(release.version, installed: installed) == .orderedDescending else { return nil }
        // A pinned archive can include a catalog build suffix absent from the signed bundle version.
        // Preserve all four components for apps that already expose four components.
        if case .sha256 = release.artifact?.checksum,
           installed.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil,
           let match = release.version.wholeMatch(of: /([0-9]+\.[0-9]+\.[0-9]+)\.[0-9]+/) {
            let marketing = String(match.1)
            guard ReleaseRepository.compare(marketing, installed: installed) == .orderedDescending else { return nil }
            release.alternateBundleVersion = marketing
        }
        return release
    }

    static func fetch() async -> HomebrewCatalog? {
        let endpoint = URL(string: "https://formulae.brew.sh/api/cask.json")!
        let request = URLRequest(url: endpoint, cachePolicy: .reloadRevalidatingCacheData, timeoutInterval: 15)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let response = response as? HTTPURLResponse, response.statusCode == 200,
              response.url?.scheme == "https", response.url?.host == endpoint.host else { return nil }
        return try? HomebrewCatalog(data: data)
    }
}

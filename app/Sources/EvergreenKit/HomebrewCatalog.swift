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

        init(bundleID: String, appName: String) {
            self.bundleID = bundleID.lowercased()
            self.appName = appName
        }
    }

    private struct Artifact: Decodable {
        enum CodingKeys: String, CodingKey { case app, target, uninstall, zap }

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

        struct Zap: Decodable {
            enum CodingKeys: String, CodingKey { case trash }
            let trash: [String]

            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                if let path = try? values.decode(String.self, forKey: .trash) {
                    trash = [path]
                } else {
                    trash = (try? values.decode([String].self, forKey: .trash)) ?? []
                }
            }
        }

        let isApp: Bool
        let appName: String?
        let isSimple: Bool
        let uninstall: [Uninstall]
        let zap: [Zap]

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            isApp = values.contains(.app)
            uninstall = (try? values.decode([Uninstall].self, forKey: .uninstall)) ?? []
            zap = (try? values.decode([Zap].self, forKey: .zap)) ?? []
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
        struct Dependencies: Decodable {
            struct Architecture: Decodable { let type: String }
            let arch: [Architecture]?
        }

        struct Variation: Decodable {
            let depends_on: Dependencies?
            let version: String?
            let artifacts: [Artifact]?
            let disabled: Bool?
            let deprecated: Bool?
            let url: URL?
            let sha256: String?
        }

        let depends_on: Dependencies?
        let token: String?
        let version: String
        let deprecated: Bool
        let disabled: Bool
        let artifacts: [Artifact]
        let variations: [String: Variation]?
        let url: URL?
        let sha256: String?

        /// Reduces a set of bundle IDs (e.g. an app plus its `.helper` processes) to a single root
        /// only when every other ID is a strict dot- or hyphen-scoped child of that root.
        static func uniqueBundleRoot(from ids: Set<String>) -> String? {
            let normalized = Set(ids.map { $0.lowercased() }.filter { !$0.isEmpty && !$0.contains("*") })
            guard !normalized.isEmpty else { return nil }
            let roots = normalized.filter { candidate in
                normalized.allSatisfy { other in
                    other == candidate || other.hasPrefix(candidate + ".") || other.hasPrefix(candidate + "-")
                }
            }
            return roots.count == 1 ? roots.first : nil
        }

        private static func zapBundleIDs(in artifacts: [Artifact]) -> Set<String> {
            let pattern = /^~\/Library\/(?:Preferences|Caches|HTTPStorages|Saved Application State|WebKit|Application Scripts|Containers)\/([a-z][A-Za-z0-9-]*(?:\.[A-Za-z0-9-]+)+?)(?:\.plist|\.savedState|\.binarycookies)?$/
            var ids: Set<String> = []
            for path in artifacts.flatMap(\.zap).flatMap(\.trash) where !path.contains("*") {
                guard let match = path.wholeMatch(of: pattern) else { continue }
                let id = String(match.1)
                let lowered = id.lowercased()
                guard !lowered.hasPrefix("com.apple."),
                      lowered != "todesktop.com.todesktop-installer",
                      !lowered.hasSuffix(".shipit"),
                      !lowered.hasSuffix(".plist"),
                      !lowered.hasSuffix(".savedstate") else { continue }
                ids.insert(id)
            }
            return ids
        }

        // Only trust a cask association when it installs a single .app and resolves to a single
        // root bundle ID from uninstall.quit (or, when quit is absent, unambiguous zap paths).
        static func identity(in artifacts: [Artifact]) -> Identity? {
            let apps = artifacts.filter(\.isApp)
            guard apps.count == 1, let appName = apps.first?.appName, appName.hasSuffix(".app") else { return nil }
            let quitIDs = Set(artifacts.flatMap(\.uninstall).flatMap(\.bundleIDs))
            let bundleID = quitIDs.isEmpty
                ? uniqueBundleRoot(from: zapBundleIDs(in: artifacts))
                : uniqueBundleRoot(from: quitIDs)
            guard let bundleID else { return nil }
            return Identity(bundleID: bundleID, appName: appName)
        }

        /// Homebrew publishes the default build plus overrides keyed by OS
        /// and CPU. A version override must identify its own pinned archive.
        func selected(architecture: String, macOS: Int) -> Cask? {
            let base = Self.identity(in: artifacts)
            let mac = (variations ?? [:]).filter { !$0.key.hasSuffix("_linux") }
            guard mac.values.allSatisfy({ variant in
                variant.artifacts.map { Self.identity(in: $0) == base } != false &&
                    variant.disabled != true && variant.deprecated != true
            }) else { return nil }
            let names = [11: "big_sur", 12: "monterey", 13: "ventura", 14: "sonoma",
                         15: "sequoia", 26: "tahoe", 27: "golden_gate"]
            let arm = architecture == "arm64"
            let target = names[macOS].flatMap { mac[arm ? "arm64_" + $0 : $0] }
            if let supported = (target?.depends_on ?? depends_on)?.arch,
               !supported.contains(where: { $0.type == (arm ? "arm" : "intel") }) { return nil }

            let overrides = mac.values.filter { $0.version != nil && $0.version != version }
            guard !overrides.isEmpty else { return self }
            guard names[macOS] != nil, let url, let sha256, sha256.wholeMatch(of: /[0-9a-fA-F]{64}/) != nil,
                  overrides.allSatisfy({ variant in
                      variant.url != nil && variant.url != url &&
                          variant.sha256?.wholeMatch(of: /[0-9a-fA-F]{64}/) != nil
                  }) else { return nil }
            let download = target?.url ?? url
            guard let digest = target?.sha256 ?? (download == url ? sha256 : nil),
                  digest.wholeMatch(of: /[0-9a-fA-F]{64}/) != nil,
                  download != url || digest == sha256 else { return nil }
            return Cask(depends_on: target?.depends_on ?? depends_on, token: token, version: target?.version ?? version,
                        deprecated: deprecated, disabled: disabled, artifacts: target?.artifacts ?? artifacts,
                        variations: nil, url: download, sha256: digest)
        }

        func releaseArtifact(architecture: String) -> ReleaseArtifact? {
            let macEntries = (variations ?? [:]).filter { !$0.key.hasSuffix("_linux") }
            guard artifacts.allSatisfy(\.isSimple),
                  macEntries.values.allSatisfy({ $0.artifacts?.allSatisfy(\.isSimple) ?? true }),
                  let url else { return nil }
            func archive(_ download: URL, hash: String?) -> ReleaseArtifact? {
                var format: ReleaseArtifact.Format?
                if download.pathExtension.isEmpty || download.pathExtension.lowercased() == "php" {
                    let hints = URLComponents(url: download, resolvingAgainstBaseURL: false)?.queryItems?
                        .filter { ["extension", "format"].contains($0.name.lowercased()) } ?? []
                    if !hints.isEmpty {
                        guard hints.count == 1, let value = hints.first?.value,
                              ["zip", "dmg", "tar.gz", "tar.xz", "tar.bz2"].contains(value.lowercased()),
                              let named = ReleaseArtifact.Format.named("app." + value) else { return nil }
                        format = named
                    }
                }
                return ReleaseArtifact(catalogURL: download, hash: hash, format: format)
            }
            func resolved(_ variation: Variation) -> ReleaseArtifact? {
                let targetURL = variation.url ?? url
                let hash = variation.sha256 ?? (targetURL == self.url || sha256 == "no_check" ? sha256 : nil)
                return archive(targetURL, hash: hash)
            }
            guard let base = archive(url, hash: sha256) else { return nil }
            let armEntries = macEntries.filter { $0.key.hasPrefix("arm64_") }.values
            let intelEntries = macEntries.filter { !$0.key.hasPrefix("arm64_") }.values
            // Reject variations that change the digest for the exact same URL.
            for variation in macEntries.values where (variation.url ?? url) == url {
                guard let candidate = resolved(variation), candidate == base else { return nil }
            }
            if architecture == "arm64" {
                let armVariants = armEntries.compactMap(resolved)
                guard armVariants.count == armEntries.count, Set(armVariants + [base]).count == 1 else { return nil }
                return base
            }
            if intelEntries.isEmpty {
                let armVariants = armEntries.compactMap(resolved)
                guard armVariants.count == armEntries.count, Set(armVariants + [base]).count == 1 else { return nil }
                return base
            }
            let intelVariants = intelEntries.compactMap(resolved)
            guard intelVariants.count == intelEntries.count else { return nil }
            let uniqueIntel = Set(intelVariants)
            return uniqueIntel.count == 1 ? uniqueIntel.first : nil
        }
    }

    private static let prereleaseChannelTags: Set<String> = [
        "alpha", "beta", "canary", "dev", "early-adopter", "experimental",
        "insiders", "nightly", "prerelease", "preview", "tip", "next",
    ]

    private struct Entry: Sendable {
        let release: PublishedRelease
        let stableOnly: Bool
    }

    private let releases: [Identity: Entry]

    init(data: Data, architecture: String = ReleaseArtifact.nativeArchitecture,
         macOS: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion) throws {
        let casks = try JSONDecoder().decode([Cask].self, from: data)
        var matches: [Identity: [Cask]] = [:]
        for cask in casks where !cask.disabled && !cask.deprecated {
            if let identity = Cask.identity(in: cask.artifacts) {
                matches[identity, default: []].append(cask)
            }
        }
        var indexed: [Identity: Entry] = matches.compactMapValues { candidates in
            let selected: (cask: Cask, stableOnly: Bool)?
            if candidates.count == 1, let only = candidates.first {
                selected = (only, false)
            } else {
                let bases = candidates.filter { ($0.token?.isEmpty == false) && ($0.token?.contains("@") == false) }
                if bases.count == 1, let base = bases.first, let baseToken = base.token {
                    let peers = candidates.filter { $0.token != baseToken }
                    let allPrereleasePeers = !peers.isEmpty && peers.allSatisfy { peer in
                        guard let token = peer.token, token.hasPrefix(baseToken + "@") else { return false }
                        let suffix = String(token.dropFirst(baseToken.count + 1)).lowercased()
                        return Self.prereleaseChannelTags.contains(suffix)
                    }
                    selected = allPrereleasePeers ? (base, true) : nil
                } else {
                    selected = nil
                }
            }
            guard let (candidate, stableOnly) = selected,
                  let cask = candidate.selected(architecture: architecture, macOS: macOS) else { return nil }
            // Casks can publish a marketing version followed by comma-separated build or commit identifiers.
            let fields = cask.version.components(separatedBy: ",")
            let version = fields.count >= 2 && !fields[0].isEmpty ? fields[0] : cask.version
            let release = PublishedRelease(version: version, artifact: cask.releaseArtifact(architecture: architecture),
                                           catalogPage: cask.token.flatMap(Self.listing))
            return Entry(release: release, stableOnly: stableOnly)
        }

        // The stable editor changed its filename. Accept the old filename only
        // for the same bundle ID and a pinned archive from its production channel.
        let editorID = "com.todesktop.230313mzl4w4u92"
        let old = Identity(bundleID: editorID, appName: "Cursor.app")
        let current = Identity(bundleID: editorID, appName: "Grok Build.app")
        if matches[old] == nil, matches[current]?.count == 1, matches[current]?.first?.token == "grok-build-app",
           let release = indexed[current]?.release, let artifact = release.artifact, case .sha256 = artifact.checksum,
           artifact.url.host == "downloads.cursor.com", artifact.url.port == nil, artifact.url.path.hasPrefix("/production/") {
            indexed[old] = Entry(release: release, stableOnly: true)
        }
        releases = indexed
    }

    static func listing(_ token: String) -> URL? {
        guard token.wholeMatch(of: /[a-z0-9][a-z0-9+._@-]*/) != nil else { return nil }
        return URL(string: "https://formulae.brew.sh/cask/" + token)
    }

    private static func looksLikePrerelease(_ version: String) -> Bool {
        version.lowercased().contains(/-(alpha|beta|canary|dev|insider|nightly|pre|preview|rc|tip)([.-]|$)/)
    }

    /// An exact, comparable listing is also a successful check when no update is needed.
    func release(bundleID: String, appPath: String, installed: String) -> PublishedRelease? {
        let key = Identity(bundleID: bundleID, appName: (appPath as NSString).lastPathComponent)
        guard let entry = releases[key] else { return nil }
        if entry.stableOnly && Self.looksLikePrerelease(installed) { return nil }
        var release = entry.release
        guard let comparison = release.compare(to: installed) else { return nil }
        guard comparison == .orderedDescending else {
            return PublishedRelease(version: release.version, artifact: nil)
        }
        // A pinned archive can include a catalog build suffix absent from the signed bundle version.
        // Preserve all four components for apps that already expose four components.
        if case .sha256 = release.artifact?.checksum,
           installed.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil,
           let match = release.version.wholeMatch(of: /([0-9]+\.[0-9]+\.[0-9]+)\.[0-9]+/) {
            let marketing = String(match.1)
            guard ReleaseRepository.compare(marketing, installed: installed) == .orderedDescending else {
                return PublishedRelease(version: marketing, artifact: nil)
            }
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

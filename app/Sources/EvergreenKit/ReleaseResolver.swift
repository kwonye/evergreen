import Foundation

enum ReleaseProbeOutcome: Sendable {
    case resolved(PublishedRelease)
    case unavailable
    case stopChannelMismatch
}

enum ReleaseSource: Sendable {
    case github(ReleaseRepository, explicit: Bool)
    case electron(ElectronUpdateFeed, explicit: Bool)
    case productJSON(ProductJSONUpdateFeed)
    case vendor(VendorUpdateFeed)
    case publicCatalog

    var isPublicCatalog: Bool {
        if case .publicCatalog = self { return true }
        return false
    }

    /// An explicit association, custom channel or vendor-specific build mapping
    /// must not pick up a download from an unrelated release track.
    var canSupplementDownload: Bool {
        switch self {
        case .github(_, explicit: false): true
        case .electron(let feed, explicit: false): feed.channel == "latest"
        case .productJSON(let feed): feed.quality == "stable"
        default: false
        }
    }

    var repository: ReleaseRepository? {
        if case .github(let repo, _) = self { return repo }
        return nil
    }

    var defaultAction: UpdateItem.Action {
        switch self {
        case .github(let repo, _): .openRelease(repo.releasesURL)
        case .electron, .productJSON, .vendor, .publicCatalog: .openApp
        }
    }

    var updateStatus: UpdateItem.Status {
        switch self {
        case .github, .publicCatalog: .newerRelease
        case .vendor(.firefox): .newerRelease
        case .electron, .productJSON, .vendor: .available
        }
    }

    var checkDetail: String {
        switch self {
        case .github: ""
        case .publicCatalog: "Open the app to check whether this version is available."
        case .electron, .productJSON, .vendor: "Open the app to finish updating."
        }
    }

    var installFallbackDetail: String {
        switch self {
        case .github: "View the release to update this app."
        case .publicCatalog: "Open the app to check for updates."
        case .electron, .productJSON, .vendor: "Open the app to finish updating."
        }
    }

    func sourceLabel(for release: PublishedRelease? = nil) -> String {
        switch self {
        case .github(let repo, _): return "GitHub · \(repo.name)"
        case .electron: return "Electron feed"
        case .productJSON: return "Signed product manifest"
        case .vendor(.androidStudio): return "Android Studio release feed"
        case .vendor(.firefox): return "Mozilla release feed"
        case .publicCatalog:
            if let artifact = release?.artifact {
                switch artifact.checksum {
                case .sha256, .sha512: return "Homebrew catalog · Checksum verified"
                case .installedPublisher: return "Homebrew catalog · Publisher verified"
                }
            }
            return "Homebrew catalog"
        }
    }
}

struct ResolvedRelease: Sendable {
    let source: ReleaseSource
    let release: PublishedRelease
}

enum ReleaseResolver {
    static func sources(for app: ManagedApp, repositories: [String: JSONValue],
                        electronFeeds: [String: JSONValue]) -> [ReleaseSource] {
        if let repo = repositories[app.bundleID]?.stringValue.flatMap(ReleaseRepository.init) {
            return [.github(repo, explicit: true)]
        }
        if let override = electronFeeds[app.bundleID] {
            guard let url = override.stringValue, let feed = ElectronUpdateFeed(app: app, manifestURL: url) else {
                return []
            }
            return [.electron(feed, explicit: true)]
        }
        var chain: [ReleaseSource] = []
        if let feed = ElectronUpdateFeed(app: app) {
            chain.append(.electron(feed, explicit: false))
        }
        if let feed = ProductJSONUpdateFeed(app: app) {
            chain.append(.productJSON(feed))
        }
        if let feed = VendorUpdateFeed(bundleID: app.bundleID) {
            chain.append(.vendor(feed))
        }
        if let repoName = ReleaseRepository.knownRepositories[app.bundleID],
           let repo = ReleaseRepository(repoName) {
            chain.append(.github(repo, explicit: false))
        }
        chain.append(.publicCatalog)
        return chain
    }

    static func resolve(
        sources: [ReleaseSource],
        for app: ManagedApp,
        installedVersion: String,
        publicCatalog: @Sendable () async -> HomebrewCatalog?
    ) async throws -> ResolvedRelease? {
        let architecture = ReleaseArtifact.preferredArchitecture(forAppAt: app.path)
        return try await resolve(sources: sources, installedVersion: installedVersion) { source in
            switch source {
            case .github(let repository, _):
                guard let release = try await repository.latestRelease(architecture: architecture) else {
                    return .unavailable
                }
                return .resolved(release)
            case .electron(let feed, _):
                guard let release = try await feed.check() else { return .unavailable }
                return .resolved(release)
            case .productJSON(let feed):
                return try await feed.check(installedVersion: installedVersion)
            case .vendor(let feed):
                return try await feed.probe(for: app)
            case .publicCatalog:
                guard let catalog = await publicCatalog() else {
                    throw EngineFailure("Couldn’t check for updates. Try again.")
                }
                guard let release = catalog.release(bundleID: app.bundleID, appPath: app.path,
                                                    installed: installedVersion) else {
                    return .unavailable
                }
                return .resolved(release)
            }
        }
    }

    static func resolve(
        sources: [ReleaseSource],
        installedVersion: String,
        probe: @Sendable (ReleaseSource) async throws -> ReleaseProbeOutcome
    ) async throws -> ResolvedRelease? {
        var firstError: (any Error)?
        var announcement: ResolvedRelease?
        for source in sources {
            try Task.checkCancellation()
            if announcement != nil, !source.isPublicCatalog { continue }
            do {
                switch try await probe(source) {
                case .resolved(let release):
                    let resolved = ResolvedRelease(source: source, release: release)
                    if let announcement {
                        // A feed may announce an update without a usable Mac archive.
                        // The catalog may supply the missing bytes only for that exact version.
                        // A leading v is a tag convention. Keep build suffixes significant.
                        guard release.version.trimmingPrefix(/[vV]/) == announcement.release.version.trimmingPrefix(/[vV]/),
                              case .sha256 = release.artifact?.checksum else { return announcement }
                        return resolved
                    }
                    guard release.artifact == nil, source.canSupplementDownload,
                          release.compare(to: installedVersion) == .orderedDescending else {
                        return resolved
                    }
                    announcement = resolved
                case .stopChannelMismatch:
                    return nil
                case .unavailable:
                    continue
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let announcement { return announcement }
        if let firstError { throw firstError }
        return nil
    }
}

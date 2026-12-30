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

    var identityFields: [String] {
        switch self {
        case .github(let repository, let explicit):
            return ["github", repository.name, String(explicit)]
        case .electron(let feed, let explicit):
            let location: [String] = switch feed.source {
            case .github(let repository): ["github", repository.name]
            case .manifest(let url): ["manifest", url.absoluteString]
            }
            return ["electron", feed.channel, feed.architecture, String(explicit)] + location
        case .productJSON(let feed): return ["product", feed.endpoint.absoluteString, feed.quality]
        case .vendor(.androidStudio): return ["androidStudio"]
        case .vendor(.firefox): return ["firefox"]
        case .publicCatalog: return ["catalog"]
        }
    }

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
        case .electron(let feed, _):
            if case .github(let repo) = feed.source { .openRelease(repo.releasesURL) } else { .openApp }
        case .vendor, .productJSON, .publicCatalog: .openApp
        }
    }

    var updateStatus: UpdateItem.Status {
        switch self {
        case .github, .publicCatalog: .newerRelease
        case .vendor(.firefox): .newerRelease
        case .electron, .productJSON, .vendor: .available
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

    var manualAction: UpdateItem.Action {
        switch source {
        case .publicCatalog: release.catalogPage.map(UpdateItem.Action.openRelease) ?? .openApp
        case .vendor(.firefox): .openRelease(URL(string: "https://www.mozilla.org/firefox/all/desktop-release/")!)
        case .vendor(.androidStudio): .openRelease(URL(string: "https://developer.android.com/studio")!)
        default: source.defaultAction
        }
    }

    var manualDetail: String {
        if case .openRelease = manualAction { return "View the release for installation options." }
        return "Open the app to finish updating."
    }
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
            if announcement != nil, !source.isPublicCatalog && !source.canSupplementDownload { continue }
            do {
                switch try await probe(source) {
                case .resolved(let release):
                    let resolved = ResolvedRelease(source: source, release: release)
                    if let previous = announcement {
                        // Other stable feeds may supply a pinned download for the
                        // exact release. Ignore a tag prefix but preserve build suffixes.
                        guard release.version.trimmingPrefix(/[vV]/) == previous.release.version.trimmingPrefix(/[vV]/)
                        else { continue }
                        if let artifact = release.artifact, artifact.checksum != .installedPublisher { return resolved }
                        if release.artifact == nil, previous.manualAction == .openApp,
                           case .openRelease = resolved.manualAction {
                            announcement = resolved
                        }
                        continue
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

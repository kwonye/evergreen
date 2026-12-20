import Foundation

/// A user-confirmed association between a local bundle ID and its official repository.
public struct ReleaseRepository: Sendable, Equatable {
    public let name: String

    public init?(_ input: String) {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let name: String
        if let url = URLComponents(string: value), url.scheme != nil {
            guard url.scheme == "https", url.host?.lowercased() == "github.com",
                  url.user == nil, url.password == nil, url.port == nil else { return nil }
            let path = url.path.split(separator: "/")
            guard path.count == 2 || (path.count == 3 && path[2] == "releases")
                || (path.count == 4 && path[2] == "releases" && path[3] == "latest") else { return nil }
            name = path.prefix(2).joined(separator: "/")
        } else {
            name = value
        }
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2,
              parts[0].wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9-]{0,38}/) != nil,
              parts[1].wholeMatch(of: /[A-Za-z0-9_.-]{1,100}/) != nil,
              parts[1] != ".", parts[1] != ".." else { return nil }
        self.name = name
    }

    /// Built-in associations for apps that publish releases on GitHub without a discoverable manifest.
    static let knownRepositories: [String: String] = [
        "com.github.GitHubClient": "desktop/desktop",
        "net.mullvad.vpn": "mullvad/mullvadvpn-app",
    ]

    public var releasesURL: URL { URL(string: "https://github.com/\(name)/releases")! }

    struct Asset: Decodable, Sendable {
        let name: String
        let state: String
        let browser_download_url: URL
        let digest: String?
    }

    struct Release: Decodable, Sendable {
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]
    }

    func latestStableRelease() async throws -> Release? {
        if let latest = try await fetchJSON(path: "releases/latest", as: Release.self) {
            if !latest.draft && !latest.prerelease && Self.isParseableVersion(latest.tag_name) {
                return latest
            }
            // Monorepos may publish platform-prefixed tags (e.g. android/...) as /releases/latest.
            if let recent = try await fetchJSON(path: "releases?per_page=10", as: [Release].self),
               let matched = Self.selectLatestRelease(from: recent) {
                return matched
            }
            return latest.draft || latest.prerelease ? nil : latest
        }
        return nil
    }

    static func selectLatestRelease(from releases: [Release]) -> Release? {
        releases.first { !$0.draft && !$0.prerelease && isParseableVersion($0.tag_name) }
    }

    private func fetchJSON<T: Decodable>(path: String, as type: T.Type) async throws -> T? {
        let endpoint = URL(string: "https://api.github.com/repos/\(name)/\(path)")!
        var request = URLRequest(url: endpoint, cachePolicy: .reloadRevalidatingCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse, response.url?.scheme == "https",
              response.url?.host == "api.github.com" else {
            throw EngineFailure("GitHub returned an unexpected response.")
        }
        if response.statusCode == 404 { return nil }
        guard response.statusCode == 200 else {
            throw EngineFailure("GitHub returned HTTP \(response.statusCode).")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    func latestRelease(architecture: String = ReleaseArtifact.nativeArchitecture) async throws -> PublishedRelease? {
        try await latestStableRelease().map { publishedRelease($0, architecture: architecture) }
    }

    func publishedRelease(from data: Data, architecture: String = ReleaseArtifact.nativeArchitecture) throws -> PublishedRelease? {
        let release = try JSONDecoder().decode(Release.self, from: data)
        guard !release.draft, !release.prerelease else { return nil }
        return publishedRelease(release, architecture: architecture)
    }

    func publishedRelease(_ release: Release, architecture: String = ReleaseArtifact.nativeArchitecture) -> PublishedRelease {
        let selection = ReleaseArtifact.selectMacCandidate(from: release.assets, architecture: architecture,
                                                           filename: \.name, isUsable: { downloadArtifact($0, in: release) != nil })
        let artifact = selection.selected.flatMap { downloadArtifact($0, in: release) }
        let version: String
        if release.tag_name.hasPrefix("release-") {
            let trimmed = String(release.tag_name.dropFirst("release-".count))
            version = Self.isParseableVersion(trimmed) ? trimmed : release.tag_name
        } else {
            version = release.tag_name
        }
        return PublishedRelease(version: version, artifact: artifact)
    }

    func assetURL(_ asset: Asset, in release: Release) -> URL? {
        let url = asset.browser_download_url
        guard asset.state == "uploaded", url.scheme == "https", url.host == "github.com", url.port == nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.pathComponents.dropFirst().prefix(2).joined(separator: "/").lowercased() == name.lowercased(),
              url.pathComponents.dropFirst(3).elementsEqual(["releases", "download", release.tag_name, asset.name])
        else { return nil }
        return url
    }

    func downloadArtifact(_ asset: Asset, in release: Release, size: Int64? = nil) -> ReleaseArtifact? {
        guard let digest = asset.digest, digest.hasPrefix("sha256:") else { return nil }
        return ReleaseArtifact(url: assetURL(asset, in: release), sha256: String(digest.dropFirst(7)), size: size)
    }

    static func isParseableVersion(_ value: String) -> Bool {
        value.wholeMatch(of: /[0-9]+/) != nil || ReleaseVersion(value) != nil
    }

    static func compareNumeric(_ first: String, _ second: String) -> ComparisonResult? {
        guard first.wholeMatch(of: /[0-9]+(\.[0-9]+)*/) != nil,
              second.wholeMatch(of: /[0-9]+(\.[0-9]+)*/) != nil else { return nil }
        let lhs = first.split(separator: ".")
        let rhs = second.split(separator: ".")
        for index in 0..<max(lhs.count, rhs.count) {
            let l = index < lhs.count ? String(lhs[index]) : "0"
            let r = index < rhs.count ? String(rhs[index]) : "0"
            let order = l.compare(r, options: .numeric)
            if order != .orderedSame { return order }
        }
        return .orderedSame
    }

    static func compare(_ tag: String, installed: String) -> ComparisonResult? {
        if tag.wholeMatch(of: /[0-9]+/) != nil, installed.wholeMatch(of: /[0-9]+/) != nil,
           let offer = UInt64(tag), let local = UInt64(installed) {
            return offer == local ? .orderedSame : (offer < local ? .orderedAscending : .orderedDescending)
        }
        guard let offer = ReleaseVersion(tag), let local = ReleaseVersion(installed) else { return nil }
        let count = max(offer.core.count, local.core.count)
        for index in 0..<count {
            let l = index < offer.core.count ? offer.core[index] : 0
            let r = index < local.core.count ? local.core[index] : 0
            if l != r { return l < r ? .orderedAscending : .orderedDescending }
        }
        if offer.prerelease == local.prerelease { return .orderedSame }
        if offer.prerelease.isEmpty { return .orderedDescending }
        if local.prerelease.isEmpty { return .orderedAscending }
        for (left, right) in zip(offer.prerelease, local.prerelease) where left != right {
            let leftNumeric = left.allSatisfy(\.isNumber)
            let rightNumeric = right.allSatisfy(\.isNumber)
            if leftNumeric != rightNumeric { return leftNumeric ? .orderedAscending : .orderedDescending }
            if leftNumeric && left.count != right.count { return left.count < right.count ? .orderedAscending : .orderedDescending }
            return left < right ? .orderedAscending : .orderedDescending
        }
        return offer.prerelease.count < local.prerelease.count ? .orderedAscending : .orderedDescending
    }

    private struct ReleaseVersion {
        let core: [Int]
        let prerelease: [Substring]

        init?(_ version: String) {
            let value: String
            if version.hasPrefix("release-") {
                value = String(version.dropFirst("release-".count))
            } else if version.first == "v" || version.first == "V" {
                value = String(version.dropFirst())
            } else {
                value = version
            }
            let digits: Substring
            if value.wholeMatch(of: /[0-9]+(\.[0-9]+)+/) != nil {
                digits = value[...]
                prerelease = []
            } else {
                guard let match = value.wholeMatch(of: /((?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*))(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?/)
                else { return nil }
                digits = match.1
                prerelease = match.2?.split(separator: ".") ?? []
                guard !prerelease.contains(where: { $0.count > 1 && $0.first == "0" && $0.allSatisfy(\.isNumber) })
                else { return nil }
            }
            let components = digits.split(separator: ".")
            let numbers = components.compactMap { Int($0) }
            guard components.count == numbers.count else { return nil }
            core = numbers
        }
    }
}

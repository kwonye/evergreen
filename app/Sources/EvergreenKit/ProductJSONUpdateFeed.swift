import Foundation

/// Discovers VS Code-compatible update feeds from a signed bundle's `Contents/Resources/app/product.json`.
struct ProductJSONUpdateFeed: Sendable {
    let endpoint: URL
    let quality: String

    init?(app: ManagedApp) {
        let bundle = URL(fileURLWithPath: app.path)
        let path = bundle.appendingPathComponent("Contents/Resources/app/product.json")
        guard let root = canonicalPath(bundle.path),
              let resolved = canonicalPath(path.path),
              resolved.hasPrefix(root + "/Contents/"),
              let values = try? path.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= 262_144,
              let data = try? Data(contentsOf: path) else { return nil }
        let architecture = ReleaseArtifact.preferredArchitecture(forAppAt: app.path)
        self.init(productJSON: data, architecture: architecture)
    }

    init?(productJSON data: Data, architecture: String) {
        guard let product = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let urlString = product["updateUrl"] as? String,
              let base = URL(string: urlString), ReleaseArtifact.isHTTPS(base), base.query == nil,
              let quality = product["quality"] as? String,
              quality.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_-]{0,31}/) != nil,
              let commit = product["commit"] as? String,
              commit.wholeMatch(of: /[0-9a-f]{40}/) != nil else { return nil }
        let platform = architecture == "arm64" ? "darwin-arm64" : "darwin"
        let endpoint = base
            .appendingPathComponent("api")
            .appendingPathComponent("update")
            .appendingPathComponent(platform)
            .appendingPathComponent(quality)
            .appendingPathComponent(commit)
        guard ReleaseArtifact.isHTTPS(endpoint) else { return nil }
        self.endpoint = endpoint
        self.quality = quality
    }

    func check(installedVersion: String) async throws -> ReleaseProbeOutcome {
        let request = URLRequest(url: endpoint, cachePolicy: .reloadRevalidatingCacheData, timeoutInterval: 15)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 30
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.url?.scheme == "https",
              http.url?.host == endpoint.host else {
            throw EngineFailure("The update check returned an unexpected response.")
        }
        if http.statusCode == 204 {
            return .resolved(PublishedRelease(version: installedVersion, artifact: nil))
        }
        if http.statusCode == 404 {
            return .unavailable
        }
        guard http.statusCode == 200 else {
            throw EngineFailure("The update check couldn’t finish.")
        }
        guard let release = Self.parseResponse(data) else { return .unavailable }
        return .resolved(release)
    }

    static func parseResponse(_ data: Data) -> PublishedRelease? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = json["productVersion"] as? String,
              let urlString = json["url"] as? String else { return nil }
        let artifact = ReleaseArtifact(url: URL(string: urlString), sha256: json["sha256hash"] as? String)
        return PublishedRelease(version: version, artifact: artifact)
    }
}

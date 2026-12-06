import AppKit
import Foundation

/// Built-in associations for vendors whose macOS apps don't ship a discoverable update manifest.
enum VendorUpdateFeed: Sendable {
    case androidStudio
    case firefox
    case githubDesktop
    case visualStudioCode

    init?(bundleID: String) {
        switch bundleID {
        case "com.google.android.studio": self = .androidStudio
        case "org.mozilla.firefox": self = .firefox
        case "com.github.GitHubClient": self = .githubDesktop
        case "com.microsoft.VSCode": self = .visualStudioCode
        default: return nil
        }
    }

    func release(for app: ManagedApp) async throws -> PublishedRelease? {
        switch self {
        case .androidStudio:
            let endpoint = URL(string: "https://teamcity.jetbrains.com/guestAuth/repository/download/AndroidStudioReleasesList/.lastSuccessful/android-studio-releases-list.xml")!
            let (data, response) = try await URLSession.shared.data(for: URLRequest(url: endpoint, timeoutInterval: 20))
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == endpoint else {
                throw EngineFailure("Couldn’t load the Android Studio release list.")
            }
            return try Self.androidStudioRelease(data, installedBuild: app.metadata.build, architecture: Self.macArchitecture(app))
        case .firefox:
            let ini = URL(fileURLWithPath: app.path).appendingPathComponent("Contents/Resources/application.ini")
            guard let metadata = try? String(contentsOf: ini, encoding: .utf8),
                  metadata.split(whereSeparator: \.isNewline).contains("SourceRepository=https://hg.mozilla.org/releases/mozilla-release")
                    || metadata.split(whereSeparator: \.isNewline).contains("SourceRepository=https://github.com/mozilla-firefox/firefox")
            else { return nil }
            // Development and ESR builds should follow Mozilla's own channel.
            guard let channel = Bundle(path: app.path)?.bundleURL
                .appendingPathComponent("Contents/Frameworks/ChannelPrefs.framework/ChannelPrefs"),
                let bytes = try? Data(contentsOf: channel),
                bytes.range(of: Data("release\0".utf8)) != nil,
                app.metadata.version.wholeMatch(of: /[0-9]+(\.[0-9]+){1,2}/) != nil else { return nil }
            let endpoint = URL(string: "https://product-details.mozilla.org/1.0/firefox_versions.json")!
            guard let json = try await Self.json(endpoint), let version = json["LATEST_FIREFOX_VERSION"] as? String else { return nil }
            guard ReleaseRepository.compare(version, installed: app.metadata.version) == .orderedDescending else {
                return PublishedRelease(version: version, artifact: nil)
            }
            let archive = URL(fileURLWithPath: app.path).appendingPathComponent("Contents/Resources/omni.ja")
            // Mozilla uses an optimized ZIP. Info-ZIP reports a directory warning even on a valid archive.
            let result = try? UpdaterProcess().run(["/usr/bin/unzip", "-p", archive.path, "default.locale"], 10)
            let locale = result.map { String(decoding: $0.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
            let artifact = await Self.firefoxArtifact(version: version, locale: locale)
            return PublishedRelease(version: version, artifact: artifact)
        case .githubDesktop:
            let repository = ReleaseRepository("desktop/desktop")!
            guard let release = try await repository.latestStableRelease(), release.tag_name.hasPrefix("release-") else { return nil }
            let version = String(release.tag_name.dropFirst("release-".count))
            let arch = Self.macArchitecture(app)
            let matches = release.assets.filter {
                $0.name == "GitHub.Desktop-\(arch).zip" || $0.name == "GitHubDesktop-\(arch).zip"
            }
            let archive = matches.count == 1 ? matches.first.flatMap { repository.downloadArtifact($0, in: release) } : nil
            return PublishedRelease(version: version, artifact: archive)
        case .visualStudioCode:
            let file = URL(fileURLWithPath: app.path).appendingPathComponent("Contents/Resources/app/product.json")
            guard let data = try? Data(contentsOf: file),
                  let product = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  product["quality"] as? String == "stable",
                  let commit = product["commit"] as? String, commit.wholeMatch(of: /[0-9a-f]{40}/) != nil else { return nil }
            let platform = Self.macArchitecture(app) == "arm64" ? "darwin-arm64" : "darwin"
            let endpoint = URL(string: "https://update.code.visualstudio.com/api/update/\(platform)/stable/\(commit)")!
            guard let json = try await Self.json(endpoint) else { return PublishedRelease(version: app.metadata.version, artifact: nil) }
            guard let version = json["productVersion"] as? String, let urlString = json["url"] as? String else { return nil }
            let artifact = ReleaseArtifact(url: URL(string: urlString), sha256: json["sha256hash"] as? String)
            return PublishedRelease(version: version, artifact: artifact)
        }
    }

    static func androidStudioRelease(_ data: Data, installedBuild: String, architecture: String) throws -> PublishedRelease? {
        guard data.count <= 8 * 1024 * 1024 else { return nil }
        let xml = try XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever])
        let stable = try xml.nodes(forXPath: "/content/item[channel='Release' or channel='Patch']").compactMap { $0 as? XMLElement }
        func field(_ item: XMLElement, _ name: String) -> String? {
            item.elements(forName: name).first?.stringValue
        }
        let installed = stable.filter { field($0, "build") == installedBuild }
        guard installed.count == 1, let current = field(installed[0], "version") else { return nil }
        var latest = installed[0]
        var version = current
        for item in stable {
            if let next = field(item, "version"), ReleaseRepository.compare(next, installed: version) == .orderedDescending {
                latest = item
                version = next
            }
        }
        guard let build = field(latest, "build"), build.wholeMatch(of: /AI-[0-9]+(\.[0-9]+)+/) != nil else { return nil }
        let suffix = architecture == "arm64" ? "-mac_arm.dmg" : "-mac.dmg"
        let downloads = latest.elements(forName: "download").compactMap { download -> ReleaseArtifact? in
            guard let link = field(download, "link"), let url = URL(string: link),
                  url.host == "edgedl.me.gvt1.com" || url.host == "dl.google.com",
                  url.lastPathComponent.hasSuffix(suffix) else { return nil }
            return ReleaseArtifact(url: url, sha256: field(download, "checksum"))
        }
        return PublishedRelease(version: version, artifact: downloads.count == 1 ? downloads[0] : nil,
                                buildMatch: .init(installedBuild: installedBuild, installedVersion: current, offeredBuild: build))
    }

    private static func firefoxArtifact(version: String, locale: String?) async -> ReleaseArtifact? {
        guard version.wholeMatch(of: /[0-9]+(\.[0-9]+){1,2}/) != nil,
              let locale, locale.wholeMatch(of: /[a-z]{2,3}(-[A-Za-z0-9]{2,8})*/) != nil else { return nil }
        let root = URL(string: "https://archive.mozilla.org/pub/firefox/releases/\(version)/")!
        let request = URLRequest(url: root.appendingPathComponent("SHA256SUMS"), timeoutInterval: 15)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == request.url else { return nil }
        let path = "mac/\(locale)/Firefox \(version).dmg"
        return firefoxArtifact(root: root, path: path, sums: String(decoding: data, as: UTF8.self))
    }

    static func firefoxArtifact(root: URL, path: String, sums: String) -> ReleaseArtifact? {
        let lines = sums.split(whereSeparator: \.isNewline).filter { $0.dropFirst(64) == "  " + path }
        guard lines.count == 1, let line = lines.first else { return nil }
        return ReleaseArtifact(url: root.appendingPathComponent(path), sha256: String(line.prefix(64)))
    }

    private static func json(_ endpoint: URL) async throws -> [String: Any]? {
        let request = URLRequest(url: endpoint, cachePolicy: .reloadRevalidatingCacheData, timeoutInterval: 15)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse, response.url?.scheme == "https",
              response.url?.host == endpoint.host else { throw EngineFailure("The update check returned an unexpected response.") }
        if response.statusCode == 204 { return nil }
        guard response.statusCode == 200 else { throw EngineFailure("The update check couldn’t finish.") }
        return try JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func macArchitecture(_ app: ManagedApp) -> String {
        let supported = Bundle(path: app.path)?.executableArchitectures ?? []
        return supported.contains(NSNumber(value: NSBundleExecutableArchitectureARM64)) &&
            ReleaseArtifact.nativeArchitecture == "arm64" ? "arm64" : "x64"
    }
}

import Foundation
import Testing
@testable import EvergreenKit

struct ReleaseFallbackTests {
    private let digest = String(repeating: "a", count: 64)

    @Test func skipsAnUnusableDMGWhenTheSameReleaseHasAVerifiedZip() throws {
        let repository = try #require(ReleaseRepository("example/project"))
        func asset(_ name: String, hash: String?) -> ReleaseRepository.Asset {
            .init(name: name, state: "uploaded",
                  browser_download_url: URL(string: "https://github.com/example/project/releases/download/v2.0/\(name)")!,
                  digest: hash)
        }
        let release = ReleaseRepository.Release(tag_name: "v2.0", draft: false, prerelease: false,
                                                assets: [asset("App.dmg", hash: nil), asset("App.zip", hash: "sha256:" + digest)])
        let result = repository.publishedRelease(release, architecture: "arm64")
        #expect(result.artifact?.url.lastPathComponent == "App.zip")
    }

    @Test func triesOtherStableFeedsForTheExactAnnouncedVersion() async throws {
        let repository = try #require(ReleaseRepository("example/project"))
        let feed = try #require(ElectronUpdateFeed(config: "provider: generic\nurl: https://example.com", architecture: "arm64"))
        let sources: [ReleaseSource] = [.electron(feed, explicit: false), .github(repository, explicit: false), .publicCatalog]
        let zip = try #require(ReleaseArtifact(url: URL(string: "https://example.com/App.zip"), sha256: digest))
        let result = try await ReleaseResolver.resolve(sources: sources, installedVersion: "1.0") { source in
            switch source {
            case .electron: .resolved(PublishedRelease(version: "2.0", artifact: nil))
            case .github: .resolved(PublishedRelease(version: "v2.0", artifact: zip))
            default: .unavailable
            }
        }
        #expect(result?.release.artifact == zip)
        #expect(result?.source.repository == repository)
    }

    @Test func neverSupplementsAnExplicitMappingOrCustomChannel() async throws {
        let repository = try #require(ReleaseRepository("example/project"))
        let config = "provider: generic\nurl: https://example.com\nchannel: beta"
        let beta = try #require(ElectronUpdateFeed(config: config, architecture: "arm64"))
        let sources: [ReleaseSource] = [.github(repository, explicit: true), .electron(beta, explicit: false)]
        for primary in sources {
            let result = try await ReleaseResolver.resolve(sources: [primary, .publicCatalog], installedVersion: "1.0") { source in
                #expect(!source.isPublicCatalog)
                return .resolved(PublishedRelease(version: "2.0", artifact: nil))
            }
            #expect(result?.release.version == "2.0")
            #expect(result?.release.artifact == nil)
        }
    }

    @Test func checksummedCatalogDownloadsCanUseOpaqueLinksAndCompressedArchives() throws {
        for ending in ["latest", "get.php?id=123", "App.tar.gz", "App.tar.xz", "App.tbz"] {
            let url = try #require(URL(string: "https://example.com/\(ending)"))
            #expect(ReleaseArtifact(catalogURL: url, hash: digest, format: nil) != nil)
            #expect(ReleaseArtifact(catalogURL: url, hash: "no_check", format: nil) == nil)
        }
        for ending in ["App.pkg", "App.exe", "App.sh", "App.mpkg", "App.zip.sh"] {
            let url = try #require(URL(string: "https://example.com/\(ending)"))
            #expect(ReleaseArtifact(catalogURL: url, hash: digest, format: nil) == nil)
        }
    }

    @Test func selectsOnlyThePinnedReleaseForThisMac() throws {
        let arm: [String: Any] = [
            "version": "2.0", "url": "https://example.com/arm.dmg", "sha256": String(repeating: "b", count: 64),
        ]
        let intel: [String: Any] = [
            "version": "1.8", "url": "https://example.com/intel.dmg", "sha256": String(repeating: "c", count: 64),
            "depends_on": ["arch": [["type": "intel"]]],
        ]
        let row: [String: Any] = [
            "token": "example", "version": "3.0", "deprecated": false, "disabled": false,
            "url": "https://example.com/download", "sha256": digest,
            "artifacts": [["app": ["Example.app"]], ["uninstall": [["quit": "com.example.app"]]]],
            "depends_on": ["arch": [["type": "arm"]]],
            "variations": ["arm64_sequoia": arm, "sequoia": intel],
        ]
        let data = try JSONSerialization.data(withJSONObject: [row])
        func offer(_ version: Int, _ architecture: String) throws -> PublishedRelease? {
            let catalog = try HomebrewCatalog(data: data, architecture: architecture, macOS: version)
            return catalog.release(bundleID: "com.example.app", appPath: "/Applications/Example.app", installed: "1.0")
        }
        #expect(try offer(27, "arm64")?.version == "3.0")
        #expect(try offer(26, "arm64")?.artifact?.format == .detect)
        #expect(try offer(27, "x64") == nil)
        #expect(try offer(15, "arm64")?.version == "2.0")
        #expect(try offer(15, "arm64")?.artifact?.url.lastPathComponent == "arm.dmg")
        #expect(try offer(15, "x64")?.version == "1.8")
        #expect(try offer(15, "x64")?.artifact?.url.lastPathComponent == "intel.dmg")
        #expect(try offer(99, "arm64") == nil)
    }

    @Test func catalogOffersWithNoSafeInstallerKeepTheirListingAfterRefresh() async throws {
        let page = try #require(HomebrewCatalog.listing("example@5"))
        #expect(HomebrewCatalog.listing("../different") == nil)
        let release = PublishedRelease(version: "2.0", artifact: nil, catalogPage: page)
        let feed = try #require(ElectronUpdateFeed(config: "provider: generic\nurl: https://example.com", architecture: "arm64"))
        let sources: [ReleaseSource] = [.electron(feed, explicit: false), .publicCatalog]
        let match = try await ReleaseResolver.resolve(sources: sources, installedVersion: "1.0") { source in
            .resolved(source.isPublicCatalog ? release : PublishedRelease(version: "2.0", artifact: nil))
        }
        let resolved = try #require(match)
        #expect(resolved.manualAction == .openRelease(page))
        let original = UpdateItem(name: "Example", bundleID: "com.example.app", path: "/Applications/Example.app",
                                  installedVersion: "1.0", isRunning: false, isMacAppStoreApp: false,
                                  status: .readyToCheck, action: .openApp)
        var result = original
        result.status = .newerRelease
        result.action = resolved.manualAction
        result.offeredVersion = "2.0"
        let cache = UpdateCheckCache(attemptedAt: .now, checkedAt: .now, items: [result])
        let data = try JSONEncoder().encode(cache)
        let decoded = try JSONDecoder().decode(UpdateCheckCache.self, from: data)
        #expect(decoded.restore(into: [original]) == [result])
    }
}

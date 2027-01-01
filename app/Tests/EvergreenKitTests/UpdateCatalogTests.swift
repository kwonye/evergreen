import Foundation
import Testing
@testable import EvergreenKit

struct UpdateCatalogTests {
    @Test func aChangedCommandOfferCannotReplaceTheVersionApprovedInReview() throws {
        let app = sample(path: "/Fixtures/Canvas.app")
        let runner = UpdaterProcess { args, _ in
            #expect(args == ["/check"])
            return processOutput(stdout: #"{"state":"available","target_version":"3"}"#)
        }
        let adapter = UpdateBackend(kind: .command, process: runner, checkArguments: ["/check"])
        #expect(throws: EngineFailure("This update changed. Check for updates again.")) {
            try UpdateCatalog.recheck(app, using: adapter, reviewedVersion: "2")
        }
        #expect(try UpdateCatalog.recheck(app, using: adapter, reviewedVersion: "3").target == "3")
        let current = UpdaterProcess { _, _ in processOutput(stdout: #"{"state":"current"}"#) }
        let withdrawn = UpdateBackend(kind: .command, process: current, checkArguments: ["/check"])
        #expect(try UpdateCatalog.recheck(app, using: withdrawn, reviewedVersion: "2").state == .current)
    }

    @Test func studioPatchMatchesSignedBuildAndSelectsTheMacArchive() throws {
        let hash = String(repeating: "a", count: 64)
        let origin = "https://dl.google.com/android/studio/install"
        let xml = Data("""
        <content>
          <item><version>2026.3.1.5</version><build>AI-263.5</build><channel>Canary</channel></item>
          <item><version>2026.2.2.8</version><build>AI-262.8</build><channel>Release</channel></item>
          <item><version>2026.2.2.11</version><build>AI-262.11</build><channel>Patch</channel>
            <download><link>\(origin)/studio-mac.dmg</link><checksum>\(hash)</checksum></download>
            <download><link>\(origin)/studio-mac_arm.dmg</link><checksum>\(hash)</checksum></download>
          </item>
        </content>
        """.utf8)
        for (architecture, file) in [("arm64", "studio-mac_arm.dmg"), ("x64", "studio-mac.dmg")] {
            let release = try #require(try VendorUpdateFeed.androidStudioRelease(xml, installedBuild: "AI-262.8", architecture: architecture))
            #expect(release.artifact?.url.lastPathComponent == file)
            #expect(release.version == "2026.2.2.11")
            let installed = BundleMetadata(version: "2026.2", build: "AI-262.8", executable: "", fingerprint: "",
                                           hints: [], executableSource: "plist")
            #expect(release.target(version: "2026.2", build: "AI-262.11", installed: installed) == "AI-262.11")
            #expect(release.target(version: "2026.2", build: "AI-262.9", installed: installed) == nil)
        }
        let current = try #require(try VendorUpdateFeed.androidStudioRelease(xml, installedBuild: "AI-262.11", architecture: "arm64"))
        #expect(current.compare(to: "2026.2") == .orderedSame)
        #expect(try VendorUpdateFeed.androidStudioRelease(xml, installedBuild: "AI-263.5", architecture: "arm64") == nil)
    }

    @Test func releasePageAcceptsOnlyGitHubRepositoryPaths() throws {
        let official = try #require(ReleaseRepository("https://github.com/owner/project/releases"))
        #expect(official == ReleaseRepository("owner/project"))
        #expect(official == ReleaseRepository("https://github.com/owner/project/releases/latest"))
        #expect(ReleaseRepository("https://github.com.evil.test/owner/project") == nil)
        #expect(ReleaseRepository("https://github.com/owner/project/issues") == nil)
        #expect(ReleaseRepository("https://someone@github.com/owner/project") == nil)
    }

    @Test func comparisonAvoidsGuessingOnCustomReleaseTags() {
        #expect(ReleaseRepository.compare("v2.10", installed: "2.9.7") == .orderedDescending)
        #expect(ReleaseRepository.compare("2.10", installed: "2.10.0") == .orderedSame)
        #expect(ReleaseRepository.compare("2.10", installed: "2.10.1") == .orderedAscending)
        #expect(ReleaseRepository.compare("mac-arm64-v2.9", installed: "2.9.0") == nil)
        #expect(ReleaseRepository.compare("v2.10-rc.1", installed: "2.10.0") == nil)
    }

    @Test func updaterOutputDoesNotTurnUnknownIntoCurrent() {
        #expect(UpdateCatalog.systemLabels("Finding available software") == [])
        #expect(UpdateCatalog.systemLabels("  * Label: macOS 27.1-26B101\n    Title: macOS 27.1, Version: 27.1") == ["macOS 27.1-26B101"])
        #expect(UpdateCatalog.microsoftVersions("Checking for updates...") == nil)
        #expect(UpdateCatalog.microsoftVersions("No updates available") == [:])
        #expect(UpdateCatalog.dockerStatus("Docker Desktop is not running") == nil)
        #expect(UpdateCatalog.dockerStatus("An update is available") == .available)
    }

    @Test func dockerReadOnlyCheckDoesNotAdvertiseAnUpdateWhenCurrent() throws {
        let app = sample(id: "com.docker.docker")
        let runner = UpdaterProcess { args, _ in
            #expect(args == ["/docker", "desktop", "update", "--check-only"])
            return processOutput(stdout: "Docker Desktop 4.103.0 is already the latest version\n")
        }
        let backend = UpdateBackend(kind: .docker, process: runner, executable: "/docker")
        #expect(try backend.check(app).state == .current)
    }

    @Test func dockerUnknownDoesNotAdvertiseAnInstall() throws {
        let runner = UpdaterProcess { _, _ in processOutput(stdout: "Docker Desktop is not running") }
        let backend = UpdateBackend(kind: .docker, process: runner, executable: "/docker")
        #expect(try backend.check(sample(id: "com.docker.docker")).state == .unknown)
        #expect(UpdateCatalog.dockerStatus("Docker Desktop is not up to date") != .current)
        #expect(UpdateCatalog.dockerStatus("Unable to check whether Docker Desktop is up to date") == nil)
        #expect(UpdateCatalog.dockerStatus("Docker Desktop 4.103.0 is already the latest version") == .current)
        #expect(UpdateCatalog.dockerStatus("A new update is available: 4.104.0") == .available)
        #expect(UpdateCatalog.dockerStatus("An update is available\nNo updates available") == nil)
    }

    @Test func googleUpdateListIsExactAndProductScoped() {
        let listing = """
        Available updates: (
            {
            kServerProductID = "com.google.Chrome";
            kServerDisplayVersion = "142.0.1.2";
            kServerVersion = "142.0.1.2";
            }
        )
        """
        #expect(UpdateBackend.googleUpdateList("Available updates: (\n)\n", productID: "com.google.Chrome")?.state == .current)
        #expect(UpdateBackend.googleUpdateList(listing, productID: "com.google.chrome")?.target == "142.0.1.2")
        for malformed in [listing + "\nUnexpected output", listing.replacingOccurrences(of: "com.google.Chrome", with: "com.google.Chrome.beta"),
                          listing.replacingOccurrences(of: "kServerVersion", with: "kServerOther"),
                          listing.replacingOccurrences(of: "142.0.1.2", with: "unverified"), "No updates available", ""] {
            #expect(UpdateBackend.googleUpdateList(malformed, productID: "com.google.Chrome") == nil)
        }
    }

    @Test func runtimeSparkleFeedsOnlyUseSupportedStableChannels() {
        let tailscale = "io.tailscale.ipn.macsys"
        #expect(BackendRegistry.stableSparkleFeed(bundleID: tailscale, version: "1.106.5")?.absoluteString
                == "https://pkgs.tailscale.com/stable/appcast.xml")
        #expect(BackendRegistry.stableSparkleFeed(bundleID: tailscale, version: "1.107.0") == nil)
        #expect(BackendRegistry.stableSparkleFeed(bundleID: "io.tailscale.ipn.macos", version: "1.106.5") == nil)
        let ghostty = "com.mitchellh.ghostty"
        #expect(BackendRegistry.stableSparkleFeed(bundleID: ghostty, version: "1.4.0")?.absoluteString
                == "https://release.files.ghostty.org/appcast.xml")
        #expect(BackendRegistry.stableSparkleFeed(bundleID: ghostty, version: "nightly") == nil)
        #expect(BackendRegistry.stableSparkleFeed(bundleID: ghostty, version: "1.5.0-beta.1") == nil)
    }

    @Test func chatGPTUsesTheFeedForTheInstalledArchitecture() {
        let arm = NSNumber(value: NSBundleExecutableArchitectureARM64)
        let intel = NSNumber(value: NSBundleExecutableArchitectureX86_64)
        #expect(BackendRegistry.chatGPTFeed(architectures: [arm])?.lastPathComponent == "appcast.xml")
        #expect(BackendRegistry.chatGPTFeed(architectures: [intel])?.lastPathComponent == "appcast-x64.xml")
        #expect(BackendRegistry.chatGPTFeed(architectures: []) == nil)
    }

    @Test(arguments: [Int32(0), 2, 4])
    func sparkleFeedOverridePreservesProbeOutcome(exitCode: Int32) throws {
        let app = sample()
        let feed = try #require(URL(string: "https://example.com/appcast.xml"))
        let process = UpdaterProcess { arguments, _ in
            #expect(arguments == ["/sparkle", app.path, "--probe", "--user-agent-name", "Evergreen",
                                  "--feed-url", feed.absoluteString])
            return processOutput(code: exitCode)
        }
        let backend = UpdateBackend(kind: .sparkle, process: process, executable: "/sparkle", sparkleFeed: feed)
        let result = try backend.check(app, interactiveCatalog: true)
        #expect(result.state == (exitCode == 4 ? .current : .available))
        #expect(result.requiresUserAction == (exitCode == 2))
    }

    @Test func sparkleInstallsFromTheSelectedFeed() throws {
        let app = sample()
        let feed = try #require(URL(string: "https://example.com/appcast.xml"))
        let process = UpdaterProcess { arguments, _ in
            #expect(arguments == ["/sparkle", app.path, "--check-immediately", "--user-agent-name", "Evergreen",
                                  "--feed-url", feed.absoluteString, "--interactive"])
            return processOutput(code: 0)
        }
        let backend = UpdateBackend(kind: .sparkle, process: process, executable: "/sparkle",
                                    sparkleFeed: feed, interactiveInstallation: true)
        #expect(try backend.apply(app)?.outcome == "completed")
    }

    @Test func publicCaskRequiresOneMatchingAppAndBundleID() throws {
        let data = Data("""
        [{
          "version": "3.0", "deprecated": false, "disabled": false,
          "artifacts": [
            {"app": ["Nested/Vendor App.app", {"target": "Example.app"}]},
            {"uninstall": [{"quit": ["com.example.app"]}]}
          ],
          "variations": {"arm64_linux": {"version": "4.0"}}
        }]
        """.utf8)
        let catalog = try HomebrewCatalog(data: data)
        #expect(catalog.release(bundleID: "com.example.app", appPath: "/Applications/Example.app", installed: "2.0")?.version == "3.0")
        #expect(catalog.release(bundleID: "com.example.app", appPath: "/Applications/Example.app", installed: "3.0")?.version == "3.0")
        #expect(catalog.release(bundleID: "com.example.app", appPath: "/Applications/Example.app", installed: "4.0")?.version == "3.0")
        #expect(catalog.release(bundleID: "com.other.app", appPath: "/Applications/Example.app", installed: "2.0") == nil)
        #expect(catalog.release(bundleID: "com.example.app", appPath: "/Applications/Vendor App.app", installed: "2.0") == nil)
    }

    @Test func exactCatalogMatchResolvesCurrentInstalledApps() async throws {
        let rows: [[String: Any]] = [[
            "version": "3.2,189", "deprecated": false, "disabled": false,
            "artifacts": [["app": ["Sample.app"]], ["uninstall": [["quit": "com.example.App"]]]],
        ]]
        let catalog = try HomebrewCatalog(data: JSONSerialization.data(withJSONObject: rows))
        for version in ["3.2", "3.3"] {
            let result = try await ReleaseResolver.resolve(sources: [.publicCatalog], for: sample(),
                                                           installedVersion: version) { catalog }
            #expect(result?.release.version == "3.2")
            #expect(result?.release.artifact == nil)
        }
        let unmatched = try await ReleaseResolver.resolve(sources: [.publicCatalog], for: sample(id: "different.app"),
                                                          installedVersion: "3.2") { catalog }
        #expect(unmatched == nil)
    }

    @Test(arguments: [false, true])
    func scheduledReleaseRetainsCurrentRunningCopy(buildOnly: Bool) async throws {
        let root = temporaryURL()
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = root.appendingPathComponent("Sample.app")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let app = sample(path: try #require(canonicalPath(bundle.path)))
        let metadata = BundleMetadata(version: buildOnly ? "" : "1.0", build: "1.0", executable: app.metadata.executable,
                                      fingerprint: "", hints: [], executableSource: "plist")
        let running = ManagedApp(bundleID: app.bundleID, name: app.name, path: app.path, processes: app.processes,
                                 metadata: metadata, stale: false)
        let closed = ManagedApp(bundleID: app.bundleID, name: app.name, path: app.path, processes: [],
                                metadata: metadata, stale: false)
        let rows = Data("""
        [{"version":"1.0","deprecated":false,"disabled":false,
          "artifacts":[{"app":["Sample.app"]},{"uninstall":[{"quit":"com.example.App"}]}]}]
        """.utf8)
        let listing = try HomebrewCatalog(data: rows)
        let unmatched = try HomebrewCatalog(data: Data("[]".utf8))
        let process = UpdaterProcess(searchPath: root.path) { _, _ in processOutput() }
        let catalog = try UpdateCatalog(configURL: nil, stateDirectory: root, process: process)
        let results = try await catalog.scheduledReleases([running], only: [], fetchCatalog: { listing })
        #expect(results.map(\.status) == [.current])
        #expect(results.map(\.backend) == ["release"])
        #expect(results.map(\.path) == [app.path])
        #expect(try await catalog.scheduledReleases([running], only: [], fetchCatalog: { unmatched }).isEmpty)
        #expect(try await catalog.scheduledReleases([closed], only: [], fetchCatalog: { listing }).isEmpty)

        let config = root.appendingPathComponent("config.json")
        try Data(#"{"restart_unmanaged":true,"restart_current":true}"#.utf8).write(to: config)
        let restart = try UpdateCatalog(configURL: config, stateDirectory: root, process: process)
        #expect(try await restart.scheduledReleases([running], only: [], fetchCatalog: { listing }).isEmpty)
    }

    @Test func missingDownloadUsesOnlyMatchingVerifiedRelease() async throws {
        let repo = try #require(ReleaseRepository("example/app"))
        let sources: [ReleaseSource] = [.github(repo, explicit: false), .publicCatalog]
        let artifact = try #require(ReleaseArtifact(url: URL(string: "https://example.com/Example.dmg"),
                                                    sha256: String(repeating: "b", count: 64)))
        for alternative in ["2.0.0", "2.1.0", "1.9.0", "2.0.0+4"] {
            let resolved = try await ReleaseResolver.resolve(sources: sources, installedVersion: "1.0") { source in
                if source.isPublicCatalog { return .resolved(PublishedRelease(version: alternative, artifact: artifact)) }
                return .resolved(PublishedRelease(version: "v2.0.0", artifact: nil))
            }
            let matches = alternative == "2.0.0"
            #expect(resolved?.release.version == (matches ? "2.0.0" : "v2.0.0"))
            #expect(resolved?.release.artifact == (matches ? artifact : nil))
        }
        let rolling = try #require(ReleaseArtifact(catalogURL: artifact.url, hash: "no_check", format: nil))
        let unpinned = try await ReleaseResolver.resolve(sources: sources, installedVersion: "1.0") { source in
            .resolved(PublishedRelease(version: "2.0", artifact: source.isPublicCatalog ? rolling : nil))
        }
        #expect(unpinned?.release.artifact == nil)
        #expect(unpinned?.source.repository == repo)
    }

    @Test func replacementRequiresAnExistingDirectoryInAWritableParent() throws {
        let folder = temporaryURL()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = folder.appendingPathComponent("App.app")
        let link = folder.appendingPathComponent("Link.app")
        let file = folder.appendingPathComponent("File.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: app)
        try Data().write(to: file)
        #expect(ReleaseInstaller.canStageReplacement(at: app.path))
        #expect(!ReleaseInstaller.canStageReplacement(at: link.path))
        #expect(!ReleaseInstaller.canStageReplacement(at: file.path))
        #expect(!ReleaseInstaller.canStageReplacement(at: folder.appendingPathComponent("Missing.app").path))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        #expect(!ReleaseInstaller.canStageReplacement(at: app.path))
    }

    @Test func oldEditorNameRequiresPinnedProductionArchiveAndExactIdentity() throws {
        let id = "com.todesktop.230313mzl4w4u92"
        let hash = String(repeating: "a", count: 64)
        let cask: [String: Any] = [
            "token": "grok-build-app", "version": "3.4.5", "disabled": false, "deprecated": false,
            "url": "https://downloads.cursor.com/production/build/Cursor.zip", "sha256": hash,
            "artifacts": [["app": ["Grok Build.app"]], ["zap": [["trash": [
                "~/Library/Preferences/\(id).plist",
                "~/Library/Saved Application State/todesktop.com.ToDesktop-Installer.savedState",
            ]]]]],
        ]
        for (override, allowed) in [([String: String](), true), (["sha256": "no_check"], false),
                                    (["url": "https://example.com/production/build/Cursor.zip"], false),
                                    (["token": "unrelated"], false)] {
            let row = cask.merging(override) { _, new in new }
            let catalog = try HomebrewCatalog(data: JSONSerialization.data(withJSONObject: [row]))
            let path = "/Applications/Cursor.app"
            let offer = catalog.release(bundleID: id, appPath: path, installed: "3.0.0")
            #expect((offer?.artifact != nil) == allowed)
            #expect(catalog.release(bundleID: id, appPath: path, installed: "3.0.0-beta.2") == nil)
            #expect(catalog.release(bundleID: "other", appPath: path, installed: "3.0.0") == nil)
            #expect(catalog.release(bundleID: id, appPath: "/Applications/Other.app", installed: "3.0.0") == nil)
        }
    }

    @Test(arguments: [Int32(0), 2, 3, 4])
    func scheduledClosedSparkleAppInstallsOnlyUnattendedUpdates(probe: Int32) async throws {
        let folder = temporaryURL()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = URL(fileURLWithPath: try #require(canonicalPath(folder.path)))
        let bundle = root.appendingPathComponent("Closed.app")
        let contents = bundle.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("Frameworks/Sparkle.framework"),
                                                withIntermediateDirectories: true)
        let executable = contents.appendingPathComponent("MacOS/Sample")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let info = ["SUFeedURL": "https://example.com/appcast.xml", "CFBundleIdentifier": "com.example.App",
                    "CFBundleExecutable": "Sample", "CFBundleShortVersionString": "1.0", "CFBundleVersion": "10"]
        let plist = contents.appendingPathComponent("Info.plist")
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: plist)
        let config = root.appendingPathComponent("config.json")
        let runner = UpdaterProcess(searchPath: root.path) { arguments, _ in
            if arguments.first == "/usr/bin/codesign", arguments.last == bundle.path {
                return processOutput(stderr: "TeamIdentifier=FIXTURE")
            }
            guard arguments.first == "/usr/bin/true" else { return processOutput(code: 1) }
            if arguments.contains("--probe") {
                #expect(arguments == ["/usr/bin/true", bundle.path, "--probe", "--user-agent-name", "Evergreen"])
                let installed = try BundleMetadata.read(bundle.path, observed: []).version
                return processOutput(code: installed == "2.0" ? 4 : (probe == 3 ? 0 : probe))
            }
            if probe == 3 { return processOutput(code: 3) }
            #expect(probe == 0)
            #expect(arguments == ["/usr/bin/true", bundle.path, "--check-immediately", "--user-agent-name", "Evergreen"])
            var updated = info
            updated["CFBundleShortVersionString"] = "2.0"
            try PropertyListSerialization.data(fromPropertyList: updated, format: .xml, options: 0).write(to: plist)
            return processOutput()
        }
        let running = sample(path: bundle.path, hints: ["sparkle"])
        let app = ManagedApp(bundleID: running.bundleID, name: running.name, path: running.path,
                             processes: [], metadata: try BundleMetadata.read(bundle.path, observed: []), stale: false)
        try Data(#"{"sparkle_cli":"/usr/bin/true"}"#.utf8).write(to: config)
        let catalog = try UpdateCatalog(configURL: config, stateDirectory: root, process: runner)
        let result = try await catalog.scheduledReleases([app], only: [])
        if probe == 0 {
            #expect(result.map(\.status) == [.updated])
            #expect(result.first?.after == "2.0")
        } else if probe == 3 {
            #expect(result.map(\.status) == [.deferred])
            #expect(result.first?.needsApp == true)
        } else if probe == 2 {
            #expect(result.map(\.status) == [.unsupported])
        } else {
            #expect(result.isEmpty)
        }
        #expect(try await catalog.scheduledReleases([running], only: []).isEmpty)
        #expect(try await catalog.scheduledReleases([app], only: ["another.id"]).isEmpty)
        try Data(#"{"sparkle_cli":"/usr/bin/true","whitelist":["com.example.App"]}"#.utf8).write(to: config)
        let excluded = try UpdateCatalog(configURL: config, stateDirectory: root, process: runner)
        #expect(try await excluded.scheduledReleases([app], only: []).isEmpty)
    }

    @Test func publicCaskSkipsAmbiguousIdentitiesAndInconsistentVersions() throws {
        let cask: [String: Any] = [
            "version": "3.0", "deprecated": false, "disabled": false,
            "artifacts": [["app": ["Example.app"]], ["uninstall": [["quit": "com.example.app"]]]],
        ]
        let alternatives: [[String: Any]] = [
            ["version": "latest"],
            ["disabled": true],
            ["variations": ["sonoma": ["version": "2.0"]]],
            ["artifacts": [["app": ["Example.app"]],
                           ["uninstall": [["quit": ["com.example.app", "com.example.helper"]]]]]],
        ]
        let candidates = [[cask, cask]] + alternatives.map { change in [cask.merging(change) { _, replacement in replacement }] }
        for entries in candidates {
            let catalog = try HomebrewCatalog(data: JSONSerialization.data(withJSONObject: entries))
            #expect(catalog.release(bundleID: "com.example.app", appPath: "/Applications/Example.app", installed: "1.0") == nil)
        }
    }

    @Test func publicReleaseRequiresAnUnambiguousArchiveAndExplicitIntegrityPolicy() throws {
        let hash = String(repeating: "a", count: 64)
        let app: [[String: Any]] = [["app": ["Example.app"], "target": "/Applications/Example.app"],
                                   ["uninstall": [["quit": "com.example.app"]]]]
        let cask: [String: Any] = [
            "version": "3.0", "deprecated": false, "disabled": false,
            "url": "https://example.com/download.dmg", "sha256": hash, "artifacts": app,
        ]
        let variants: [([String: Any], Bool)] = [
            ([:], true),
            (["sha256": "no_check"], true),
            (["sha256": "invalid"], false),
            (["url": "http://example.com/download.dmg", "sha256": "no_check"], false),
            (["url": "https://example.com/download.zip"], true),
            (["url": "https://example.com/download.pkg"], false),
            (["variations": ["tahoe": ["sha256": String(repeating: "b", count: 64)]]], false),
            (["artifacts": app + [["postflight_steps": []]]], false),
        ]
        for (changes, installable) in variants {
            let row = cask.merging(changes) { _, replacement in replacement }
            let catalog = try HomebrewCatalog(data: JSONSerialization.data(withJSONObject: [row]))
            let release = try #require(catalog.release(bundleID: "com.example.app",
                                                           appPath: "/Applications/Example.app", installed: "2.0"))
            #expect(release.version == "3.0")
            #expect((release.artifact != nil) == installable)
        }
    }

    @Test func catalogMatchesVendorArchivesToInstalledBundles() throws {
        let hash = String(repeating: "a", count: 64)
        func catalog(_ name: String, _ id: String, _ url: String, version: String, hash: String) throws -> HomebrewCatalog {
            let cask: [String: Any] = [
                "version": version, "deprecated": false, "disabled": false, "url": url, "sha256": hash,
                "artifacts": [["app": [name + ".app"]], ["uninstall": [["quit": id]]]],
            ]
            return try HomebrewCatalog(data: JSONSerialization.data(withJSONObject: [cask]), architecture: "arm64")
        }
        let catalogWithBuild = try catalog("Studio", "org.example.studio", "https://example.com/Studio.dmg",
                                           version: "9.9.0.4841", hash: hash)
        func offer(_ installed: String) -> PublishedRelease? {
            catalogWithBuild.release(bundleID: "org.example.studio", appPath: "/Applications/Studio.app", installed: installed)
        }
        #expect(offer("9.7.1")?.version == "9.9.0.4841")
        #expect(offer("9.7.1")?.alternateBundleVersion == "9.9.0")
        #expect(offer("9.9.0")?.version == "9.9.0")
        #expect(offer("9.9.0")?.artifact == nil)
        #expect(offer("9.9.0.4840")?.version == "9.9.0.4841")
        #expect(offer("9.9.0.4840")?.alternateBundleVersion == nil)

        for (query, format) in [("extension=zip", ReleaseArtifact.Format.zip), ("format=DMG", .dmg)] {
            let indexed = try catalog("Notes", "org.example.notes", "https://downloads.example.org/latest?" + query,
                                      version: "2.0", hash: hash)
            let offer = indexed.release(bundleID: "org.example.notes", appPath: "/Applications/Notes.app", installed: "1.0")
            #expect(offer?.artifact?.format == format)
            #expect(offer?.artifact?.checksum == .sha256(hash))
        }
        let withBuild = try catalog("Studio", "org.example.studio", "https://example.com/Studio.dmg",
                                    version: "3.2,411", hash: hash)
        #expect(withBuild.release(bundleID: "org.example.studio", appPath: "/Applications/Studio.app", installed: "3.1")?.version == "3.2")
        #expect(ReleaseRepository.compare("4215", installed: "999") == .orderedDescending)
        #expect(ReleaseRepository.compare("4215", installed: "4.0") == nil)
        let rolling = try catalog("Mixer", "org.example.mixer", "https://downloads.example.org/current.zip",
                                  version: "2.0", hash: "no_check")
        let archive = rolling.release(bundleID: "org.example.mixer", appPath: "/Applications/Mixer.app", installed: "1.0")
        #expect(archive?.artifact?.checksum == .installedPublisher)
    }

    @Test func firefoxRequiresUniqueChecksumForMatchingLocale() {
        let root = URL(string: "https://archive.mozilla.org/pub/firefox/releases/161.0.1/")!
        let path = "mac/en-GB/Firefox 161.0.1.dmg"
        let sum = String(repeating: "a", count: 64) + "  " + path
        #expect(VendorUpdateFeed.firefoxArtifact(root: root, path: path, sums: sum)?.format == .dmg)
        #expect(VendorUpdateFeed.firefoxArtifact(root: root, path: path, sums: sum + "\n" + sum) == nil)
        #expect(VendorUpdateFeed.firefoxArtifact(root: root, path: path, sums: sum.replacingOccurrences(of: "en-GB", with: "en-US")) == nil)
    }

    @Test func configuredGitHubReleaseRequiresASingleAssetFromTheSameRelease() throws {
        let repository = try #require(ReleaseRepository("owner/project"))
        let asset: [String: Any] = [
            "name": "Example.dmg", "state": "uploaded", "digest": "sha256:" + String(repeating: "a", count: 64),
            "browser_download_url": "https://github.com/owner/project/releases/download/v3.0/Example.dmg",
        ]
        let mismatched = asset.merging(
            ["browser_download_url": "https://github.com/other/project/releases/download/v3.0/Example.dmg"]
        ) { _, replacement in replacement }
        for (assets, installable) in [([asset], true), ([asset, asset], false), ([mismatched], false)] {
            let row: [String: Any] = ["tag_name": "v3.0", "draft": false, "prerelease": false, "assets": assets]
            let data = try JSONSerialization.data(withJSONObject: row)
            let release = try #require(try repository.publishedRelease(from: data))
            #expect(release.version == "v3.0")
            #expect((release.artifact != nil) == installable)
        }
    }

    @Test(arguments: ["arm64", "x64"])
    func homebrewReleaseSelectsThePinnedArchitectureVariant(architecture: String) throws {
        let row: [String: Any] = [
            "version": "3.0", "deprecated": false, "disabled": false,
            "url": "https://example.com/Example-arm64.dmg", "sha256": String(repeating: "a", count: 64),
            "artifacts": [
                ["app": ["Example.app"]], ["uninstall": [["quit": "com.example.app"]]],
                ["binary": ["$APPDIR/Example.app/Contents/MacOS/example"]],
            ],
            "variations": ["sonoma": ["url": "https://example.com/Example-x64.dmg", "sha256": String(repeating: "b", count: 64)]],
        ]
        let data = try JSONSerialization.data(withJSONObject: [row])
        let catalog = try HomebrewCatalog(data: data, architecture: architecture)
        let release = catalog.release(bundleID: "com.example.app", appPath: "/Applications/Example.app", installed: "2.0")
        #expect(release?.artifact?.url.lastPathComponent == "Example-\(architecture).dmg")
    }

    @Test(arguments: ["arm64", "x64"])
    func rollingCatalogArchiveUsesTheMatchingMacVariant(architecture: String) throws {
        let row: [String: Any] = [
            "version": "3.0", "deprecated": false, "disabled": false, "sha256": "no_check",
            "url": "https://downloads.example.org/MixerARM64.dmg",
            "artifacts": [["app": ["Mixer.app"]], ["uninstall": [["quit": "org.example.mixer"]]]],
            "variations": ["sonoma": ["url": "https://downloads.example.org/Mixer.dmg"]],
        ]
        let catalog = try HomebrewCatalog(data: JSONSerialization.data(withJSONObject: [row]), architecture: architecture)
        let release = catalog.release(bundleID: "org.example.mixer", appPath: "/Applications/Mixer.app", installed: "2.0")
        #expect(release?.artifact?.url.lastPathComponent == (architecture == "arm64" ? "MixerARM64.dmg" : "Mixer.dmg"))
    }

    @Test func checksumRejectsChangedDownload() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let artifact = try #require(ReleaseArtifact(url: URL(string: "https://example.com/example.dmg"),
            sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"))
        try Data("abc".utf8).write(to: file)
        try artifact.verify(file)
        try Data("abcd".utf8).write(to: file)
        #expect(throws: UpdateRequiresApp.self) { try artifact.verify(file) }
    }

    @Test(arguments: ["arm64", "x64"])
    func electronGitHubFeedMatchesChannelReleaseAndArchitecture(architecture: String) throws {
        let config = "owner: vendor\nrepo: desktop\nprovider: github\nreleaseType: release"
        let feed = try #require(ElectronUpdateFeed(config: config, architecture: architecture))
        #expect(feed.channel == "latest")
        #expect(ElectronUpdateFeed(config: config + "\nprivate: true", architecture: architecture) == nil)
        #expect(ElectronUpdateFeed(config: config + "\nhost: internal.example", architecture: architecture) == nil)
        let names = ["Desktop-4.2-arm64.zip", "Desktop-4.2-arm64.dmg", "Desktop-4.2-x64.zip", "Desktop-4.2-x64.dmg"]
        let assets = names.map { name in
            ReleaseRepository.Asset(name: name, state: "uploaded",
                                    browser_download_url: URL(string: "https://github.com/vendor/desktop/releases/download/v4.2/\(name)")!,
                                    digest: "sha256:" + String(repeating: "a", count: 64))
        }
        let stable = ReleaseRepository.Release(tag_name: "v4.2", draft: false, prerelease: false, assets: assets)
        let files = "files:\n" + names.map { "  - url: \($0)\n" }.joined()
        let manifest = "version: '4.2'\n" + files
        #expect(feed.offer(from: manifest, release: stable)?.artifact?.url.lastPathComponent == "Desktop-4.2-\(architecture).dmg")
        #expect(feed.offer(from: "version: '4.1'\n" + files, release: stable) == nil)
        #expect(feed.offer(from: manifest + "stagingPercentage: 25\n", release: stable) == nil)
        let zipManifest = "version: '4.2'\nfiles:\n  - url: Desktop-4.2-\(architecture).zip\n"
        #expect(feed.offer(from: zipManifest, release: stable)?.artifact?.format == .zip)
        let other = architecture == "arm64" ? "x64" : "arm64"
        #expect(feed.offer(from: zipManifest.replacingOccurrences(of: architecture, with: other), release: stable) == nil)
    }

    @Test func genericElectronFeedSelectsTheChannelAndUsesManifestChecksum() throws {
        let config = "provider: generic\nurl: https://updates.example.com/desktop\nchannel: beta"
        let feed = try #require(ElectronUpdateFeed(config: config, architecture: "arm64"))
        guard case .manifest(let base) = feed.source else { Issue.record("Expected HTTPS feed"); return }
        #expect(base.absoluteString == "https://updates.example.com/desktop/beta-mac.yml")
        let digest = Data(repeating: 0x12, count: 64)
        let manifest = """
        version: 3.2.1
        files:
          - url: Example 3.2.1-x64.zip
            sha512: \(digest.base64EncodedString())
          - url: Example 3.2.1-arm64.zip
            sha512: \(digest.base64EncodedString())
            size: 1000
        """
        let release = try #require(feed.customOffer(from: Data(manifest.utf8), base: base))
        #expect(release.artifact?.url.absoluteString == "https://updates.example.com/desktop/Example%203.2.1-arm64.zip")
        #expect(release.artifact?.checksum == .sha512(digest))
        #expect(release.artifact?.size == 1000)
        #expect(feed.customOffer(from: Data((manifest + "\nstagingPercentage: 50").utf8), base: base) == nil)
        #expect(feed.customOffer(from: Data((manifest + "\n<<: *defaults").utf8), base: base) == nil)
        #expect(ElectronUpdateFeed(config: config.replacingOccurrences(of: "https:", with: "http:"),
                                  architecture: "arm64") == nil)
    }

    @Test func customSquirrelManifestChecksTheExplicitVersionAndChecksum() throws {
        let base = try #require(URL(string: "https://updates.example.com/releases.json"))
        let feed = try #require(ElectronUpdateFeed(manifestURL: base, architecture: "arm64"))
        let digest = String(repeating: "a", count: 64)
        let json = """
        {"currentRelease":"3.2.1","releases":[
          {"version":"3.2.1","updateTo":{"version":"3.2.1","url":"download/desktop","sha256":"\(digest)","size":200}}
        ]}
        """
        let release = try #require(feed.customOffer(from: Data(json.utf8), base: base))
        #expect(release.artifact?.url.path == "/download/desktop")
        #expect(release.artifact?.format == .zip)
        #expect(release.artifact?.checksum == .sha256(digest))
        #expect(feed.customOffer(from: Data(json.replacingOccurrences(of: "\"version\":\"3.2.1\",\"url\"",
                                                                       with: "\"version\":\"3.0\",\"url\"").utf8), base: base) == nil)
    }

    @Test func publicStoreListingHasToMatchBundlePlatformAndOS() {
        let mac = AppStoreCatalog.Listing(trackId: 10, bundleId: "example.app",
                                          version: "2.0", minimumOsVersion: "14.0", kind: "mac-software")
        let mobile = AppStoreCatalog.Listing(trackId: 10, bundleId: "example.app",
                                             version: "2.0", minimumOsVersion: "14.0", kind: "software")
        #expect(mobile.matchesUniversalPurchase(bundleID: mobile.bundleId))
        #expect(!mobile.matchesUniversalPurchase(bundleID: "different.app"))
        #expect(!mac.matchesUniversalPurchase(bundleID: mac.bundleId))
        #expect(mac.compareMacVersion(bundleID: "example.app", installed: "1.0", macOS: "14.2") == .orderedDescending)
        #expect(mac.compareMacVersion(bundleID: "example.app", installed: "1.0", macOS: "13.2") == nil)
        #expect(mac.compareMacVersion(bundleID: "other.app", installed: "1.0", macOS: "14.2") == nil)
        #expect(mac.compareMacVersion(bundleID: "example.app", installed: "2.0", macOS: "14.2") == .orderedSame)
        #expect(mobile.compareMacVersion(bundleID: "example.app", installed: "1.0", macOS: "14.2") == nil)
    }

    @Test func electronPrereleaseVersionsFollowSemanticPrecedence() {
        #expect(ReleaseRepository.compare("1.2.3-beta.10", installed: "1.2.3-beta.9") == .orderedDescending)
        #expect(ReleaseRepository.compare("1.2.3-beta.1", installed: "1.2.3") == .orderedAscending)
        #expect(ReleaseRepository.compare("1.2.3+build.2", installed: "1.2.3+build.1") == .orderedSame)
        #expect(ReleaseRepository.compare("1.2.3-beta.01", installed: "1.2.3-beta.1") == nil)
        #expect(ReleaseRepository.compare("release-3.7.2", installed: "3.7.1") == .orderedDescending)
        #expect(ReleaseRepository.compare("1.2.3.4.5", installed: "1.2.3.4.4") == .orderedDescending)
    }

    @Test func publicCaskResolvesHelperQuitIDsZapBundleIDsAndChannelVariants() throws {
        let hash = String(repeating: "a", count: 64)
        let rows: [[String: Any]] = [
            [
                "token": "chat", "version": "2.0", "deprecated": false, "disabled": false,
                "url": "https://example.com/Chat.dmg", "sha256": hash,
                "artifacts": [
                    ["app": ["Chat.app"]],
                    ["uninstall": [["quit": ["com.example.chat", "com.example.chat.helper.Renderer", "com.example.chat.helper-GPU"]]]],
                ],
            ],
            [
                "token": "notes", "version": "6.1,1791918634,984652b8", "deprecated": false, "disabled": false,
                "url": "https://example.com/Notes.dmg", "sha256": hash,
                "artifacts": [
                    ["app": ["Notes.app"]],
                    ["zap": [["trash": [
                        "~/Library/Application Support/com.apple.sharedfilelist/com.apple.LSSharedFileList.ApplicationRecentDocuments/md.notes.sfl*",
                        "~/Library/Preferences/md.Notes.plist",
                        "~/Library/Caches/md.notes.ShipIt",
                        "~/Library/Saved Application State/md.notes.savedState",
                    ]]]],
                ],
            ],
            [
                "token": "editor", "version": "3.0", "deprecated": false, "disabled": false,
                "url": "https://example.com/Editor.dmg", "sha256": hash,
                "artifacts": [["app": ["Editor.app"]], ["uninstall": [["quit": "com.example.editor"]]]],
            ],
            [
                "token": "editor@beta", "version": "3.1-beta.1", "deprecated": false, "disabled": false,
                "url": "https://example.com/EditorBeta.dmg", "sha256": hash,
                "artifacts": [["app": ["Editor.app"]], ["uninstall": [["quit": "com.example.editor"]]]],
            ],
            [
                "token": "browser", "version": "161.0", "deprecated": false, "disabled": false,
                "artifacts": [["app": ["Browser.app"]], ["uninstall": [["quit": "org.example.browser"]]]],
            ],
            [
                "token": "browser@esr", "version": "153.0", "deprecated": false, "disabled": false,
                "artifacts": [["app": ["Browser.app"]], ["uninstall": [["quit": "org.example.browser"]]]],
            ],
        ]
        let catalog = try HomebrewCatalog(data: JSONSerialization.data(withJSONObject: rows))
        #expect(catalog.release(bundleID: "com.example.chat", appPath: "/Applications/Chat.app", installed: "1.0")?.version == "2.0")
        #expect(catalog.release(bundleID: "md.Notes", appPath: "/Applications/Notes.app", installed: "6.0")?.version == "6.1")
        #expect(catalog.release(bundleID: "com.example.editor", appPath: "/Applications/Editor.app", installed: "2.5")?.version == "3.0")
        #expect(catalog.release(bundleID: "com.example.editor", appPath: "/Applications/Editor.app", installed: "2.9.0-beta.1") == nil)
        #expect(catalog.release(bundleID: "org.example.browser", appPath: "/Applications/Browser.app", installed: "150.0") == nil)
    }

    @Test func homebrewVariationTagsSelectArchitectureWithoutFilenameHints() throws {
        let armHash = String(repeating: "a", count: 64)
        let intelHash = String(repeating: "b", count: 64)
        let directoryArch: [String: Any] = [
            "token": "hub", "version": "2.0", "deprecated": false, "disabled": false,
            "url": "https://downloads.example.com/darwin-arm/Hub.dmg", "sha256": armHash,
            "artifacts": [["app": ["Hub.app"]], ["uninstall": [["quit": "com.example.hub"]]]],
            "variations": [
                "sonoma": ["url": "https://downloads.example.com/darwin-x64/Hub.dmg", "sha256": intelHash],
                "sequoia": ["url": "https://downloads.example.com/darwin-x64/Hub.dmg", "sha256": intelHash],
            ],
        ]
        let missingIntelHash: [String: Any] = [
            "token": "runner", "version": "2.0", "deprecated": false, "disabled": false,
            "url": "https://downloads.example.com/darwin/arm64/Runner.dmg", "sha256": armHash,
            "artifacts": [["app": ["Runner.app"]], ["uninstall": [["quit": "com.example.runner"]]]],
            "variations": [
                "sonoma": ["url": "https://downloads.example.com/darwin/x64/Runner.dmg"],
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: [directoryArch, missingIntelHash])
        let arm = try HomebrewCatalog(data: data, architecture: "arm64")
        let intel = try HomebrewCatalog(data: data, architecture: "x64")
        #expect(arm.release(bundleID: "com.example.hub", appPath: "/Applications/Hub.app", installed: "1.0")?.artifact?.url.path == "/darwin-arm/Hub.dmg")
        #expect(intel.release(bundleID: "com.example.hub", appPath: "/Applications/Hub.app", installed: "1.0")?.artifact?.url.path == "/darwin-x64/Hub.dmg")
        #expect(arm.release(bundleID: "com.example.runner", appPath: "/Applications/Runner.app", installed: "1.0")?.artifact?.checksum == .sha256(armHash))
        #expect(intel.release(bundleID: "com.example.runner", appPath: "/Applications/Runner.app", installed: "1.0")?.artifact == nil)
    }

    @Test(arguments: ["arm64", "x64"])
    func gitHubReleaseSelectsArchitectureAndSkipsNonVersionMonorepoTags(architecture: String) throws {
        let repository = try #require(ReleaseRepository("owner/desktop"))
        let digest = "sha256:" + String(repeating: "b", count: 64)
        let names = [
            "Desktop-arm64.zip", "Desktop-x64.zip", "Desktop-win-x64.zip", "Desktop-linux-arm64.zip",
        ]
        let assets = names.map { name in
            ReleaseRepository.Asset(name: name, state: "uploaded",
                                    browser_download_url: URL(string: "https://github.com/owner/desktop/releases/download/release-3.7.2/\(name)")!,
                                    digest: digest)
        }
        let release = ReleaseRepository.Release(tag_name: "release-3.7.2", draft: false, prerelease: false, assets: assets)
        let published = repository.publishedRelease(release, architecture: architecture)
        #expect(published.version == "3.7.2")
        #expect(published.artifact?.url.lastPathComponent == "Desktop-\(architecture).zip")

        let monorepo = [
            ReleaseRepository.Release(tag_name: "android/2026.13", draft: false, prerelease: false, assets: []),
            ReleaseRepository.Release(tag_name: "2026.7", draft: false, prerelease: true, assets: []),
            ReleaseRepository.Release(tag_name: "2026.6", draft: false, prerelease: false, assets: []),
        ]
        #expect(ReleaseRepository.selectLatestRelease(from: monorepo)?.tag_name == "2026.6")
    }

    @Test func electronS3FeedBuildsHTTPSManifestURLsSafely() throws {
        let r2 = try #require(ElectronUpdateFeed(
            config: "provider: s3\nbucket: app-updates\nendpoint: https://r2.example.com\npath: mac/stable\nchannel: beta\nacl: null",
            architecture: "arm64"
        ))
        guard case .manifest(let r2URL) = r2.source else { Issue.record("Expected manifest URL"); return }
        #expect(r2URL.absoluteString == "https://r2.example.com/app-updates/mac/stable/beta-mac.yml")

        let aws = try #require(ElectronUpdateFeed(
            config: "provider: s3\nbucket: vendor-releases\nregion: us-west-2",
            architecture: "arm64"
        ))
        guard case .manifest(let awsURL) = aws.source else { Issue.record("Expected manifest URL"); return }
        #expect(awsURL.absoluteString == "https://vendor-releases.s3.us-west-2.amazonaws.com/latest-mac.yml")

        #expect(ElectronUpdateFeed(config: "provider: s3\nbucket: app-updates\nendpoint: http://r2.example.com", architecture: "arm64") == nil)
        #expect(ElectronUpdateFeed(config: "provider: s3\nbucket: app-updates\npath: ../escape", architecture: "arm64") == nil)
        #expect(ElectronUpdateFeed(config: "provider: s3\nbucket: INVALID_BUCKET", architecture: "arm64") == nil)
    }

    @Test func productJSONFeedDiscoversSignedUpdateEndpointAndParsesOffer() throws {
        let commit = String(repeating: "a", count: 40)
        let product = Data(#"{"updateUrl":"https://updates.example.com","quality":"stable","commit":"\#(commit)"}"#.utf8)
        let arm = try #require(ProductJSONUpdateFeed(productJSON: product, architecture: "arm64"))
        #expect(arm.endpoint.absoluteString == "https://updates.example.com/api/update/darwin-arm64/stable/\(commit)")
        let intel = try #require(ProductJSONUpdateFeed(productJSON: product, architecture: "x64"))
        #expect(intel.endpoint.absoluteString == "https://updates.example.com/api/update/darwin/stable/\(commit)")

        let insecure = Data(#"{"updateUrl":"http://updates.example.com","quality":"stable","commit":"\#(commit)"}"#.utf8)
        #expect(ProductJSONUpdateFeed(productJSON: insecure, architecture: "arm64") == nil)

        let sha = String(repeating: "c", count: 64)
        let response = Data(#"{"productVersion":"1.150.0","url":"https://updates.example.com/Code.zip","sha256hash":"\#(sha)"}"#.utf8)
        let release = try #require(ProductJSONUpdateFeed.parseResponse(response))
        #expect(release.version == "1.150.0")
        #expect(release.artifact?.checksum == .sha256(sha))
    }

    @Test func releaseResolverFallsBackOnUnavailableAndStopsOnChannelMismatch() async throws {
        let repo = try #require(ReleaseRepository("owner/app"))
        let sources: [ReleaseSource] = [.github(repo, explicit: false), .publicCatalog]
        let fallback = try await ReleaseResolver.resolve(sources: sources, installedVersion: "1.0") { source in
            if case .publicCatalog = source { return .resolved(PublishedRelease(version: "2.0", artifact: nil)) }
            return .unavailable
        }
        #expect(fallback?.source.isPublicCatalog == true)
        #expect(fallback?.release.version == "2.0")

        let stopped = try await ReleaseResolver.resolve(sources: [.vendor(.firefox), .publicCatalog], installedVersion: "1.0") { source in
            if case .vendor = source { return .stopChannelMismatch }
            Issue.record("Should not fall through after an explicit channel mismatch")
            return .resolved(PublishedRelease(version: "99.0", artifact: nil))
        }
        #expect(stopped == nil)

        await #expect(throws: EngineFailure("offline")) {
            _ = try await ReleaseResolver.resolve(sources: sources, installedVersion: "1.0") { source in
                if case .publicCatalog = source { return .unavailable }
                throw EngineFailure("offline")
            }
        }
    }

    @Test func googleTicketsDiscoversAllUniqueUserScopeApps() {
        let output = """
        <KSTicket:0x1
        \tproductID=com.google.chrome
        \tversion=158.0.1
        \txc=<KSPathExistenceChecker:0x1 path=/Applications/Google Chrome.app>
        >
        <KSTicket:0x2
        \tproductID=com.google.geminimacos
        \tversion=1.147.6
        \txc=<KSPathExistenceChecker:0x2 path=/Applications/Gemini.app>
        >
        <KSTicket:0x3
        \tproductID={44fc7fe2-65ce-487c-93f4-edee46eeaaab}
        \tversion=159.0
        \txc=(null)
        >
        <KSTicket:0x4
        \tproductID=com.google.duplicate
        \tversion=1.0
        \txc=<KSPathExistenceChecker:0x4 path=/Applications/Dup1.app>
        >
        <KSTicket:0x5
        \tproductID=com.google.duplicate
        \tversion=1.0
        \txc=<KSPathExistenceChecker:0x5 path=/Applications/Dup2.app>
        >
        """
        let tickets = BackendRegistry.googleTickets(in: output, resolvePath: { $0 })
        #expect(tickets == [
            "/Applications/Google Chrome.app": "com.google.chrome",
            "/Applications/Gemini.app": "com.google.geminimacos",
        ])
    }
}

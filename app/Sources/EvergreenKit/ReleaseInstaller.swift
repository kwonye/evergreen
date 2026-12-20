import AppKit
import CryptoKit
import Darwin
import EvergreenArchive
import Foundation
import os
import Security

struct PublishedRelease: Sendable {
    let version: String
    let artifact: ReleaseArtifact?
    var alternateBundleVersion: String? = nil
    /// Some feeds map signed bundle builds to public release versions.
    struct BuildMatch: Sendable {
        let installedBuild: String
        let installedVersion: String
        let offeredBuild: String
    }
    var buildMatch: BuildMatch? = nil
    var catalogPage: URL? = nil

    func compare(to installed: String) -> ComparisonResult? {
        ReleaseRepository.compare(version, installed: buildMatch?.installedVersion ?? installed)
    }

    func target(version candidate: String, build: String?, installed: BundleMetadata) -> String? {
        if let buildMatch {
            guard installed.build == buildMatch.installedBuild, compare(to: installed.version) == .orderedDescending,
                  build == buildMatch.offeredBuild, build != installed.build else { return nil }
            return build
        }
        guard ReleaseRepository.compare(version, installed: candidate) == .orderedSame || candidate == alternateBundleVersion,
              ReleaseRepository.compare(candidate, installed: installed.version) == .orderedDescending else { return nil }
        return candidate
    }
}

struct ReleaseArtifact: Sendable, Hashable {
    enum Format: Sendable {
        case dmg, zip, tar, detect

        static func named(_ filename: String) -> Self? {
            let path = filename.lowercased()
            if path.hasSuffix(".dmg") { return .dmg }
            if path.hasSuffix(".zip") { return .zip }
            if [".tar.gz", ".tar.bz2", ".tar.xz", ".tgz", ".tbz", ".tbz2", ".txz"].contains(where: path.hasSuffix) {
                return .tar
            }
            return nil
        }

        /// Only used after the catalog checksum passes. A download endpoint can
        /// return HTML or a package installer even if it normally serves a Mac app.
        func resolved(at file: URL) throws -> Self {
            guard self == .detect else { return self }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let header = try handle.read(upToCount: 6) ?? Data()
            if header.starts(with: [0x50, 0x4b, 0x03, 0x04]) { return .zip }
            if header.starts(with: [0x1f, 0x8b]) || header.starts(with: [0x42, 0x5a, 0x68]) ||
                header.starts(with: [0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00]) { return .tar }
            let length = try handle.seekToEnd()
            if length >= 512 {
                try handle.seek(toOffset: length - 512)
                if try handle.read(upToCount: 4) == Data("koly".utf8) { return .dmg }
            }
            throw UpdateRequiresApp()
        }
    }
    enum Checksum: Hashable, Sendable {
        case sha256(String)
        case sha512(Data)
        case installedPublisher
    }

    let url: URL
    let format: Format
    let checksum: Checksum
    let size: Int64?

    static var nativeArchitecture: String {
        #if arch(arm64)
        "arm64"
        #else
        "x64"
        #endif
    }

    static func preferredArchitecture(forAppAt path: String) -> String {
        let supported = Bundle(path: path)?.executableArchitectures ?? []
        return supported.contains(NSNumber(value: NSBundleExecutableArchitectureARM64))
            && nativeArchitecture == "arm64" ? "arm64" : "x64"
    }

    func matchesArchitecture(_ architecture: String) -> Bool {
        Self.matchesArchitecture(architecture, filename: url.lastPathComponent)
    }

    static func matchesArchitecture(_ architecture: String, filename: String) -> Bool {
        matchesExactArchitecture(architecture, filename: filename) || isUniversalFilename(filename)
    }

    static func matchesExactArchitecture(_ architecture: String, filename: String) -> Bool {
        let stem = (filename as NSString).deletingPathExtension.lowercased()
        let marker = architecture == "arm64"
            ? /(^|[._-])(arm64|aarch64)($|[._-])/
            : /(^|[._-])(x64|x86_64|amd64|intel|intel64)($|[._-])/
        return stem.contains(marker)
    }

    static func isUniversalFilename(_ filename: String) -> Bool {
        let stem = (filename as NSString).deletingPathExtension.lowercased()
        return stem.contains(/(^|[._-])universal($|[._-])/)
    }

    static func isNonMacFilename(_ filename: String) -> Bool {
        let stem = (filename as NSString).deletingPathExtension.lowercased()
        return stem.contains(/(^|[._-])(win|win32|win64|windows|linux|ubuntu|debian|fedora|android|ios|freebsd)($|[._-])/)
    }

    /// Selects a single macOS archive for the target architecture, preferring `.dmg` over `.zip`
    /// and native architecture builds over universal or unmarked builds.
    static func selectMacCandidate<T>(
        from items: [T],
        architecture: String,
        filename: (T) -> String,
        isUsable: (T) -> Bool = { _ in true }
    ) -> (selected: T?, hasCompatibleArchive: Bool) {
        let other = architecture == "arm64" ? "x64" : "arm64"
        let compatible = items.filter { item in
            let name = filename(item)
            guard !isNonMacFilename(name) else { return false }
            if matchesExactArchitecture(architecture, filename: name) || isUniversalFilename(name) {
                return true
            }
            return !matchesExactArchitecture(other, filename: name)
        }
        let archives = compatible.filter { Format.named(filename($0)) != nil }
        for format in [Format.dmg, .zip, .tar] {
            let ofFormat = archives.filter { Format.named(filename($0)) == format }
            guard !ofFormat.isEmpty else { continue }
            let exact = ofFormat.filter { matchesExactArchitecture(architecture, filename: filename($0)) }
            let universal = ofFormat.filter { isUniversalFilename(filename($0)) }
            let ranked = exact.isEmpty && universal.isEmpty ? [ofFormat] : [exact, universal]
            for candidates in ranked where candidates.count == 1 {
                if let chosen = candidates.first, isUsable(chosen) { return (chosen, true) }
            }
        }
        return (nil, !archives.isEmpty)
    }

    /// Only the public cask catalog can explicitly declare an unpinned rolling archive.
    init?(catalogURL url: URL, hash: String?, format: Format?) {
        if hash == "no_check" {
            guard let known = format ?? Format.named(url.lastPathComponent), known == .dmg || known == .zip else { return nil }
            self.init(url: url, checksum: .installedPublisher, format: known, size: nil)
        } else {
            let opaque = url.pathExtension.isEmpty || url.pathExtension.lowercased() == "php"
            self.init(url: url, sha256: hash, format: format ?? (opaque ? .detect : nil))
        }
    }

    init?(url: URL?, sha256: String?, format: Format? = nil, size: Int64? = nil) {
        guard let sha256,
              sha256.wholeMatch(of: /[0-9a-fA-F]{64}/) != nil else { return nil }
        self.init(url: url, checksum: .sha256(sha256.lowercased()), format: format, size: size)
    }

    init?(url: URL?, sha512: String?, size: Int64? = nil) {
        guard let sha512, let value = Data(base64Encoded: sha512), value.count == 64 else { return nil }
        self.init(url: url, checksum: .sha512(value), format: nil, size: size)
    }

    private init?(url: URL?, checksum: Checksum, format: Format?, size: Int64?) {
        guard let url, Self.isHTTPS(url), let format = format ?? Format.named(url.lastPathComponent),
              size.map({ $0 > 0 }) ?? true else { return nil }
        self.url = url
        self.format = format
        self.checksum = checksum
        self.size = size
    }

    static func isHTTPS(_ url: URL) -> Bool {
        url.scheme == "https" && url.host?.isEmpty == false && url.user == nil && url.password == nil && url.fragment == nil
    }

    func verify(_ archive: URL) throws {
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        if let size, try handle.seekToEnd() != UInt64(size) { throw UpdateRequiresApp() }
        try handle.seek(toOffset: 0)
        func digest<H: HashFunction>(_ hash: H) throws -> H.Digest {
            var hash = hash
            while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
                try Task.checkCancellation()
                hash.update(data: chunk)
            }
            return hash.finalize()
        }
        switch checksum {
        case .installedPublisher: break // The staged app is authenticated by publisher and exact version.
        case .sha256(let expected):
            guard try digest(SHA256()).map({ String(format: "%02x", $0) }).joined() == expected else { throw UpdateRequiresApp() }
        case .sha512(let expected):
            guard try Data(digest(SHA512())) == expected else { throw UpdateRequiresApp() }
        }
    }
}

struct ReleaseInstaller: Sendable {
    let platform: MacApplications
    let process: UpdaterProcess

    func publisher(of app: ManagedApp) -> String? {
        let parent = (app.path as NSString).deletingLastPathComponent
        let homeApps = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path
        guard !app.isProtected, !app.metadata.version.isEmpty, !app.metadata.executable.isEmpty,
              !app.metadata.hints.contains("app-store"), canonicalPath(app.path) == app.path,
              ["/Applications", homeApps].contains(where: { parent == $0 || parent.hasPrefix($0 + "/") }),
              Self.canStageReplacement(at: app.path) else { return nil }
        return Self.installedPublisher(of: app)
    }

    /// The swap operates on directory entries. macOS may report a user-owned
    /// app as non-writable until App Management authorizes the actual replacement.
    static func canStageReplacement(at path: String) -> Bool {
        let parent = (path as NSString).deletingLastPathComponent
        var info = stat()
        guard access(parent, W_OK | X_OK) == 0, lstat(path, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR, info.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) == 0 else { return false }
        return (info.st_uid == geteuid() && info.st_mode & S_IWUSR != 0) || access(path, W_OK) == 0
    }

    /// Read identity from the signed executable and sealed Info.plist. The incumbent is only
    /// a replacement destination. Apps can add resources after installation, and Finder can
    /// add metadata. The staged replacement still receives full resource and Gatekeeper checks.
    static func installedPublisher(of app: ManagedApp) -> String? {
        guard app.bundleID.wholeMatch(of: /[A-Za-z0-9.-]+/) != nil else { return nil }
        let rule = """
            anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists
            and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and identifier "\(app.bundleID)"
            """
        var code: SecStaticCode?
        var requirement: SecRequirement?
        var info: CFDictionary?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: app.path) as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSDoNotValidateResources), requirement) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              team.wholeMatch(of: /[A-Z0-9]{10}/) != nil else { return nil }
        return team
    }

    private static func isDeveloperID(_ path: String, team: String) -> Bool {
        guard team.wholeMatch(of: /[A-Z0-9]{10}/) != nil else { return false }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures)
        let terms = """
            anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists
            and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "\(team)"
            """
        var requirement: SecRequirement?
        var code: SecStaticCode?
        return SecRequirementCreateWithString(terms as CFString, [], &requirement) == errSecSuccess
            && SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess
            && code.map { SecStaticCodeCheckValidity($0, flags, requirement) == errSecSuccess } == true
    }

    func prepare(
        _ artifact: ReleaseArtifact,
        for app: ManagedApp,
        release: PublishedRelease,
        team: String,
        progress: (@Sendable (InstallProgress) -> Void)? = nil
    ) async throws -> StagedRelease {
        progress?(InstallProgress(phase: .downloading))
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 15 * 60
        let delegate = ReleaseDownloadDelegate(allowRedirects: artifact.checksum != .installedPublisher,
                                               onProgress: progress)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (file, response) = try await delegate.download(artifact.url, using: session)
        defer { try? FileManager.default.removeItem(at: file) }
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              let url = response.url, ReleaseArtifact.isHTTPS(url) else {
            throw EngineFailure("Couldn’t download the update. Try again.")
        }
        progress?(InstallProgress(phase: .verifying))
        try artifact.verify(file)
        return try stage(file, format: artifact.format, for: app, release: release, team: team)
    }

    func stage(_ file: URL, format: ReleaseArtifact.Format, for app: ManagedApp, release: PublishedRelease, team: String) throws -> StagedRelease {
        try Task.checkCancellation()
        let files = FileManager.default
        let location = URL(fileURLWithPath: app.path, isDirectory: true)
        let directory = location.deletingLastPathComponent()
            .appendingPathComponent(".evergreen-update-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        var staged = false
        defer { if !staged { try? files.removeItem(at: directory) } }
        let copy = directory.appendingPathComponent(location.lastPathComponent)
        let resolved = try format.resolved(at: file)
        if resolved == .dmg {
            try copyDiskImage(file, to: copy, stagingDirectory: directory)
        } else {
            try unpack(file, tar: resolved == .tar, to: copy, stagingDirectory: directory)
        }
        let offered = try verifyBundle(at: copy, app: app, release: release, team: team)
        guard try process.run(["/usr/sbin/spctl", "--assess", "--type", "execute", copy.path], 60).exitCode == 0 else {
            throw UpdateRequiresApp()
        }
        try Task.checkCancellation()
        staged = true
        return StagedRelease(directory: directory, bundle: copy, version: offered, team: team, platform: platform)
    }

    private func unpack(_ file: URL, tar: Bool, to copy: URL, stagingDirectory directory: URL) throws {
        let files = FileManager.default
        let unpacked = directory.appendingPathComponent("unpacked", isDirectory: true)
        try files.createDirectory(at: unpacked, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        guard evergreen_extract_archive(file.path, unpacked.path, tar) else { throw UpdateRequiresApp() }
        let source = try appBundle(in: unpacked)
        guard let entries = files.enumerator(at: source, includingPropertiesForKeys: [.isSymbolicLinkKey]) else {
            throw UpdateRequiresApp()
        }
        for case let item as URL in entries {
            if try item.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
                guard let resolved = canonicalPath(item.path), resolved.hasPrefix(source.path + "/") else {
                    throw UpdateRequiresApp()
                }
            }
        }
        try files.moveItem(at: source, to: copy)
    }

    private func copyDiskImage(_ image: URL, to copy: URL, stagingDirectory directory: URL) throws {
        let files = FileManager.default
        let mountRoot = directory.appendingPathComponent("mount", isDirectory: true)
        try files.createDirectory(at: mountRoot, withIntermediateDirectories: false)
        defer {
            for mount in (try? files.contentsOfDirectory(at: mountRoot, includingPropertiesForKeys: nil)) ?? [] {
                _ = try? process.checked(["/usr/bin/hdiutil", "detach", mount.path], 30)
            }
        }

        let attached = try process.run(["/usr/bin/hdiutil", "attach", "-readonly", "-nobrowse",
                                        "-noautoopen", "-noautofsck", "-mountroot", mountRoot.path, "-plist", image.path], 120)
        let result = (try? PropertyListSerialization.propertyList(from: attached.stdout, format: nil)) as? [String: Any]
        let entities = result?["system-entities"] as? [[String: Any]] ?? []
        let mounts = entities.compactMap { $0["mount-point"] as? String }
        guard attached.exitCode == 0, mounts.count == 1, let root = mounts.first,
              canonicalPath(root) == root, root.hasPrefix(mountRoot.path + "/") else { throw UpdateRequiresApp() }

        let source = try appBundle(in: URL(fileURLWithPath: root))
        _ = try process.checked(["/usr/bin/ditto", "--qtn", source.path, copy.path], 120)
    }

    private func appBundle(in root: URL) throws -> URL {
        let contents = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let apps = contents.filter { $0.pathExtension.lowercased() == "app" }
        guard apps.count == 1, let source = apps.first, canonicalPath(source.path) == source.path,
              contents.allSatisfy({ !["pkg", "mpkg"].contains($0.pathExtension.lowercased()) }) else {
            throw UpdateRequiresApp()
        }
        return source
    }

    private func verifyBundle(at url: URL, app: ManagedApp, release: PublishedRelease, team: String) throws -> String {
        guard let info = try? BundleMetadata.info(url.path), info["CFBundlePackageType"] as? String == "APPL",
              info["CFBundleIdentifier"] as? String == app.bundleID,
              let offered = info["CFBundleShortVersionString"] as? String,
              let target = release.target(version: offered, build: info["CFBundleVersion"] as? String, installed: app.metadata),
              let architectures = Bundle(url: url)?.executableArchitectures else { throw UpdateRequiresApp() }
        #if arch(arm64)
        let arm = NSNumber(value: NSBundleExecutableArchitectureARM64)
        let intel = NSNumber(value: NSBundleExecutableArchitectureX86_64)
        let installed = Bundle(path: app.path)?.executableArchitectures ?? []
        let intelOnly = !installed.contains(arm) && installed.contains(intel)
        let architecture = architectures.contains(arm) || !intelOnly ? arm : intel
        let architectureKey = architecture == arm ? "arm64" : "x86_64"
        #else
        let architecture = NSNumber(value: NSBundleExecutableArchitectureX86_64)
        let architectureKey = "x86_64"
        #endif
        guard architectures.contains(architecture) else { throw UpdateRequiresApp() }
        let minimumVersions = info["LSMinimumSystemVersionByArchitecture"] as? [String: String]
        if let minimum = minimumVersions?[architectureKey] ?? info["LSMinimumSystemVersion"] as? String {
            guard let comparison = ReleaseRepository.compare(minimum, installed: UpdateCatalog.installedOSVersion),
                  comparison != .orderedDescending else { throw UpdateRequiresApp() }
        }
        let metadata = try BundleMetadata.read(url.path, observed: [], fingerprintExecutable: false)
        let candidate = ManagedApp(bundleID: app.bundleID, name: app.name, path: url.path,
                                   processes: [], metadata: metadata, stale: false)
        guard !metadata.executable.isEmpty, !metadata.hints.contains("app-store"),
              Self.isDeveloperID(url.path, team: team),
              (try? platform.signer(candidate)) == team else { throw UpdateRequiresApp() }
        return target
    }
}

final class ReleaseDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private struct State {
        var continuation: CheckedContinuation<(URL, URLResponse), any Error>?
        var downloadedFile: URL?
        var moveError: (any Error)?
        var lastReport: TimeInterval = 0
        var task: URLSessionDownloadTask?
        var cancelled = false
    }

    private let allowRedirects: Bool
    private let onProgress: (@Sendable (InstallProgress) -> Void)?
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(allowRedirects: Bool = true, onProgress: (@Sendable (InstallProgress) -> Void)? = nil) {
        self.allowRedirects = allowRedirects
        self.onProgress = onProgress
    }

    func download(_ url: URL, using session: URLSession) async throws -> (URL, URLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.downloadTask(with: URLRequest(url: url))
                let alreadyCancelled = state.withLock { state -> Bool in
                    state.continuation = continuation
                    state.task = task
                    return state.cancelled
                }
                if alreadyCancelled {
                    task.cancel()
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            let task = state.withLock { state -> URLSessionDownloadTask? in
                state.cancelled = true
                return state.task
            }
            task?.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard allowRedirects, let url = request.url, ReleaseArtifact.isHTTPS(url) else { return nil }
        return request
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let onProgress else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let shouldReport = state.withLock { state -> Bool in
            let done = totalBytesExpectedToWrite > 0 && totalBytesWritten >= totalBytesExpectedToWrite
            if !done && now - state.lastReport < 0.1 { return false }
            state.lastReport = now
            return true
        }
        guard shouldReport else { return }
        let expected: Int64? = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
        let fraction: Double? = expected.map { min(max(Double(totalBytesWritten) / Double($0), 0), 1) }
        onProgress(InstallProgress(phase: .downloading, fractionCompleted: fraction,
                                   bytesCompleted: totalBytesWritten, totalBytes: expected))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("evergreen-download-\(UUID().uuidString)")
        do {
            try FileManager.default.moveItem(at: location, to: destination)
            state.withLock { $0.downloadedFile = destination }
        } catch {
            state.withLock { $0.moveError = error }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let result = state.withLock { state -> (CheckedContinuation<(URL, URLResponse), any Error>?, URL?, (any Error)?, Bool) in
            let cont = state.continuation
            state.continuation = nil
            state.task = nil
            return (cont, state.downloadedFile, state.moveError, state.cancelled)
        }
        guard let continuation = result.0 else {
            if let file = result.1 { try? FileManager.default.removeItem(at: file) }
            return
        }
        if result.3 || (error as? URLError)?.code == .cancelled {
            if let file = result.1 { try? FileManager.default.removeItem(at: file) }
            continuation.resume(throwing: CancellationError())
        } else if let error {
            if let file = result.1 { try? FileManager.default.removeItem(at: file) }
            continuation.resume(throwing: error)
        } else if let moveError = result.2 {
            continuation.resume(throwing: moveError)
        } else if let file = result.1, let response = task.response {
            continuation.resume(returning: (file, response))
        } else {
            continuation.resume(throwing: EngineFailure("Couldn’t download the update. Try again."))
        }
    }
}

struct StagedRelease: Sendable {
    let directory: URL
    let bundle: URL
    let version: String
    let team: String
    let platform: MacApplications

    func install(over app: ManagedApp) throws {
        let current = try BundleMetadata.read(app.path, observed: [])
        guard canonicalPath(app.path) == app.path, current.version == app.metadata.version,
              current.build == app.metadata.build, current.fingerprint == app.metadata.fingerprint,
              try platform.current(app).isEmpty else {
            throw EngineFailure("This app changed. Check for updates again.")
        }
        guard ReleaseInstaller.installedPublisher(of: app) == team else { throw UpdateRequiresApp() }
        guard try platform.current(app).isEmpty else {
            throw EngineFailure("This app opened. Check for updates again.")
        }
        try Task.checkCancellation()
        guard renameatx_np(AT_FDCWD, bundle.path, AT_FDCWD, app.path, UInt32(RENAME_SWAP)) == 0 else {
            if errno == EPERM || errno == EACCES {
                throw EngineFailure("macOS denied the update. Allow Evergreen in System Settings → Privacy & Security → App Management, then try again.")
            }
            throw EngineFailure("Couldn’t replace the installed app (error \(errno)).")
        }
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: directory)
    }
}

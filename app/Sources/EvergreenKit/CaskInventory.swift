import CryptoKit
import Darwin
import Foundation

/// A snapshot of installed registrations, never of today's catalog. A partial scan
/// can help with discovery, but cannot establish either ownership or its absence.
struct CaskInventory: Sendable {
    struct Owner: Equatable, Sendable {
        let name, version, registrationID: String
    }

    private(set) var owners: [String: Owner] = [:]
    private(set) var standalone: [String: Owner] = [:]
    private(set) var complete = true
    private(set) var root: String?
    var names: [String: String] { owners.mapValues(\.name) }

    init() {}

    init(at directory: URL, resolved: Bool = true) {
        complete = resolved
        var reader = Reader()
        var names = Set<String>()
        var conflicts = Set<String>()
        do {
            // A fresh Homebrew prefix need not have a Caskroom yet. A broken link
            // or an unreadable directory, on the other hand, is not an empty one.
            guard directory.lastPathComponent == "Caskroom",
                  let parent = canonicalPath(directory.deletingLastPathComponent().path) else {
                throw BackendRegistry.ownershipUnavailable
            }
            guard let type = try Reader.type(directory) else {
                root = parent + "/Caskroom"
                return
            }
            guard type == .typeDirectory, let resolved = canonicalPath(directory.path) else {
                throw BackendRegistry.ownershipUnavailable
            }
            root = resolved
            for cask in try reader.children(URL(fileURLWithPath: resolved)) {
                try Task.checkCancellation()
                do {
                    if try Reader.type(cask) == .typeRegular { continue }
                    guard let registration = try reader.registration(cask) else { continue }
                    guard names.isDisjoint(with: registration.names) else { complete = false; continue }
                    names.formUnion(registration.names)
                    if registration.isTool { standalone[registration.owner.name] = registration.owner }
                    for path in registration.destinations {
                        if owners[path] != nil || conflicts.contains(path) {
                            complete = false
                            conflicts.insert(path)
                            owners[path] = nil
                        } else {
                            owners[path] = registration.owner
                        }
                    }
                } catch {
                    complete = false
                }
            }
        } catch {
            complete = false
        }
    }

    private struct Registration {
        let owner: Owner
        let names: Set<String>
        let destinations: Set<String>
        let isTool: Bool
    }

    private struct Receipt: Decodable {
        struct Source: Decodable {
            let version, tap, path, tap_git_head: String
        }
        let source: Source
        let loaded_from_api, uninstall_flight_blocks: Bool
        let time: Int

        func matches(token: String, version: String) -> Bool {
            guard !uninstall_flight_blocks, time > 0, source.version == version,
                  source.tap_git_head.wholeMatch(of: /[a-f0-9]{40}/) != nil,
                  Reader.validPath(source.path, absolute: true) else { return false }
            // Homebrew 7 records a shared, platform-specific API index. Its path
            // is not a token. The containing registration supplies that identity.
            if loaded_from_api {
                return source.tap == "homebrew/cask" &&
                    source.path.contains(/\/api\/(internal\/packages\.[a-z0-9_]+\.jws|cask\.jws)\.json$/)
            }
            let parts = source.tap.split(separator: "/")
            guard parts.count == 2 else { return false }
            let tap = "/Taps/\(parts[0])/homebrew-\(parts[1])/Casks/"
            return source.path.hasSuffix(tap + token + ".rb") ||
                source.path.hasSuffix(tap + String(token.prefix(1)) + "/" + token + ".rb")
        }
    }

    private struct Reader {
        typealias Object = [String: Any]
        let invalid = BackendRegistry.ownershipUnavailable
        private var entriesLeft = 32_768
        private var bytesLeft = 32 << 20

        static func type(_ url: URL) throws -> FileAttributeType? {
            do {
                return try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                return nil
            }
        }

        mutating func children(_ directory: URL) throws -> [URL] {
            try Task.checkCancellation()
            guard try Self.type(directory) == .typeDirectory else { throw invalid }
            var unreadable = false
            guard let entries = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil,
                                                               options: .skipsSubdirectoryDescendants,
                                                               errorHandler: { _, _ in unreadable = true; return false }) else { throw invalid }
            var files: [URL] = []
            for case let entry as URL in entries {
                try Task.checkCancellation()
                entriesLeft -= 1
                guard entriesLeft >= 0 else { throw invalid }
                if entry.lastPathComponent == ".DS_Store" {
                    guard try Self.type(entry) == .typeRegular else { throw invalid }
                } else {
                    files.append(entry)
                }
            }
            guard !unreadable else { throw invalid }
            return files.sorted { $0.lastPathComponent < $1.lastPathComponent }
        }

        mutating func read(_ url: URL) throws -> Data {
            try Task.checkCancellation()
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw invalid }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  info.st_size > 0, info.st_size <= min(bytesLeft, 2 << 20),
                  let data = try file.read(upToCount: Int(info.st_size) + 1), data.count == info.st_size else { throw invalid }
            bytesLeft -= data.count
            return data
        }

        func object(_ data: Data) throws -> Object {
            guard !data.contains(0), let object = try JSONSerialization.jsonObject(with: data) as? Object else { throw invalid }
            // Foundation silently coalesces duplicate keys. Each JSON member must
            // survive decoding, including escaped spellings of the same key.
            var quoted = false, escaped = false, members = 0
            for byte in data {
                if escaped { escaped = false }
                else if quoted && byte == 0x5c { escaped = true }
                else if byte == 0x22 { quoted.toggle() }
                else if !quoted && byte == 0x3a { members += 1 }
            }
            guard Self.memberCount(object) == members else { throw invalid }
            return object
        }

        static func memberCount(_ value: Any) -> Int {
            if let object = value as? Object { return object.values.reduce(object.count) { $0 + memberCount($1) } }
            if let array = value as? [Any] { return array.reduce(0) { $0 + memberCount($1) } }
            return 0
        }

        /// Caskroom selects the greatest timestamp across versions. Never recover
        /// a broken current registration by falling back to a historical one.
        mutating func activeFile(in metadata: [URL], token: String) throws -> URL {
            var stamps: [URL] = []
            for version in metadata where version.lastPathComponent != "config.json" && version.lastPathComponent != "INSTALL_RECEIPT.json" {
                let releases = try children(version)
                guard !releases.isEmpty else { throw invalid }
                stamps.append(contentsOf: releases)
            }
            guard let latest = stamps.max(by: { $0.lastPathComponent < $1.lastPathComponent }),
                  Set(stamps.map(\.lastPathComponent)).count == stamps.count,
                  try stamps.allSatisfy({ try Self.type($0) == .typeDirectory }) else { throw invalid }
            // A single, self-contained legacy registration needs no timestamp
            // ordering. Never compare arbitrary strings to choose between releases.
            if stamps.count > 1 {
                guard stamps.allSatisfy(Self.isTimestamp),
                      metadata.contains(where: { $0.lastPathComponent == "INSTALL_RECEIPT.json" }) else { throw invalid }
            }
            let files = try children(latest.appendingPathComponent("Casks"))
            guard files.count == 1, let file = files.first,
                  ["\(token).json", "\(token).internal.json"].contains(file.lastPathComponent) else { throw invalid }
            return file
        }

        static func isTimestamp(_ stamp: URL) -> Bool {
            let text = stamp.lastPathComponent
            guard text.wholeMatch(of: /[0-9]{14}(\.[0-9]+)?/) != nil else { return false }
            var digits = text.prefix(14)[...]
            func number(_ length: Int = 2) -> Int? {
                defer { digits.removeFirst(length) }
                return Int(digits.prefix(length))
            }
            let date = DateComponents(year: number(4), month: number(), day: number(), hour: number(), minute: number(), second: number())
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .gmt
            return date.isValidDate(in: calendar)
        }

        mutating func registration(_ cask: URL) throws -> Registration? {
            let token = cask.lastPathComponent
            guard Self.token(token) else { throw invalid }
            let contents = try children(cask)
            let metadata = cask.appendingPathComponent(".metadata")
            let entries = try children(metadata)
            let configData = try entries.first { $0.lastPathComponent == "config.json" }.map { try read($0) }
            let appDir = try appDirectory(configData.map(object) ?? [:])
            // Homebrew can leave only the user's saved options after uninstall.
            if contents.count == 1, entries.count == 1, configData != nil { return nil }
            let file = try activeFile(in: entries, token: token)
            let stamp = file.deletingLastPathComponent().deletingLastPathComponent()
            let version = stamp.deletingLastPathComponent().lastPathComponent
            guard !version.isEmpty, !version.hasPrefix("."), version == version.trimmingCharacters(in: .whitespacesAndNewlines),
                  Self.validPath(version, absolute: false) else { throw invalid }
            let stage = cask.appendingPathComponent(version)
            guard contents.allSatisfy({ [".metadata", version].contains($0.lastPathComponent) }) else { throw invalid }
            let manifestData = try read(file)
            let manifest = try object(manifestData)
            let receiptData = try entries.first { $0.lastPathComponent == "INSTALL_RECEIPT.json" }.map { try read($0) }
            let receipt = try receiptData.map(object)
            if let receiptData {
                let tab = try JSONDecoder().decode(Receipt.self, from: receiptData)
                guard Self.isTimestamp(stamp), tab.matches(token: token, version: version),
                      try Self.type(stage) == .typeDirectory, receipt?["artifacts"] == nil,
                      manifest["tap_git_head"] == nil || manifest["tap_git_head"] as? String == tab.source.tap_git_head else { throw invalid }
            }
            let (name, names) = try identity(token: token, version: version, manifest: manifest, receipt: receipt)
            var staged = stage
            if let raw = manifest["url_specs"] {
                guard let specs = raw as? Object,
                      manifest["artifacts"] != nil || specs.keys.allSatisfy({ $0 == "only_path" }) else { throw invalid }
                if let only = specs["only_path"] {
                    guard let path = only as? String, Self.validPath(path, absolute: false) else { throw invalid }
                    staged.appendPathComponent(path)
                }
            }
            let hasStage = try Self.type(stage) != nil
            if hasStage {
                guard try Self.type(stage) == .typeDirectory, canonicalPath(staged.path) == staged.path else { throw invalid }
            }
            let artifacts = Artifacts(stage: staged, appDir: appDir, token: token,
                                      prefix: cask.deletingLastPathComponent().deletingLastPathComponent().path)
            let declared = try manifest["artifacts"].map { try artifacts.parse($0, installed: hasStage) }
            let recorded = try receipt.map { tab in
                guard let rows = tab["uninstall_artifacts"] else { throw invalid }
                return try artifacts.parse(rows, installed: true)
            }
            // [] is an explicit statement. Only an omitted field may inherit the tab.
            if let declared, let recorded, declared != recorded { throw invalid }
            guard let claims = declared ?? recorded else { throw invalid }
            if declared == nil {
                guard file.lastPathComponent == token + ".json",
                      Set(manifest.keys).isSubset(of: ["version", "url_specs"]), !claims.isEmpty else { throw invalid }
            }
            if hasStage {
                let sources = Set(claims.apps.keys).union(claims.fonts).union(claims.payloads.keys)
                try checkStage(stage, sources: Set(sources.map { staged.appendingPathComponent($0).path }))
            }
            let destinations = Set(claims.apps.values)
            guard destinations.count == claims.apps.count else { throw invalid }
            // Bind approvals to the registration, even when an upgrade, retap or
            // appdir change leaves the displayed app and token unchanged.
            var digest = SHA256()
            digest.update(data: Data(file.path.utf8))
            for data in [manifestData, receiptData, configData] {
                if let data { digest.update(data: Data(SHA256.hash(data: data))) }
            }
            return Registration(owner: Owner(name: name, version: version, registrationID: digest.finalize().description),
                                names: names, destinations: destinations, isTool: hasStage && destinations.isEmpty && !claims.isEmpty)
        }

        private func identity(token: String, version: String, manifest: Object, receipt: Object?) throws -> (String, Set<String>) {
            let source = receipt?["source"] as? Object ?? [:]
            let tap = source["tap"] as? String ?? manifest["tap"] as? String
            let name = tap.map { $0 == "homebrew/cask" ? token : "\($0)/\(token)" } ?? manifest["full_token"] as? String ?? token
            guard ManagedPackage(name: name, kind: .cask) != nil, name.split(separator: "/").last.map(String.init) == token else { throw invalid }
            var names: Set<String> = [token]
            for fields in [manifest, receipt ?? [:], source] {
                for (key, expected) in ["token": token, "full_token": name, "tap": tap ?? "homebrew/cask", "version": version] {
                    if let value = fields[key], value as? String != expected { throw invalid }
                }
                for key in ["old_tokens", "aliases"] where fields[key] != nil {
                    guard let aliases = fields[key] as? [String] else { throw invalid }
                    for alias in aliases {
                        guard Self.token(alias), names.insert(alias).inserted else { throw invalid }
                    }
                }
            }
            return (name, names)
        }

        /// Relocated apps leave links in the version directory. An unrecorded
        /// link (including a broken one) disproves a purported tool-only receipt.
        /// Never descend into the destination, an application, or an alias.
        mutating func checkStage(_ stage: URL, sources: Set<String>) throws {
            var unseen = sources
            var directories = [stage]
            while let folder = directories.popLast() {
                for entry in try children(folder) {
                    let kind = try Self.type(entry)
                    if kind == .typeSymbolicLink {
                        guard unseen.remove(entry.path) != nil else { throw invalid }
                    } else if entry.pathExtension.lowercased() == "app" {
                        throw invalid
                    } else if kind == .typeDirectory {
                        directories.append(entry)
                    } else if kind != .typeRegular { throw invalid }
                }
            }
            guard unseen.isEmpty else { throw invalid }
        }

        static func token(_ value: String) -> Bool {
            !value.contains("/") && ManagedPackage(name: value, kind: .cask) != nil
        }

        static func validPath(_ path: String, absolute: Bool) -> Bool {
            guard path.hasPrefix("/") == absolute, !path.hasPrefix("~"), !path.contains("$"),
                  path.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
            return path.dropFirst(absolute ? 1 : 0).split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
        }

        func appDirectory(_ config: Object) throws -> String {
            var appDir = "/Applications"
            for key in ["default", "env", "explicit"] where config[key] != nil {
                guard let options = config[key] as? Object else { throw invalid }
                if let value = options["appdir"] {
                    guard let path = value as? String, Self.validPath(path, absolute: true) else { throw invalid }
                    appDir = path
                }
            }
            return appDir
        }
    }

    private struct Claims: Equatable {
        var apps: [String: String] = [:]
        var binaries = Set<String>()
        var payloads: [String: String] = [:]
        var fonts = Set<String>()
        var supportingFiles: [String: String] = [:]
        var isEmpty: Bool { apps.isEmpty && binaries.isEmpty && fonts.isEmpty }
    }

    private struct Artifacts {
        let stage: URL
        let appDir, token, prefix: String
        let invalid = BackendRegistry.ownershipUnavailable

        /// Compare installed app sources *and* destinations. Full caskfiles can
        /// additionally contain a resolved target, absent in uninstall artifacts.
        func parse(_ raw: Any, installed: Bool) throws -> Claims {
            guard let rows = raw as? [Reader.Object], rows.count <= 4096 else { throw invalid }
            var claims = Claims()
            for row in rows {
                try Task.checkCancellation()
                let keys = row.keys.filter { $0 != "target" }
                guard keys.count == 1, let kind = keys.first, let args = row[kind] as? [Any], !args.isEmpty else { throw invalid }
                switch kind {
                case "app", "binary", "artifact":
                    guard args.count <= 2, let source = args.first as? String,
                          Reader.validPath(source, absolute: source.hasPrefix("/")) else { throw invalid }
                    var target: String?
                    if args.count == 2 {
                        guard let options = args[1] as? [String: String], options.count == 1,
                              let value = options["target"], Reader.validPath(value, absolute: value.hasPrefix("/")) else { throw invalid }
                        target = value
                    }
                    switch kind {
                    case "app":
                        let destination = try app(source, target: target, installed: installed)
                        if let hint = row["target"] {
                            guard let path = hint as? String, Reader.validPath(path, absolute: true),
                                  (canonicalPath(path) ?? path) == destination else { throw invalid }
                        }
                        guard claims.apps.updateValue(destination, forKey: source) == nil else { throw invalid }
                    case "artifact":
                        guard let target, target.hasPrefix("\(prefix)/share/\(token)/"),
                              !source.hasPrefix("/"), !target.lowercased().contains(".app"),
                              row["target"] == nil || row["target"] as? String == target,
                              canonicalPath(stage.appendingPathComponent(source).path) == target,
                              claims.payloads.updateValue(target, forKey: source) == nil else { throw invalid }
                    default:
                        guard row["target"] == nil, target == nil, claims.binaries.insert(source).inserted else { throw invalid }
                    }
                case "font":
                    guard args.count == 1, let source = args.first as? String,
                          Reader.validPath(source, absolute: false), !source.lowercased().contains(".app"),
                          ["otf", "ttf", "ttc", "otc", "dfont"].contains((source as NSString).pathExtension.lowercased()),
                          claims.fonts.insert(source).inserted else { throw invalid }
                    if installed {
                        let link = stage.appendingPathComponent(source)
                        guard try Reader.type(link) == .typeSymbolicLink, let path = canonicalPath(link.path),
                              !path.lowercased().contains(".app"), isFile(path),
                              row["target"] == nil || row["target"] as? String == path else { throw invalid }
                    } else if row["target"] != nil { throw invalid }
                case "manpage", "bash_completion", "zsh_completion", "fish_completion":
                    guard args.count == 1, let source = args.first as? String, !source.lowercased().contains(".app"),
                          Reader.validPath(source, absolute: false), row.count == 1,
                          claims.supportingFiles.updateValue(kind, forKey: source) == nil else { throw invalid }
                    let path = stage.appendingPathComponent(source).path
                    if installed {
                        guard canonicalPath(path) == path, isFile(path) else { throw invalid }
                    }
                case "postflight_steps":
                    guard row.count == 1, BrewPackages.setsToolPermissions(args, name: token) else { throw invalid }
                case "generate_completions_from_executable":
                    guard row.count == 1, args.first is String, args.dropLast().allSatisfy({ $0 is String }),
                          args.last is Reader.Object else { throw invalid }
                case "zap", "uninstall":
                    guard row.count == 1, args.allSatisfy({ $0 is Reader.Object }) else { throw invalid }
                default: throw invalid
                }
            }
            guard rows.isEmpty || !claims.isEmpty else { throw invalid }
            for binary in claims.binaries {
                let path: String
                if binary.hasPrefix("/") {
                    guard claims.payloads.values.contains(where: { binary.hasPrefix($0 + "/") }) ||
                            claims.apps.values.contains(where: { binary.hasPrefix($0 + "/Contents/") }) else { throw invalid }
                    path = binary
                } else {
                    guard !binary.lowercased().contains(".app") else { throw invalid }
                    path = stage.appendingPathComponent(binary).path
                }
                guard canonicalPath(path) == path, isFile(path), FileManager.default.isExecutableFile(atPath: path) else { throw invalid }
            }
            return claims
        }

        func app(_ source: String, target: String?, installed: Bool) throws -> String {
            let absolute = source.hasPrefix("/")
            guard source.hasSuffix(".app"), !absolute || (!installed && target == nil) else { throw invalid }
            let name = target ?? (absolute ? source : (source as NSString).lastPathComponent)
            guard name.hasSuffix(".app") else { throw invalid }
            let path = name.hasPrefix("/") ? name : appDir + "/" + name
            let destination = canonicalPath(path) ?? path
            guard destination.hasSuffix(".app") else { throw invalid }
            if installed {
                let staged = stage.appendingPathComponent(source)
                guard try Reader.type(staged) == .typeSymbolicLink, canonicalPath(staged.path) == destination,
                      try Reader.type(URL(fileURLWithPath: destination)) == .typeDirectory else { throw invalid }
            }
            return destination
        }
    }
}

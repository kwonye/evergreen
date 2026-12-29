import Foundation
import Security

/// A helper can have its own bundle version even when the thing that updates
/// it is a different app or package. Never replace one with the other.
enum UpdateManagement: Sendable, Equatable {
    case package(name: String, version: String)
    case chatGPTHelper
    case hermesInstaller
    case developmentBuild

    init?(app: ManagedApp, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        let bundle = URL(fileURLWithPath: app.path)
        if app.bundleID == "com.openai.sky.dive",
           canonicalPath(home.appendingPathComponent(".codex/skydive/Skydive.app").path) == app.path {
            self = .chatGPTHelper
        } else if app.bundleID == "com.nousresearch.hermes.setup",
                  app.metadata.executable == app.path + "/Contents/MacOS/Hermes-Setup" {
            self = .hermesInstaller
        } else if app.bundleID.hasSuffix(".dev"), bundle.lastPathComponent.lowercased().hasSuffix("-dev.app"),
                  Self.isAdHoc(bundle) {
            self = .developmentBuild
        } else if let package = Self.linkedPackage(app) {
            self = package
        } else {
            return nil
        }
    }

    private static func linkedPackage(_ app: ManagedApp) -> Self? {
        // The executable of a URL handler may be a link into a global node
        // package. Regular apps have an in-bundle executable instead.
        guard app.metadata.executable.isEmpty, let info = try? BundleMetadata.info(app.path),
              info["LSBackgroundOnly"] as? Bool == true,
              let executable = info["CFBundleExecutable"] as? String,
              executable.wholeMatch(of: /[A-Za-z0-9_-]+/) != nil,
              let target = canonicalPath(app.path + "/Contents/MacOS/" + executable),
              !target.hasPrefix(app.path + "/Contents/"),
              let match = target.firstMatch(of: /\/node_modules\/((?:@[A-Za-z0-9_.-]+\/)?[A-Za-z0-9_.-]+)\/bin\/[^\/]+$/),
              let package = ManagedPackage(manager: .npm, name: String(match.1)) else { return nil }
        let manifest = URL(fileURLWithPath: target).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("package.json")
        struct Metadata: Decodable {
            let name: String
            let version: String
        }
        guard canonicalPath(manifest.path) == manifest.path,
              let values = try? manifest.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= 262_144,
              let metadata = try? JSONDecoder().decode(Metadata.self, from: Data(contentsOf: manifest)),
              metadata.name == package.name, ManagedPackage.isValidVersion(metadata.version) else { return nil }
        return .package(name: package.name, version: metadata.version)
    }

    private static func isAdHoc(_ bundle: URL) -> Bool {
        var code: SecStaticCode?
        var info: CFDictionary?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let flags = (info as? [String: Any])?[kSecCodeInfoFlags as String] as? UInt32 else { return false }
        return SecCodeSignatureFlags(rawValue: flags).contains(.adhoc)
    }

    func describe(_ item: inout UpdateItem) {
        item.status = .managedElsewhere
        item.action = nil
        item.management = self
        switch self {
        case .package(let name, _):
            item.detail = "This helper updates with \(name) in Packages."
        case .chatGPTHelper:
            item.detail = "ChatGPT manages this helper."
        case .hermesInstaller:
            item.detail = "This is the Hermes installer. Update the installed desktop app or command-line tool separately."
            item.action = .openLink(URL(string: "https://hermesagent.com/docs/getting-started/updating")!)
        case .developmentBuild:
            item.detail = "This local development build updates when you rebuild it."
        }
    }

    func matches(_ item: UpdateItem) -> Bool {
        switch self {
        case .package(let name, let version):
            if let package = item.package, [.npm, .pnpm, .yarn, .bun, .volta].contains(package.manager) {
                package.name == name && item.installedVersion == version && item.path == nil
            } else {
                false
            }
        case .chatGPTHelper: item.bundleID == "com.openai.codex"
        case .hermesInstaller, .developmentBuild: false
        }
    }
}

extension UpdateItem {
    /// Reflect the live owner check without duplicating update or batch actions.
    package func showingOwnerStatus(in items: [UpdateItem]) -> Self {
        guard let management, status == .managedElsewhere else { return self }
        let owners = items.filter(management.matches)
        guard owners.count == 1, let owner = owners.first else { return self }
        var result = self
        switch owner.status {
        case .current:
            result.detail += " \(owner.installedVersion) is up to date."
        case .available, .newerRelease:
            result.detail += owner.offeredVersion.isEmpty ? " An update is available." : " Version \(owner.offeredVersion) is available."
        case .failed: result.detail += " The update check failed."
        default: break
        }
        return result
    }
}

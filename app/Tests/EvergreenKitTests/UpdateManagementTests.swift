import Foundation
import Testing
@testable import EvergreenKit

struct UpdateManagementTests {
    private func row(_ id: String) -> UpdateItem {
        UpdateItem(name: "Example", bundleID: id, path: "/Applications/Example.app",
                   installedVersion: "1.0", isRunning: false, isMacAppStoreApp: false,
                   status: .readyToCheck, action: .openApp)
    }

    @Test func onlyLinksBackgroundHandlersToTheirActualPackage() throws {
        let files = FileManager.default
        let temp = temporaryURL()
        try files.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: temp) }
        let root = URL(fileURLWithPath: try #require(canonicalPath(temp.path)))
        let bundle = root.appendingPathComponent("Handler.app")
        let contents = bundle.appendingPathComponent("Contents")
        let package = root.appendingPathComponent("node_modules/@example/handler")
        let target = package.appendingPathComponent("bin/handler")
        try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: target)
        try files.createSymbolicLink(at: contents.appendingPathComponent("MacOS/handler"), withDestinationURL: target)
        let manifest = package.appendingPathComponent("package.json")
        try Data(#"{"name":"@example/handler","version":"2.0"}"#.utf8).write(to: manifest)
        func detection(background: Bool) throws -> UpdateManagement? {
            let info: [String: Any] = ["LSBackgroundOnly": background, "CFBundleExecutable": "handler"]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
            let app = ManagedApp(bundleID: "com.example.handler", name: "Handler", path: bundle.path, processes: [],
                                 metadata: try BundleMetadata.read(bundle.path, observed: []), stale: false)
            return UpdateManagement(app: app)
        }
        #expect(try detection(background: true) == .package(name: "@example/handler", version: "2.0"))
        #expect(try detection(background: false) == nil)
        try Data(#"{"name":"@other/handler","version":"2.0"}"#.utf8).write(to: manifest)
        #expect(try detection(background: true) == nil)
    }

    @Test func showsOnlyOneMatchingOwnerWithoutDuplicatingItsUpdate() throws {
        var helper = row("com.example.handler")
        UpdateManagement.package(name: "example", version: "2.0").describe(&helper)
        let package = try #require(ManagedPackage(manager: .npm, name: "example"))
        let owner = UpdateItem(name: "Example", bundleID: nil, path: nil, package: package, installedVersion: "2.0",
                               isRunning: false, isMacAppStoreApp: false, status: .available, action: .install,
                               offeredVersion: "3.0")
        let linked = helper.showingOwnerStatus(in: [owner, helper])
        #expect(linked.detail.contains("3.0"))
        #expect(linked.action == nil)
        #expect(linked.status == .managedElsewhere)
        #expect(helper.showingOwnerStatus(in: [owner, owner]) == helper)
        var other = helper
        UpdateManagement.package(name: "example", version: "1.0").describe(&other)
        #expect(other.showingOwnerStatus(in: [owner]) == other)
    }

    @Test func helpersStayDistinctFromRegularAppsAndDoNotOverrideNewRoutes() throws {
        let root = temporaryURL()
        let bundle = root.appendingPathComponent(".codex/skydive/Skydive.app")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = sample(id: "com.openai.sky.dive", path: try #require(canonicalPath(bundle.path)))
        #expect(UpdateManagement(app: app, home: root) == .chatGPTHelper)
        #expect(UpdateManagement(app: sample(id: app.bundleID), home: root) == nil)
        var helper = row(app.bundleID)
        UpdateManagement.chatGPTHelper.describe(&helper)
        var chat = row("com.openai.codex")
        chat.status = .current
        #expect(helper.showingOwnerStatus(in: [chat]).detail.contains("up to date"))
        let snapshot = UpdateCheckCache(attemptedAt: .now, checkedAt: .now, items: [helper])
        let regular = row(app.bundleID)
        #expect(snapshot.restore(into: [regular]) == [regular])
        #expect(UpdateManagement(app: sample(id: "com.nousresearch.hermes")) == nil)
        #expect(UpdateManagement(app: sample(id: "com.example.dev", path: "/Applications/Example-dev.app")) == nil)
    }
}

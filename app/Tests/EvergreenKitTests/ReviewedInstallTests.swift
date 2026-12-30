import Foundation
import os
import Testing
@testable import EvergreenKit

/// Drive inventory → check → install. Commands and app lifecycle calls only reach the recorder.
struct ReviewedInstallTests {
    enum Scenario: CaseIterable, Sendable {
        case caskChanged, caskMissingVersion, caskRemapped, caskRetapped, caskPinned, caskAmbiguous
        case caskBadDiscovery, caskNewRepository, caskNewFeed
        case scheduledReceiptRemap, caskRemappedWhenWithdrawn, sparkleChangedWhenCurrent
        case caskWithdrawn, caskSame, caskComposite, caskRemappedDuringCheck, caskWrongTap
        case commandChanged, commandToSparkle, commandReconfigured, commandSame, commandChangedDuringCheck
        case commandWhitespace, sparkleSame, sparkleChanged
        case cancelCheck, cancelProgress, cancelSigner, cancelQuit, cancelQuitUntrusted, cancelAfterQuitCheck
        case caskRemappedAtQuit, caskChangedAtQuit, sparkleChangedAtQuit, commandChangedAtQuit, commandSuccess
        case commandCaskRemappedAtQuit, commandCaskRemappedDuringCheck, changedDuringCheck, changedAfterQuitCheck, changedDuringSigning

        var cask: Bool {
            switch self {
            case .scheduledReceiptRemap, .caskRemappedWhenWithdrawn: true
            case .caskChanged, .caskMissingVersion, .caskRemapped, .caskRetapped, .caskPinned, .caskAmbiguous,
                 .caskWithdrawn, .caskSame, .caskComposite, .caskRemappedDuringCheck, .caskWrongTap,
                 .caskBadDiscovery, .caskNewRepository, .caskNewFeed, .caskRemappedAtQuit, .caskChangedAtQuit: true
            default: false
            }
        }

        var cancelsAtQuit: Bool { self == .cancelQuit || self == .cancelQuitUntrusted }
        var hasCask: Bool { cask || self == .commandCaskRemappedAtQuit || self == .commandCaskRemappedDuringCheck }
        var sparkle: Bool { [.sparkleSame, .sparkleChanged, .sparkleChangedAtQuit, .sparkleChangedWhenCurrent].contains(self) }
        var runningOnly: Bool {
            cancelsAtQuit || [.caskRemappedAtQuit, .caskChangedAtQuit, .sparkleChangedAtQuit,
                              .commandChangedAtQuit, .cancelAfterQuitCheck, .commandCaskRemappedAtQuit,
                              .changedAfterQuitCheck].contains(self)
        }
    }

    private struct Recorder: CatalogPlatform {
        let app: ManagedApp
        let scenario: Scenario
        var onQuit: @Sendable () throws -> Void = {}
        let events = OSAllocatedUnfairLock(initialState: [String]())
        func record(_ event: String) { events.withLock { $0.append(event) } }

        func installedApps() -> [ManagedApp] { [app] }
        func inventory() -> [ManagedApp] { [app] }
        func current(_ app: ManagedApp) -> [AppProcess] {
            events.withLock { $0.contains("quit") ? [] : app.processes }
        }
        func signer(_ app: ManagedApp) throws -> String {
            if scenario == .cancelSigner { withUnsafeCurrentTask { $0?.cancel() } }
            if scenario == .changedDuringSigning {
                try Data("replacement".utf8).write(to: URL(fileURLWithPath: app.metadata.executable))
            }
            return "FIXTURE"
        }
        func quit(_ app: ManagedApp) throws -> Bool {
            record("quit")
            try onQuit()
            if scenario.cancelsAtQuit { withUnsafeCurrentTask { $0?.cancel() } }
            return true
        }
        func relaunch(_ app: ManagedApp) { record("relaunch") }
        func verify(_ app: ManagedApp, since: Date, target: String) throws -> (BundleMetadata, [Int]) {
            (try BundleMetadata.read(app.path, observed: []), [20])
        }
        func checkSignature(_ app: ManagedApp, expectedTeam: String) throws {
            record("verify")
            if scenario == .cancelQuitUntrusted { throw EngineFailure("Signing team changed") }
        }
    }

    @Test(arguments: Scenario.allCases.flatMap { scenario in
        (scenario.runningOnly ? [true] : [true, false]).map { (scenario, $0) }
    })
    func reviewedApp(_ scenario: Scenario, running: Bool) async throws {
        let root = temporaryURL()
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = root.appendingPathComponent("Canvas.app")
        let macOS = bundle.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let id = "test.fixture.Canvas"
        let plist = ["CFBundleIdentifier": id, "CFBundleExecutable": "Canvas",
                     "CFBundleShortVersionString": "1.0", "CFBundleVersion": "12"]
        @Sendable func writeInfo(feed: String, version: String = "1.0") throws {
            var values = plist
            values["CFBundleShortVersionString"] = version
            if scenario.sparkle {
                try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents/Frameworks/Sparkle.framework"),
                                                        withIntermediateDirectories: true)
                values["SUFeedURL"] = "https://example.invalid/\(feed).xml"
            }
            try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
                .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        }
        try writeInfo(feed: "stable")
        if scenario == .scheduledReceiptRemap {
            let directory = bundle.appendingPathComponent("Contents/_MASReceipt")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("fixture".utf8).write(to: directory.appendingPathComponent("receipt"))
        }
        let executable = macOS.appendingPathComponent("Canvas")
        for tool in [executable, root.appendingPathComponent("brew"), root.appendingPathComponent("sparkle")] {
            try Data("marker".utf8).write(to: tool)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        }
        let process = AppProcess(bundleID: id, name: "Canvas", path: bundle.path, pid: 10, launched: 1, executable: executable.path)
        let app = ManagedApp(bundleID: id, name: "Canvas", path: bundle.path, processes: running ? [process] : [],
                             metadata: try BundleMetadata.read(bundle.path, observed: []), stale: false)
        let config = root.appendingPathComponent("config.json")
        let state = root.appendingPathComponent("state")
        let room = root.appendingPathComponent("Caskroom")
        let metadata = room.appendingPathComponent("canvas/.metadata/one/two/Casks")
        @Sendable func mapCask(_ name: String) throws {
            try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["full_token": name, "artifacts": [["app": [bundle.path]]]])
                .write(to: metadata.appendingPathComponent("canvas.json"))
        }
        if scenario.hasCask { try mapCask("canvas") }
        let platform = Recorder(app: app, scenario: scenario, onQuit: {
            if scenario == .caskRemappedAtQuit || scenario == .commandCaskRemappedAtQuit { try mapCask("other/tap/canvas") }
            if scenario == .sparkleChangedAtQuit { try writeInfo(feed: "preview") }
        })
        let command = #"{"apps":{"test.fixture.Canvas":{"backend":"command","check":["/check"],"apply":["/apply"]}}}"#
        let sparkle = #"{"apps":{"test.fixture.Canvas":{"backend":"sparkle","executable":"\#(root.path)/sparkle"}}}"#
        try Data((scenario.cask ? "{}" : scenario.sparkle ? sparkle : command).utf8).write(to: config)
        let approved = scenario == .caskComposite ? "2,123" : scenario.sparkle ? "" : "2"
        let reviewed = OSAllocatedUnfairLock(initialState: false)
        let runner = UpdaterProcess(searchPath: root.path) { args, _ in
            let final = reviewed.withLock { $0 }
            let quit = platform.events.withLock { $0.contains("quit") }
            if args.contains("--caskroom") { return processOutput(stdout: room.path) }
            if args.contains("info") {
                if scenario == .scheduledReceiptRemap {
                    return processOutput(stdout: #"{"formulae":[],"casks":[{"token":"canvas","installed":"1.0","artifacts":[{"app":["Canvas.app"]}]}]}"#)
                }
                return processOutput(stdout: #"{"formulae":[],"casks":[]}"#)
            }
            if args.contains("outdated") {
                if scenario == .scheduledReceiptRemap && args.contains("--cask") {
                    try mapCask("another/tap/canvas")
                }
                if final && scenario == .caskRemappedWhenWithdrawn {
                    try mapCask("another/tap/canvas")
                    return processOutput(stdout: #"{"casks":[]}"#)
                }
                if scenario == .caskBadDiscovery { return processOutput(stdout: #"{"formulae":[],"casks":[{"name":"canvas"}]}"#) }
                if final && scenario == .caskNewRepository {
                    try Data(#"{"release_repositories":{"test.fixture.Canvas":"sample/canvas"}}"#.utf8).write(to: config)
                }
                if final && scenario == .caskNewFeed {
                    try Data(#"{"electron_update_feeds":{"test.fixture.Canvas":"https://example.invalid/feed"}}"#.utf8).write(to: config)
                }
                if final && scenario == .caskRemappedDuringCheck { try mapCask("another/tap/canvas") }
                if final && scenario == .caskWithdrawn { return processOutput(stdout: #"{"casks":[]}"#) }
                if final && scenario == .caskWrongTap {
                    return processOutput(stdout: #"{"casks":[{"name":"canvas","full_token":"other/tap/canvas","current_version":"2"}]}"#)
                }
                let token = final && scenario == .caskRemapped ? "different" : "canvas"
                let changed = (final && scenario == .caskChanged) || (quit && scenario == .caskChangedAtQuit)
                let version = changed ? "3" : final && scenario == .caskMissingVersion ? "" : approved
                let row = #"{"name":"\#(token)","current_version":"\#(version)","pinned":\#(final && scenario == .caskPinned)}"#
                let rows = final && scenario == .caskAmbiguous ? row + "," + row : row
                return processOutput(stdout: #"{"formulae":[],"casks":[\#(rows)]}"#)
            }
            if args == ["/check"] {
                if final && scenario == .cancelCheck { withUnsafeCurrentTask { $0?.cancel() } }
                if quit && scenario == .cancelAfterQuitCheck { withUnsafeCurrentTask { $0?.cancel() } }
                if final && scenario == .commandCaskRemappedDuringCheck { try mapCask("other/tap/canvas") }
                if (final && scenario == .changedDuringCheck) || (quit && scenario == .changedAfterQuitCheck) {
                    try Data("replacement".utf8).write(to: executable)
                }
                if final && scenario == .commandChangedDuringCheck { try Data("{}".utf8).write(to: config) }
                let changed = (final && scenario == .commandChanged) || (quit && scenario == .commandChangedAtQuit)
                let version = changed ? "3" : scenario == .commandWhitespace ? " " : "2"
                return processOutput(stdout: #"{"state":"available","target_version":"\#(version)"}"#)
            }
            if args.contains("--probe") {
                if final && scenario == .sparkleChangedWhenCurrent {
                    try writeInfo(feed: "preview")
                    return processOutput(code: 4)
                }
                if final { platform.record("sparkle probe") }
                return processOutput()
            }
            if args.contains("upgrade") || args.contains("--check-immediately") || args.first?.hasPrefix("/apply") == true {
                platform.record("apply \(args.last!) cancelled=\(Task.isCancelled)")
                if scenario == .commandSuccess {
                    try writeInfo(feed: "stable", version: "2")
                    return processOutput()
                }
                throw EngineFailure("Simulated apply boundary")
            }
            throw EngineFailure("Unexpected fixture command")
        }
        func catalog() throws -> UpdateCatalog {
            try UpdateCatalog(configURL: config, stateDirectory: state, process: runner, platform: platform)
        }
        let initial = try catalog()
        if scenario == .scheduledReceiptRemap {
            let outcomes = try await initial.scheduledPackages(apply: true, only: [id])
            #expect(outcomes.map(\.status) == [.skipped])
            #expect(platform.events.withLock { $0 }.isEmpty)
            return
        }
        let row = try #require(initial.inventory().items.first { $0.path == bundle.path })
        let result = OSAllocatedUnfairLock(initialState: UpdateItem?.none)
        try await initial.check([row]) { item in result.withLock { $0 = item } }
        let target = try #require(result.withLock { $0 })
        if scenario == .commandWhitespace || scenario == .caskBadDiscovery {
            #expect(target.status == .failed)
            #expect(target.action != .install)
            return
        }
        try #require(target.action == .install && target.offeredVersion == approved)
        if scenario.hasCask { try #require(target.package?.id == "brew:cask:canvas") }
        reviewed.withLock { $0 = true }
        switch scenario {
        case .caskRemapped: try mapCask("different")
        case .caskRetapped: try mapCask("other/tap/canvas")
        case .commandToSparkle: try Data(sparkle.utf8).write(to: config)
        case .sparkleChanged: try writeInfo(feed: "preview")
        case .commandReconfigured:
            try Data(command.replacingOccurrences(of: "/apply", with: "/apply-different").utf8).write(to: config)
        default: break
        }

        let fresh = try catalog()
        let newRow = try #require(fresh.inventory().items.first { $0.path == bundle.path })
        let cache = UpdateCheckCache(attemptedAt: Date(), checkedAt: Date(), items: [target])
        let data = try JSONEncoder().encode(cache)
        let serialized = String(decoding: data, as: UTF8.self)
        #expect(!serialized.contains("/apply") && !serialized.contains("example.invalid"))
        let restored = try JSONDecoder().decode(UpdateCheckCache.self, from: data).restore(into: [newRow])
        switch scenario {
        case .commandReconfigured, .commandToSparkle, .caskRemapped, .caskRetapped, .sparkleChanged:
            #expect(restored.first?.action != .install)
        default:
            #expect(restored.first == target)
        }
        let task = Task {
            try await fresh.install(target) { progress in
                if scenario == .cancelProgress, progress.phase == .installing { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        let outcome = await task.result
        let events = platform.events.withLock { $0 }
        let report = FileManager.default.fileExists(atPath: state.appendingPathComponent("latest.json").path)
        switch scenario {
        case .commandSuccess:
            let updated = try outcome.get()
            #expect(updated.status == .current && updated.installedVersion == "2")
            let inventory = UpdateItem(name: row.name, bundleID: row.bundleID, path: row.path, routeID: row.routeID,
                                       installedVersion: "2", installedBuild: row.installedBuild, isRunning: running,
                                       isMacAppStoreApp: false, status: .readyToCheck, action: nil)
            let saved = UpdateCheckCache(attemptedAt: Date(), checkedAt: Date(), items: [updated])
            #expect(saved.restore(into: [inventory]).first?.status == .current)
        case .caskRemappedAtQuit, .sparkleChangedAtQuit, .caskChangedAtQuit, .commandChangedAtQuit,
             .commandCaskRemappedAtQuit, .changedAfterQuitCheck:
            #expect(throws: UpdateInstallFailure.self) { try outcome.get() }
            #expect(!events.contains(where: { $0.hasPrefix("apply ") }))
            #expect(events.suffix(2) == ["verify", "relaunch"])
            #expect(report)
        case .caskSame, .caskComposite, .commandSame, .sparkleSame:
            let argument = scenario.cask ? "canvas" : scenario.sparkle ? "--interactive" : "/apply"
            #expect(events.contains("apply \(argument) cancelled=false"))
            #expect(events.contains("quit") == running)
            #expect(report)
        case .caskWithdrawn:
            #expect(try outcome.get().status == .current)
            #expect(events.isEmpty && !report)
        case .cancelAfterQuitCheck:
            #expect(throws: CancellationError.self) { try outcome.get() }
            #expect(events == ["quit", "verify", "verify", "relaunch"])
            #expect(report)
        case .cancelCheck, .cancelProgress, .cancelSigner, .cancelQuit, .cancelQuitUntrusted:
            #expect(throws: CancellationError.self) { try outcome.get() }
            if scenario.cancelsAtQuit {
                let expected = scenario == .cancelQuit ? ["quit", "verify", "relaunch"] : ["quit", "verify"]
                #expect(events == expected)
            } else {
                #expect(events.isEmpty)
                #expect(!report)
            }
        default:
            #expect(throws: EngineFailure.self) { try outcome.get() }
            #expect(events.isEmpty)
            #expect(!report)
        }
    }

    @Test(arguments: [PackageManagerID.npm, .pnpm, .yarn])
    func unreadableOutdatedResultIsNeverCurrent(_ manager: PackageManagerID) async throws {
        let root = temporaryURL()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let tool = root.appendingPathComponent(manager.rawValue)
        try Data().write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let runner = UpdaterProcess(searchPath: root.path) { args, _ in
            if args.contains("dir") { return processOutput(stdout: root.path) }
            guard args.contains("outdated") else { throw EngineFailure("Unexpected fixture command") }
            let output = manager == .yarn ? #"{"type":"error","data":"network failure"}"# : #"{"canvas":{"current":"1"}}"#
            return processOutput(code: 1, stdout: output)
        }
        let catalog = try UpdateCatalog(configURL: nil, stateDirectory: root, process: runner,
                                        platform: Recorder(app: sample(), scenario: .commandSame))
        let package = try #require(ManagedPackage(manager: manager, name: "canvas"))
        let row = UpdateItem(name: package.name, bundleID: nil, path: nil, package: package, packageCanUpgrade: true,
                             installedVersion: "1", isRunning: false, isMacAppStoreApp: false,
                             status: .readyToCheck, action: nil)
        let result = OSAllocatedUnfairLock(initialState: UpdateItem?.none)
        try await catalog.check([row]) { item in result.withLock { $0 = item } }
        let checked = try #require(result.withLock { $0 })
        #expect(checked.status == .failed)
        #expect(checked.action == nil)
        #expect(!checked.detail.contains("network failure"))
    }
}

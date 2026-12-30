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
        case unmanagedSparkle, sparkleWithoutBrew, ownedBeforeInstall, ownedDuringProbe, ownedDuringQuit, brewAppeared, conflictingOwners
        case roomUnavailable, roomMalformed, metadataUnreadable, roomUnavailableAtQuit, cancelOwnershipRead
        case reopenedAfterQuit
        case derivedStable, derivedChangedDuringProbe, derivedChangedAtQuit, derivedWithdrawnAtQuit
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
        var gainsOwnerAtProbe: Bool {
            [.ownedDuringProbe, .brewAppeared, .conflictingOwners,
             .roomUnavailable, .roomMalformed, .metadataUnreadable].contains(self)
        }
        var gainsOwnerAtQuit: Bool { [.ownedDuringQuit, .roomUnavailableAtQuit].contains(self) }
        var acquiresCask: Bool { self == .ownedBeforeInstall || gainsOwnerAtProbe || gainsOwnerAtQuit }
        var derivedFeed: Bool {
            [.derivedStable, .derivedChangedDuringProbe, .derivedChangedAtQuit, .derivedWithdrawnAtQuit].contains(self)
        }
        var automaticSparkle: Bool {
            acquiresCask || derivedFeed || [.unmanagedSparkle, .sparkleWithoutBrew, .reopenedAfterQuit, .cancelOwnershipRead].contains(self)
        }
        var sparkle: Bool {
            automaticSparkle || [.sparkleSame, .sparkleChanged, .sparkleChangedAtQuit, .sparkleChangedWhenCurrent].contains(self)
        }
        var runningOnly: Bool {
            cancelsAtQuit || gainsOwnerAtQuit || self == .reopenedAfterQuit ||
                [.derivedChangedAtQuit, .derivedWithdrawnAtQuit, .caskRemappedAtQuit, .caskChangedAtQuit, .sparkleChangedAtQuit, .commandChangedAtQuit,
                 .cancelAfterQuitCheck, .commandCaskRemappedAtQuit, .changedAfterQuitCheck].contains(self)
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
            events.withLock { events in
                if events.contains("opened") {
                    return [AppProcess(bundleID: app.bundleID, name: app.name, path: app.path,
                                       pid: 11, launched: 2, executable: app.metadata.executable)]
                }
                return events.contains("quit") ? [] : app.processes
            }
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
        let states: [UpdateItem.Status] = [.ownedBeforeInstall, .ownedDuringProbe, .ownedDuringQuit].contains(scenario)
            ? [.current, .available, .excluded] : [.available]
        return (scenario.runningOnly ? [true] : [true, false]).flatMap { running in
            states.map { (scenario, running, $0) }
        }
    })
    func reviewedApp(_ scenario: Scenario, running: Bool, newOwnerStatus: UpdateItem.Status) async throws {
        try await exercise(scenario, running: running, newOwnerStatus: newOwnerStatus)
    }

    enum RunMode: CaseIterable { case scheduled, manual, confirmed }

    @Test(arguments: [Scenario.unmanagedSparkle, .ownedDuringProbe, .ownedDuringQuit, .reopenedAfterQuit,
                      .commandChangedDuringCheck, .sparkleChangedAtQuit, .roomUnavailable, .metadataUnreadable,
                      .derivedStable, .derivedChangedDuringProbe, .derivedChangedAtQuit, .derivedWithdrawnAtQuit], RunMode.allCases)
    func engineApply(_ scenario: Scenario, mode: RunMode) async throws {
        try await exercise(scenario, running: true, newOwnerStatus: .excluded, mode: mode)
    }

    @Test(arguments: [Scenario.ownedBeforeInstall, .commandToSparkle, .commandReconfigured, .caskRetapped, .caskSame])
    func confirmedPreview(_ scenario: Scenario) async throws {
        try await exercise(scenario, running: true, newOwnerStatus: .excluded, mode: .confirmed)
    }

    @Test(arguments: [Scenario.caskSame, .unmanagedSparkle, .ownedDuringProbe, .ownedDuringQuit,
                      .caskRemappedAtQuit, .cancelOwnershipRead, .cancelAfterQuitCheck])
    func unrelatedCompactToolPreservesReviewedAction(_ scenario: Scenario) async throws {
        try await exercise(scenario, running: true, newOwnerStatus: .excluded, compact: true)
    }

    @Test(arguments: [Scenario.caskSame, .caskRetapped, .caskRemappedDuringCheck, .caskRemappedAtQuit,
                      .ownedDuringProbe, .ownedDuringQuit, .cancelOwnershipRead, .cancelAfterQuitCheck].flatMap { scenario in
        (scenario.runningOnly ? [true] : [true, false]).map { (scenario, $0) }
    })
    func reviewedCompactRegistration(_ scenario: Scenario, running: Bool) async throws {
        try await exercise(scenario, running: running, newOwnerStatus: .excluded, compact: true, compactOwner: true)
    }

    @Test(arguments: [Scenario.caskSame, .caskRetapped, .ownedDuringProbe, .ownedDuringQuit,
                      .caskWrongTap, .caskAmbiguous, .caskMissingVersion, .caskChangedAtQuit])
    func confirmedCompactRegistration(_ scenario: Scenario) async throws {
        try await exercise(scenario, running: true, newOwnerStatus: .excluded, mode: .confirmed, compact: true, compactOwner: true)
    }

    enum ConfirmationChange: CaseIterable { case incomplete, replacedAfterQuit, withdrawnWithoutReceipt }

    @Test(arguments: ConfirmationChange.allCases)
    func confirmedCaskRequiresCurrentEvidence(_ change: ConfirmationChange) async throws {
        try await exercise(.caskSame, running: true, newOwnerStatus: .excluded, mode: .confirmed,
                           compact: true, compactOwner: true, change: change)
    }

    private func exercise(_ scenario: Scenario, running: Bool, newOwnerStatus: UpdateItem.Status,
                          mode: RunMode? = nil, compact: Bool = false, compactOwner: Bool = false,
                          change: ConfirmationChange? = nil) async throws {
        let root = temporaryURL()
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = root.appendingPathComponent("Canvas.app")
        let macOS = bundle.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let id = scenario.derivedFeed ? "io.tailscale.ipn.macsys" : "test.fixture.Canvas"
        let plist = ["CFBundleIdentifier": id, "CFBundleExecutable": "Canvas",
                     "CFBundleShortVersionString": "1.0", "CFBundleVersion": "12"]
        @Sendable func writeInfo(feed: String, version: String = "1.0") throws {
            var values = plist
            values["CFBundleShortVersionString"] = version
            if scenario.sparkle {
                try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents/Frameworks/Sparkle.framework"),
                                                        withIntermediateDirectories: true)
                if scenario.derivedFeed {
                    if feed == "stable" { values["SUPublicEDKey"] = Data(repeating: 1, count: 32).base64EncodedString() }
                } else {
                    values["SUFeedURL"] = "https://example.invalid/\(feed).xml"
                }
            }
            try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
                .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        }
        try writeInfo(feed: "stable", version: scenario.derivedFeed ? "1.106.5" : "1.0")
        if scenario == .scheduledReceiptRemap {
            let directory = bundle.appendingPathComponent("Contents/_MASReceipt")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("fixture".utf8).write(to: directory.appendingPathComponent("receipt"))
        }
        let executable = macOS.appendingPathComponent("Canvas")
        let tools = mode == nil ? root : root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        let brew = tools.appendingPathComponent("brew")
        @Sendable func makeTool(_ tool: URL) throws {
            try Data("marker".utf8).write(to: tool)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        }
        try makeTool(executable)
        try makeTool(root.appendingPathComponent("sparkle"))
        if scenario != .brewAppeared && scenario != .sparkleWithoutBrew { try makeTool(brew) }
        let process = AppProcess(bundleID: id, name: "Canvas", path: bundle.path, pid: 10, launched: 1, executable: executable.path)
        let app = ManagedApp(bundleID: id, name: "Canvas", path: bundle.path, processes: running ? [process] : [],
                             metadata: try BundleMetadata.read(bundle.path, observed: []), stale: false)
        let config = root.appendingPathComponent("config.json")
        let state = root.appendingPathComponent("state")
        let room = root.appendingPathComponent("Caskroom")
        if compact { try writeCompactTool(in: room) }
        let metadata = room.appendingPathComponent(compactOwner ? "canvas/.metadata/1/20261229123456.123/Casks" : "canvas/.metadata/one/two/Casks")
        @Sendable func mapCask(_ name: String, file: String = "canvas.json") throws {
            if compactOwner {
                if name == "canvas" {
                    try writeCompactCanvas(in: room, bundle: bundle)
                } else {
                    // The replacement remains valid and uses the very same token, path and offer.
                    let replacement = room.appendingPathComponent("canvas/.metadata/1/20261230123456.123/Casks")
                    try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: true)
                    try Data("{}".utf8).write(to: replacement.appendingPathComponent(file))
                }
                return
            }
            try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["full_token": name, "artifacts": [["app": [bundle.path]]]])
                .write(to: metadata.appendingPathComponent(file))
        }
        if scenario.hasCask { try mapCask("canvas") }
        if scenario == .unmanagedSparkle {
            let other = room.appendingPathComponent("other/.metadata")
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: other.appendingPathComponent("config.json"))
        }
        let platform = Recorder(app: app, scenario: scenario, onQuit: {
            if scenario == .caskRemappedAtQuit || scenario == .commandCaskRemappedAtQuit { try mapCask("other/tap/canvas") }
            if scenario == .sparkleChangedAtQuit { try writeInfo(feed: "preview") }
            if scenario == .derivedChangedAtQuit { try writeInfo(feed: "stable", version: "1.107.0") }
            if scenario == .derivedWithdrawnAtQuit { try writeInfo(feed: "withdrawn", version: "1.106.5") }
            if scenario.gainsOwnerAtQuit { try mapCask("canvas") }
        })
        let command = #"{"apps":{"test.fixture.Canvas":{"backend":"command","check":["/check"],"apply":["/apply"]}}}"#
        let sparkle = #"{"apps":{"test.fixture.Canvas":{"backend":"sparkle","executable":"\#(root.path)/sparkle"}}}"#
        let settings: String
        if scenario.automaticSparkle {
            settings = #"{"sparkle_cli":"\#(root.path)/sparkle","schedule_scope":"apps","hour":0,"timezone":"UTC"}"#
        } else if change == .withdrawnWithoutReceipt { settings = #"{"restart_current":false}"# }
        else if scenario.cask { settings = "{}" }
        else { settings = scenario.sparkle ? sparkle : command }
        try Data(settings.utf8).write(to: config)
        let approved = scenario == .caskComposite ? "2,123" : scenario.sparkle ? "" : "2"
        let reviewed = OSAllocatedUnfairLock(initialState: false)
        let previewing = OSAllocatedUnfairLock(initialState: false)
        let runner = UpdaterProcess(searchPath: tools.path) { args, _ in
            if previewing.withLock({ $0 }) { Issue.record("Preview launched a program") }
            let final = reviewed.withLock { $0 }
            let quit = platform.events.withLock { $0.contains("quit") }
            if args.contains("--caskroom") {
                if quit && scenario == .reopenedAfterQuit { platform.record("opened") }
                if scenario == .cancelOwnershipRead, platform.events.withLock({ $0.contains("sparkle probe") }) {
                    withUnsafeCurrentTask { $0?.cancel() }
                    throw CancellationError()
                }
                if final && FileManager.default.fileExists(atPath: metadata.path) {
                    if scenario == .roomUnavailable || scenario == .roomUnavailableAtQuit { throw EngineFailure("Fixture error") }
                    if scenario == .roomMalformed { return processOutput(stdout: "unknown") }
                }
                return processOutput(stdout: room.path)
            }
            if args.contains("info") {
                if scenario.acquiresCask, FileManager.default.fileExists(atPath: metadata.path) {
                    let cask: [String: Any] = ["token": "canvas", "installed": "1.0", "pinned": newOwnerStatus == .excluded,
                                               "artifacts": [["app": [bundle.path]]]]
                    let data = try JSONSerialization.data(withJSONObject: ["formulae": [], "casks": [cask]])
                    return processOutput(stdout: String(decoding: data, as: UTF8.self))
                }
                if scenario == .scheduledReceiptRemap {
                    return processOutput(stdout: #"{"formulae":[],"casks":[{"token":"canvas","installed":"1.0","artifacts":[{"app":["Canvas.app"]}]}]}"#)
                }
                return processOutput(stdout: #"{"formulae":[],"casks":[]}"#)
            }
            if args.contains("outdated") {
                if final && change == .replacedAfterQuit && quit { try writeInfo(feed: "stable", version: "1.5") }
                if final && change == .withdrawnWithoutReceipt {
                    try FileManager.default.removeItem(at: room.appendingPathComponent("canvas/.metadata/INSTALL_RECEIPT.json"))
                    return processOutput(stdout: #"{"casks":[]}"#)
                }
                if scenario.acquiresCask {
                    guard newOwnerStatus != .current, FileManager.default.fileExists(atPath: metadata.path) else {
                        return processOutput(stdout: #"{"formulae":[],"casks":[]}"#)
                    }
                    return processOutput(stdout: #"{"formulae":[],"casks":[{"name":"canvas","current_version":"2","pinned":\#(newOwnerStatus == .excluded)}]}"#)
                }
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
                if scenario.derivedFeed { #expect(args.contains("https://pkgs.tailscale.com/stable/appcast.xml")) }
                if final && scenario == .derivedChangedDuringProbe { try writeInfo(feed: "stable", version: "1.107.0") }
                if final && scenario.gainsOwnerAtProbe {
                    if scenario == .brewAppeared { try makeTool(brew) }
                    if scenario == .conflictingOwners { try mapCask("other/tap/canvas", file: "other.json") }
                    try mapCask("canvas")
                    if scenario == .metadataUnreadable {
                        try Data("{".utf8).write(to: metadata.appendingPathComponent("canvas.json"))
                    }
                }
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
        func checkCanvas(_ catalog: UpdateCatalog) async throws -> UpdateItem {
            let row = try #require(catalog.inventory().items.first { $0.path == bundle.path })
            let result = OSAllocatedUnfairLock(initialState: UpdateItem?.none)
            try await catalog.check([row]) { item in result.withLock { $0 = item } }
            return try #require(result.withLock { $0 })
        }
        if let mode {
            let engine = NativeEngine(configURL: config, stateDirectory: state, process: runner, platform: platform)
            var confirmed: [RunResult]?
            if mode == .confirmed {
                previewing.withLock { $0 = true }
                let preview = try await engine.execute(.run)
                var cli = engine
                cli.includePreviewIDs = false
                let external = try await cli.execute(.run)
                previewing.withLock { $0 = false }
                #expect(!String(decoding: external.data, as: UTF8.self).contains("preview_id"))
                #expect(!String(decoding: preview.data, as: UTF8.self).contains("/apply"))
                confirmed = try JSONDecoder().decode(RunReport.self, from: preview.data).results
                try #require(confirmed?.map(\.status) == [.planned])
                try #require(confirmed?.first?.previewID != nil)
                if change == .incomplete {
                    try Data("invalid".utf8).write(to: room.appendingPathComponent("tool/.metadata/INSTALL_RECEIPT.json"))
                }
                switch scenario {
                case .ownedBeforeInstall: try mapCask("canvas")
                case .caskRetapped: try mapCask("other/tap/canvas")
                case .commandToSparkle: try Data(sparkle.utf8).write(to: config)
                case .commandReconfigured:
                    try Data(command.replacingOccurrences(of: "/apply", with: "/apply-different").utf8).write(to: config)
                default: break
                }
            }
            reviewed.withLock { $0 = true }
            let result = try await engine.execute(.run, apply: true, due: mode == .scheduled, only: [id],
                                                  confirmed: confirmed) { date("2026-11-20T20:00:00Z") }
            let report = try JSONDecoder().decode(RunReport.self, from: result.data)
            #expect(!String(decoding: result.data, as: UTF8.self).contains("preview_id"))
            let events = platform.events.withLock { $0 }
            if let change {
                #expect(result.exitCode == 2 && report.results.map(\.status) == [.failed])
                #expect(events == (change == .replacedAfterQuit ? ["quit", "verify", "verify", "relaunch"] : []))
                return
            }
            switch scenario {
            case .unmanagedSparkle, .caskSame, .derivedStable:
                #expect(events.contains(where: { $0.hasPrefix("apply ") && $0.hasSuffix("cancelled=false") }))
            case .ownedDuringProbe, .ownedDuringQuit:
                let beforeQuit = scenario == .ownedDuringProbe
                #expect(report.results.map(\.status) == [beforeQuit ? .skipped : .failed])
                let expected = beforeQuit ? ["sparkle probe"] : ["sparkle probe", "quit", "verify", "verify", "relaunch"]
                #expect(events == expected)
                let checked = try await checkCanvas(catalog())
                #expect(checked.package?.name == "canvas" && checked.status == .excluded)
            case .reopenedAfterQuit:
                #expect(report.results.map(\.status) == [.failed])
                #expect(events == ["sparkle probe", "quit", "verify", "opened"])
            case .caskWrongTap, .caskAmbiguous, .caskMissingVersion:
                #expect(report.results.map(\.status) == [.failed])
                #expect(events.isEmpty)
            case .caskChangedAtQuit:
                #expect(report.results.map(\.status) == [.failed])
                #expect(!events.contains(where: { $0.hasPrefix("apply ") }))
                #expect(events.suffix(2) == ["verify", "relaunch"])
            case .roomUnavailable, .metadataUnreadable:
                #expect(result.exitCode == 2 && report.results.map(\.status) == [.failed])
                #expect(report.results.first?.status.needsAttention == true)
                #expect(report.results.first?.detail.contains("Fixture error") == false)
                #expect(events == ["sparkle probe"])
            case .derivedChangedDuringProbe:
                #expect(report.results.map(\.status) == [.skipped])
                #expect(events == ["sparkle probe"])
            case .sparkleChangedAtQuit, .derivedChangedAtQuit, .derivedWithdrawnAtQuit:
                #expect(report.results.map(\.status) == [.failed])
                #expect(events == ["sparkle probe", "quit", "verify", "verify", "relaunch"])
            default:
                #expect(report.results.map(\.status) == [.skipped])
                #expect(events.isEmpty)
            }
            return
        }
        let initial = try catalog()
        if scenario == .scheduledReceiptRemap {
            let outcomes = try await initial.scheduledPackages(apply: true, only: [id])
            #expect(outcomes.map(\.status) == [.skipped])
            #expect(platform.events.withLock { $0 }.isEmpty)
            return
        }
        let target = try await checkCanvas(initial)
        if scenario == .commandWhitespace || scenario == .caskBadDiscovery {
            #expect(target.status == .failed)
            #expect(target.action != .install)
            return
        }
        try #require(target.action == .install && target.offeredVersion == approved)
        if scenario.hasCask { try #require(target.package?.id == "brew:cask:canvas") }
        if scenario.automaticSparkle { try #require(target.package == nil && target.updater == .sparkle) }
        reviewed.withLock { $0 = true }
        switch scenario {
        case .ownedBeforeInstall: try mapCask("canvas")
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
        case .commandReconfigured, .commandToSparkle, .caskRemapped, .caskRetapped, .sparkleChanged, .ownedBeforeInstall:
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
        if scenario.acquiresCask && scenario != .conflictingOwners && scenario != .metadataUnreadable {
            reviewed.withLock { $0 = false }
            let checked = try await checkCanvas(catalog())
            #expect(checked.updater == .homebrew && checked.package?.name == "canvas")
            #expect(checked.status == newOwnerStatus)
            #expect(!checked.hasSameUpdateRoute(as: target))
        }
        switch scenario {
        case .reopenedAfterQuit:
            #expect(throws: UpdateInstallFailure.self) { try outcome.get() }
            #expect(events == ["sparkle probe", "quit", "verify", "opened"])
            #expect(report)
        case .cancelOwnershipRead:
            #expect(throws: CancellationError.self) { try outcome.get() }
            #expect(events == ["sparkle probe"])
            #expect(!report)
        case .ownedDuringProbe, .brewAppeared, .conflictingOwners, .roomUnavailable, .roomMalformed, .metadataUnreadable, .derivedChangedDuringProbe:
            #expect(throws: EngineFailure.self) { try outcome.get() }
            #expect(events == ["sparkle probe"])
            #expect(!report)
        case .ownedDuringQuit, .roomUnavailableAtQuit, .derivedChangedAtQuit, .derivedWithdrawnAtQuit:
            #expect(throws: UpdateInstallFailure.self) { try outcome.get() }
            #expect(events == ["sparkle probe", "quit", "verify", "verify", "relaunch"])
            #expect(report)
        case .commandSuccess:
            let updated = try outcome.get()
            #expect(updated.status == .current && updated.installedVersion == "2")
            let inventory = UpdateItem(name: target.name, bundleID: target.bundleID, path: target.path, routeID: target.routeID,
                                       installedVersion: "2", installedBuild: target.installedBuild, isRunning: running,
                                       isMacAppStoreApp: false, status: .readyToCheck, action: nil)
            let saved = UpdateCheckCache(attemptedAt: Date(), checkedAt: Date(), items: [updated])
            #expect(saved.restore(into: [inventory]).first?.status == .current)
        case .caskRemappedAtQuit, .sparkleChangedAtQuit, .caskChangedAtQuit, .commandChangedAtQuit,
             .commandCaskRemappedAtQuit, .changedAfterQuitCheck:
            #expect(throws: UpdateInstallFailure.self) { try outcome.get() }
            #expect(!events.contains(where: { $0.hasPrefix("apply ") }))
            #expect(events.suffix(2) == ["verify", "relaunch"])
            #expect(report)
        case .caskSame, .caskComposite, .commandSame, .sparkleSame, .unmanagedSparkle, .sparkleWithoutBrew, .derivedStable:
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

extension ReviewedInstallTests {
    enum ToolChange: CaseIterable { case unchanged, contradictory, missing, policyChanged, acquiredApp, wrongOffer, cancelled, withdrawnMissing, withdrawnCancelled }

    @Test(arguments: ToolChange.allCases, [true, false])
    func standaloneToolMustStayStandalone(_ change: ToolChange, scheduled: Bool) async throws {
        let root = temporaryURL()
        defer { try? FileManager.default.removeItem(at: root) }
        let room = root.appendingPathComponent("Caskroom")
        try writeCompactTool(in: room)
        let brew = root.appendingPathComponent("brew")
        try Data().write(to: brew)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: brew.path)
        let applying = OSAllocatedUnfairLock(initialState: false)
        let upgrades = OSAllocatedUnfairLock(initialState: 0)
        let process = UpdaterProcess(searchPath: root.path) { args, _ in
            if args.contains("--caskroom") { return processOutput(stdout: room.path) }
            if args.contains("info") {
                let version = upgrades.withLock { $0 > 0 ? "2" : "1" }
                return processOutput(stdout: #"{"formulae":[],"casks":[{"token":"tool","installed":"\#(version)","artifacts":[{"binary":["tool"]}]}]}"#)
            }
            if args.contains("outdated") {
                if applying.withLock({ $0 }), !args.contains("HOMEBREW_FORCE_API_AUTO_UPDATE=1") {
                    let meta = room.appendingPathComponent("tool/.metadata")
                    switch change {
                    case .unchanged: break
                    case .cancelled: withUnsafeCurrentTask { $0?.cancel() }
                    case .withdrawnCancelled, .withdrawnMissing:
                        if change == .withdrawnMissing {
                            try FileManager.default.removeItem(at: meta.appendingPathComponent("INSTALL_RECEIPT.json"))
                        } else { withUnsafeCurrentTask { $0?.cancel() } }
                        return processOutput(stdout: #"{"formulae":[],"casks":[]}"#)
                    case .wrongOffer:
                        return processOutput(stdout: #"{"formulae":[],"casks":[{"name":"tool","full_token":"other/tap/tool","current_version":"2"}]}"#)
                    case .contradictory:
                        try Data(#"{"artifacts":[]}"#.utf8).write(to: meta.appendingPathComponent("1/20261229123456.123/Casks/tool.json"))
                    case .missing: try FileManager.default.removeItem(at: meta.appendingPathComponent("INSTALL_RECEIPT.json"))
                    case .policyChanged: try Data(#"{"explicit":{"appdir":"/Other"}}"#.utf8).write(to: meta.appendingPathComponent("config.json"))
                    case .acquiredApp:
                        let bundle = root.appendingPathComponent("Other.app")
                        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
                        try FileManager.default.createSymbolicLink(at: room.appendingPathComponent("tool/1/Other.app"), withDestinationURL: bundle)
                        try writeCompactTool(in: room, artifacts: [["app": ["Other.app", ["target": bundle.path]]]])
                    }
                }
                return processOutput(stdout: #"{"formulae":[],"casks":[{"name":"tool","current_version":"2"}]}"#)
            }
            if args.contains("upgrade") { upgrades.withLock { $0 += 1 }; return processOutput() }
            throw EngineFailure("Unexpected fixture invocation")
        }
        let platform = Recorder(app: sample(), scenario: .commandSame)
        let catalog = try UpdateCatalog(configURL: nil, stateDirectory: root, process: process, platform: platform)
        if scheduled {
            applying.withLock { $0 = true }
            let result = await Task { try await catalog.scheduledPackages(apply: true, only: []) }.result
            if change == .unchanged { #expect(try result.get().map(\.status) == [.updated]) }
            else if change == .cancelled || change == .withdrawnCancelled { #expect(throws: CancellationError.self) { try result.get() } }
            else { #expect(try result.get().map(\.status) == [.failed]) }
        } else {
            let row = try #require(catalog.inventory().items.first { $0.package?.name == "tool" })
            let checked = OSAllocatedUnfairLock(initialState: UpdateItem?.none)
            try await catalog.check([row]) { item in checked.withLock { $0 = item } }
            let target = try #require(checked.withLock { $0 })
            try #require(target.action == .install)
            applying.withLock { $0 = true }
            let result = await Task { try await catalog.install(target) }.result
            if change == .unchanged { #expect(try result.get().status == .current) }
            else { #expect(throws: (any Error).self) { try result.get() } }
        }
        #expect(upgrades.withLock { $0 } == (change == .unchanged ? 1 : 0))
    }
}

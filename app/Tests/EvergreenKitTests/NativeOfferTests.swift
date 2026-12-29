import Foundation
import os
import Testing
@testable import EvergreenKit

struct NativeOfferTests {
    enum Probe: CaseIterable { case current, offered, failed }

    @Test(arguments: [UpdateBackend.Kind.google, .docker], Probe.allCases)
    func checksBeforeQuittingOrInstalling(kind: UpdateBackend.Kind, probe: Probe) throws {
        let root = temporaryURL()
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = root.appendingPathComponent("Helpers/Test.bundle/Contents/Helpers/ksadmin")
        let updater = root.appendingPathComponent("MacOS/GoogleUpdater")
        for file in [helper, updater] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
        }
        let config = root.appendingPathComponent("config.json")
        try Data(#"{"restart_current":false}"#.utf8).write(to: config)
        let app = sample()
        let platform = FakePlatform([app])
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        let scope = ["--productid", app.bundleID, "--user-store"]
        let process = UpdaterProcess { arguments, _ in
            let action = arguments[1] == "desktop" ? arguments[3] : arguments[1]
            calls.withLock { $0.append(action) }
            switch arguments {
            case [helper.path, "--print-tickets"] + scope:
                return processOutput(stdout: "productID=\(app.bundleID)\nversion=1.0\nxc=<KSPathExistenceChecker path=\(app.path)>")
            case [helper.path, "--list"] + scope:
                let offer = probe == .offered ? "{ kServerProductID = \"\(app.bundleID)\"; kServerVersion = \"2.0\"; }\n" : ""
                return processOutput(code: probe == .failed ? 1 : 0, stdout: "Available updates: (\n\(offer))\n")
            case ["/docker", "desktop", "update", "--check-only"]:
                let available = probe == .offered && !calls.withLock { $0.contains("--quiet") }
                return processOutput(code: probe == .failed ? 1 : 0,
                                     stdout: available ? "An update is available" : "Docker Desktop is up to date")
            case ["/docker", "info", "--format", "{{.ServerVersion}}"]:
                return processOutput(stdout: "1.0")
            case [helper.path, "--install"] + scope, ["/docker", "desktop", "update", "--quiet"]:
                return processOutput()
            default:
                throw EngineFailure("Unexpected command")
            }
        }
        let backend = UpdateBackend(kind: kind, process: process, executable: kind == .google ? helper.path : "/docker")
        let coordinator = UpdateCoordinator(platform: platform, config: try EngineConfiguration(url: config)) { _ in backend }
        let outcome = coordinator.handle(app, apply: true)
        var expected = kind == .google ? ["--print-tickets", "--list"] : ["--check-only"]
        if probe == .offered {
            // An unchanged bundle after a real offer is still inconclusive.
            #expect(outcome.status == .checkedAndRelaunched)
            #expect(outcome.attemptedUpdate)
            #expect(platform.events.contains("signature"))
            #expect(platform.events.contains("verify"))
            expected += kind == .google ? ["--print-tickets", "--install"] : ["--quiet", "info", "--check-only"]
        } else {
            #expect(outcome.status == (probe == .current ? .current : .failed))
            #expect(!outcome.attemptedUpdate)
            #expect(platform.events == ["current"])
        }
        #expect(calls.withLock { $0 } == expected)
        if kind == .google {
            let other = sample(path: "/Applications/Other.app")
            #expect(throws: EngineFailure.self) { try backend.check(other) }
            #expect(throws: EngineFailure.self) { try backend.apply(other) }
            #expect(calls.withLock { $0 } == expected + ["--print-tickets", "--print-tickets"])
        }
    }
}

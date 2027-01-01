import Foundation
import os
import Testing
@testable import EvergreenKit

func freshBrewCheck(_ executable: String) -> [String] {
    ["/usr/bin/env", "HOMEBREW_FORCE_API_AUTO_UPDATE=1",
     "HOMEBREW_API_AUTO_UPDATE_SECS=0", executable, "outdated", "--json=v2"]
}

struct BrewPackagesTests {
    @Test func readsFormulaeAndCasksWithoutLosingTheirPackageType() throws {
        let process = UpdaterProcess { arguments, _ in
            #expect(arguments == ["/brew", "info", "--json=v2", "--installed"])
            return ProcessOutput(exitCode: 0, stdout: Data("""
            {
              "formulae": [{"name":"example", "installed":[{"version":"1.0"}], "pinned":true}],
              "casks": [
                {"token":"example","full_token":"vendor/tools/example","installed":"2.0","artifacts":[{"font":["Example.ttf"]}]},
                {"token":"example-app","installed":"3.0","artifacts":[{"app":["Example.app"]}]},
                {"token":"example-pkg","installed":"4.0","artifacts":[{"pkg":["Example.pkg"]}]}
              ]
            }
            """.utf8), stderr: Data())
        }
        let brew = BrewPackages(executable: "/brew", process: process)
        let installed = try brew.installed()
        let formula = try #require(ManagedPackage(name: "example", kind: .formula))
        let font = try #require(ManagedPackage(name: "vendor/tools/example", kind: .cask))
        let app = try #require(ManagedPackage(name: "example-app", kind: .cask))
        let installer = try #require(ManagedPackage(name: "example-pkg", kind: .cask))
        #expect(installed[formula]?.pinned == true)
        #expect(installed[font]?.canUpgrade == true)
        #expect(font.offerID == "brew:cask:example")
        #expect(installed[app]?.canUpgrade == false)
        #expect(installed[installer]?.canUpgrade == false)
        #expect(ManagedPackage(name: "--force", kind: .formula) == nil)
    }

    @Test func onlyCasksAcceptCommaSeparatedVersionFields() throws {
        let cask = try #require(ManagedPackage(name: "example", kind: .cask))
        let formula = try #require(ManagedPackage(name: "example", kind: .formula))
        let tool = try #require(ManagedPackage(manager: .npm, name: "example"))
        let version = "2.0,build2,a"
        #expect(cask.acceptsOfferVersion(version))
        #expect(!formula.acceptsOfferVersion(version))
        #expect(!tool.acceptsOfferVersion(version))
        for invalid in ["", ",1", "1,", "1,,2", "1,--flag", "1,a/b", "1,2 3", "latest,1", "HEAD,2",
                        "1," + String(repeating: "a", count: 127)] {
            #expect(!cask.acceptsOfferVersion(invalid))
        }
    }

    @Test(arguments: [ManagedPackage.Kind.formula, .cask], [true, false])
    func scopedUpgradeRequiresCompleteOfferedVersion(kind: ManagedPackage.Kind, installsOffer: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let executable = root.appendingPathComponent("brew")
        try Data().write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let config = root.appendingPathComponent("config.json")
        try Data("{}".utf8).write(to: config)
        let state = root.appendingPathComponent("state", isDirectory: true)
        let original = kind == .cask ? "1.0,build1,a" : "1.0"
        let offer = kind == .cask ? "2.0,build2,a" : "2.0"
        let version = OSAllocatedUnfairLock(initialState: original)
        let commands = OSAllocatedUnfairLock(initialState: [[String]]())
        let runner = UpdaterProcess(searchPath: root.path) { arguments, _ in
            let output: String
            switch arguments {
            case [executable.path, "--caskroom"]:
                output = root.appendingPathComponent("Caskroom").path
            case [executable.path, "info", "--json=v2", "--installed"]:
                let installed = version.withLock { $0 }
                if kind == .cask {
                    output = #"{"formulae":[],"casks":[{"token":"example","installed":"\#(installed)","artifacts":[{"binary":["example"]}]}]}"#
                } else {
                    output = #"{"formulae":[{"name":"example","installed":[{"version":"\#(installed)"}]}],"casks":[]}"#
                }
            case [executable.path, "outdated", "--json=v2"]:
                let list = kind == .cask ? "casks" : "formulae"
                let empty = kind == .cask ? "formulae" : "casks"
                output = #"{"\#(list)":[{"name":"example","current_version":"\#(offer)","pinned":false}],"\#(empty)":[]}"#
            default:
                commands.withLock { $0.append(arguments) }
                if installsOffer { version.withLock { $0 = offer } }
                else if kind == .cask { version.withLock { $0 = "2.0,build3,a" } }
                output = ""
            }
            return ProcessOutput(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
        }
        let package = try #require(ManagedPackage(name: "example", kind: kind))
        let item = UpdateItem(name: package.name, bundleID: nil, path: nil, package: package,
                              installedVersion: original, isRunning: false, isMacAppStoreApp: false, repository: nil,
                              status: .available, action: .install, offeredVersion: offer)
        let catalog = try UpdateCatalog(configURL: config, stateDirectory: state, process: runner)
        if installsOffer {
            let result = try await catalog.install(item)
            #expect(result.status == .current)
            #expect(result.installedVersion == offer)
        } else {
            await #expect(throws: EngineFailure.self) { try await catalog.install(item) }
        }
        let flags = kind == .cask ? ["--cask", "--no-quit"] : ["--formula"]
        let command = ["/usr/bin/env", "HOMEBREW_NO_ASK=1", "HOMEBREW_NO_AUTO_UPDATE=1", executable.path, "upgrade"]
        #expect(commands.withLock { $0 } == [command + flags + ["example"]])
        let report = try JSONDecoder().decode(RunReport.self, from: NativeState(directory: state).status())
        #expect(report.results.first?.status == (installsOffer ? .updated : .failed))
    }
}

extension BrewPackagesTests {
    @Test func scheduledToolsUpgradeOnlyStandaloneCasksOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let brew = root.appendingPathComponent("brew")
        try Data().write(to: brew)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: brew.path)
        let config = root.appendingPathComponent("config.json")
        try Data(#"{"hour":0,"minute":0,"schedule_scope":"packages","automatic_runs":true}"#.utf8).write(to: config)
        let commands = OSAllocatedUnfairLock(initialState: [String]())
        let refreshes = OSAllocatedUnfairLock(initialState: 0)
        for token in ["ngrok", "android-commandlinetools"] {
            try writeCompactTool(in: root.appendingPathComponent("Caskroom"), token: token)
        }
        let runner = UpdaterProcess(searchPath: root.path) { args, _ in
            let output: String
            switch args {
            case [brew.path, "--caskroom"]: output = root.appendingPathComponent("Caskroom").path
            case [brew.path, "info", "--json=v2", "--installed"]:
                let done = commands.withLock { $0 }
                output = """
                {"formulae":[],"casks":[
                  {"token":"android-commandlinetools","installed":"\(done.contains("android-commandlinetools") ? "2" : "1")",
                   "artifacts":[{"binary":["sdkmanager"]},{"artifact":["cmdline-tools"],"target":"/opt/homebrew/share/android-commandlinetools/cmdline-tools/latest"}]},
                  {"token":"ngrok","installed":"\(done.contains("ngrok") ? "2" : "1")","artifacts":[{"binary":["ngrok"]},
                   {"generate_completions_from_executable":["ngrok"]},{"postflight_steps":[{"steps":[
                   {"type":"set_permissions","permissions":"0755","paths":[{"base":"staged_path","path":"ngrok"}]}]}]}]},
                  {"token":"other","installed":"1","artifacts":[{"binary":["other"]},{"artifact":["Other.app"],"target":"/Applications/Other.app"}]}
                ]}
                """
            case [brew.path, "outdated", "--cask", "--json=v2", "ngrok"],
                 [brew.path, "outdated", "--cask", "--json=v2", "android-commandlinetools"]:
                output = #"{"casks":[{"name":"\#(args.last ?? "")","current_version":"2"}]}"#
            case freshBrewCheck(brew.path), [brew.path, "outdated", "--json=v2"]:
                if args == freshBrewCheck(brew.path) { refreshes.withLock { $0 += 1 } }
                guard refreshes.withLock({ $0 }) > 0 else {
                    return processOutput(stdout: #"{"formulae":[],"casks":[]}"#)
                }
                output = #"{"formulae":[],"casks":[{"name":"android-commandlinetools","current_version":"2"},{"name":"ngrok","current_version":"2"},{"name":"other","current_version":"2"}]}"#
            default:
                #expect(Array(args.dropLast()) == ["/usr/bin/env", "HOMEBREW_NO_ASK=1", "HOMEBREW_NO_AUTO_UPDATE=1",
                                                    brew.path, "upgrade", "--cask", "--no-quit"])
                commands.withLock { $0.append(args.last ?? "") }
                output = ""
            }
            return ProcessOutput(exitCode: 0, stdout: Data(output.utf8), stderr: Data())
        }
        let engine = NativeEngine(configURL: config, stateDirectory: root, process: runner)
        let first = try await engine.execute(.run, apply: true, due: true)
        let report = try JSONDecoder().decode(RunReport.self, from: first.data)
        #expect(report.count(.updated) == 2)
        #expect(report.count(.unsupported) == 1)
        #expect(RunOutcome(report: report, exitCode: first.exitCode).scheduledReviewCount == 0)
        _ = try await engine.execute(.run, apply: true, due: true)
        #expect(commands.withLock { $0 } == ["android-commandlinetools", "ngrok"])
        #expect(refreshes.withLock { $0 } == 1)
    }
}

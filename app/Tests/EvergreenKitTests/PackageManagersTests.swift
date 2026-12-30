import Foundation
import os
import Testing
@testable import EvergreenKit

struct PackageManagersTests {
    private func output(_ text: String, exitCode: Int32 = 0) -> ProcessOutput {
        ProcessOutput(exitCode: exitCode, stdout: Data(text.utf8), stderr: Data())
    }

    private func package(_ manager: PackageManagerID, _ name: String) throws -> ManagedPackage {
        try #require(ManagedPackage(manager: manager, name: name))
    }

    @Test func listingDistinguishesEmptyFromUnavailableWithoutDiagnostics() throws {
        let runner = UpdaterProcess { args, _ in
            switch args.first {
            case "/npm": return self.output(#"{"dependencies":{"pencil":{"version":"1.0"}}}"#)
            case "/pnpm": return self.output("[]")
            default: throw EngineFailure("Sensitive tool output")
            }
        }
        let managers = [PackageManagerID.npm, .pnpm, .uv, .pipx].map {
            PackageManagers.make($0, executable: "/" + $0.rawValue, process: runner)
        }
        let listing = PackageManagers.listing(managers)
        #expect(listing.unavailable == [.uv, .pipx])
        #expect(listing.packages.keys.map(\.id) == ["npm:pencil"])
        #expect(PackageManagers.listing([managers[1]]).unavailable.isEmpty)
        #expect(PackageManagers.listing([]).packages.isEmpty)
    }

    /// A temporary folder holding empty executables, so `UpdaterProcess.executable(named:)` finds them.
    private func toolFolder(_ names: [String]) throws -> URL {
        let root = temporaryURL()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        for name in names {
            let tool = root.appendingPathComponent(name)
            try Data().write(to: tool)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        }
        try Data("{}".utf8).write(to: root.appendingPathComponent("config.json"))
        return root
    }

    @Test func namesThatLookLikeOptionsOrPathsAreRejected() {
        for manager in PackageManagerID.allCases where manager != .homebrew {
            #expect(ManagedPackage(manager: manager, name: "--force") == nil)
            #expect(ManagedPackage(manager: manager, name: "-g") == nil)
            #expect(ManagedPackage(manager: manager, name: "") == nil)
        }
        #expect(ManagedPackage(manager: .homebrew, name: "wget") == nil)
        #expect(ManagedPackage(manager: .npm, name: "@openai/codex")?.id == "npm:@openai/codex")
        #expect(ManagedPackage(manager: .go, name: "golang.org/x/tools/gopls") != nil)
        #expect(ManagedPackage(manager: .go, name: "example.com/../escape") == nil)
        #expect(ManagedPackage(manager: .composer, name: "laravel/installer") != nil)
        #expect(ManagedPackage.isValidVersion("1.2.3-beta.1"))
        #expect(ManagedPackage.isValidVersion("v0.15.0"))
        #expect(!ManagedPackage.isValidVersion("^1.0"))
        #expect(!ManagedPackage.isValidVersion("--registry=evil"))
    }

    @Test func homebrewIDsStayCompatibleWithSavedHistory() throws {
        let formula = try #require(ManagedPackage(name: "wget", kind: .formula))
        let cask = try #require(ManagedPackage(name: "vendor/tap/tool", kind: .cask))
        #expect(formula.id == "brew:formula:wget")
        #expect(cask.offerID == "brew:cask:tool")
        #expect(formula.kindTitle == "Formula")
        #expect(try package(.pnpm, "typescript").kindTitle == "pnpm")
    }

    @Test func npmSkipsLinkedCheckoutsAndPackagesWithoutVersions() async throws {
        let root = temporaryURL()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let checkout = root.appendingPathComponent("checkout")
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: false)
        let linked = root.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: checkout)
        let process = UpdaterProcess { arguments, _ in
            switch arguments {
            case ["/npm", "ls", "--global", "--depth=0", "--json", "--long"]:
                return self.output("""
                {"dependencies": {
                  "@openai/codex": {"version": "0.174.0", "path": "/lib/node_modules/@openai/codex"},
                  "vercel": {"version": "53.1.1"},
                  "linked-tool": {"version": "1.0.0", "path": "\(linked.path)"},
                  "mcpx-desktop": {},
                  "--evil": {"version": "1.0.0"}
                }}
                """, exitCode: 1)
            case ["/npm", "outdated", "--global", "--json"]:
                return self.output("""
                {"vercel": {"current": "53.1.1", "wanted": "68.6.0", "latest": "68.6.0"},
                 "linked-tool": {"wanted": "2.0.0", "latest": "2.0.0"},
                 "@openai/codex": {"current": "0.174.0", "latest": "0.174.0"}}
                """, exitCode: 1)
            default:
                throw EngineFailure("Unexpected command \(arguments)")
            }
        }
        let npm = NPMPackages(executable: "/npm", process: process)
        let installed = try npm.installed()
        #expect(Set(installed.keys.map(\.name)) == ["@openai/codex", "vercel"])
        let offers = try await npm.outdated()
        #expect(offers.mapValues(\.version) == ["npm:vercel": "68.6.0"])
    }

    @Test func pnpmIgnoresLinkedPackages() async throws {
        let process = UpdaterProcess { arguments, _ in
            switch arguments {
            case ["/pnpm", "list", "--global", "--json"]:
                return self.output("""
                [{"path": "/pnpm/global/5", "dependencies": {
                  "is-number": {"from": "is-number", "version": "6.0.0"},
                  "local-tool": {"from": "local-tool", "version": "link:../local-tool"}
                }}]
                """)
            case ["/pnpm", "outdated", "--global", "--format", "json"]:
                return self.output(#"{"is-number": {"current": "6.0.0", "latest": "7.0.0", "wanted": "6.0.0"}}"#, exitCode: 1)
            default:
                throw EngineFailure("Unexpected command \(arguments)")
            }
        }
        let pnpm = PNPMPackages(executable: "/pnpm", process: process)
        #expect(try pnpm.installed().keys.map(\.name) == ["is-number"])
        #expect(try await pnpm.outdated()["pnpm:is-number"]?.version == "7.0.0")
    }

    @Test func yarnReadsTheTableLineAmongOtherJSONLines() throws {
        let offers = try YarnPackages.offers(fromJSONLines: """
        {"type":"warning","data":"package.json: No license field"}
        not json at all
        {"type":"table","data":{"head":["Package","Current","Wanted","Latest","Package Type","URL"],"body":[["is-number","6.0.0","6.0.0","7.0.0","dependencies","https://example.com"],["same","1.0.0","1.0.0","1.0.0","dependencies",""]]}}
        """)
        #expect(offers.mapValues(\.version) == ["yarn:is-number": "7.0.0"])
    }

    @Test(arguments: [PackageManagerID.npm, .pnpm])
    func validatesEveryOutdatedRow(_ id: PackageManagerID) async throws {
        func manager(_ text: String, code: Int32) -> any PackageManager {
            PackageManagers.make(id, executable: "/fixture", process: UpdaterProcess { args, _ in
                if args.contains("ls") { return self.output(#"{"dependencies":{"canvas":{"version":"1"}}}"#) }
                return self.output(text, exitCode: code)
            })
        }
        for invalid in ["", "[]", #"{"canvas":null}"#, #"{"canvas":{"latest":"2"}}"#,
                        #"{"canvas":{"current":1,"latest":"2"}}"#, #"{"canvas":{"wanted":"2","latest":"2"}}"#,
                        #"{"canvas":{"current":"1","latest":" "}}"#, #"{"canvas":{"current":"1","latest":{}}}"#,
                        #"{"valid":{"current":"1","latest":"2"},"canvas":{"current":"1"}}"#] {
            for code: Int32 in [0, 1] {
                await #expect(throws: EngineFailure.self) { try await manager(invalid, code: code).outdated() }
            }
        }
        #expect(try await manager("{}", code: 0).outdated().isEmpty)
        let valid = #"{"same":{"current":"2","latest":"2"},"@test/canvas":{"current":"1","latest":"2"}}"#
        let offers = try await manager(valid, code: 1).outdated()
        #expect(offers.mapValues(\.version) == [id.rawValue + ":@test/canvas": "2"])
    }

    @Test func yarnRequiresTrustworthyOutputEvenIfThereIsATable() throws {
        let table = #"{"type":"table","data":{"head":["Package","Current","Latest"],"body":[["canvas","1","2"]]}}"#
        let error = #"{"type":"error","data":"network failure"}"#
        for code: Int32 in [0, 1] {
            for text in [error, "not json", table + "\n" + error, #"{"type":"table","data":{}}"#,
                         table.replacingOccurrences(of: #""1","2""#, with: #""1""#)] {
                #expect(throws: EngineFailure.self) { try YarnPackages.offers(fromJSONLines: text, exitCode: code) }
            }
            #expect(throws: EngineFailure.self) { try YarnPackages.offers(fromJSONLines: table, stderr: error, exitCode: code) }
            #expect(try YarnPackages.offers(fromJSONLines: table, exitCode: code)["yarn:canvas"]?.version == "2")
        }
        #expect(throws: EngineFailure.self) { try YarnPackages.offers(fromJSONLines: "", exitCode: 1) }
        #expect(try YarnPackages.offers(fromJSONLines: "").isEmpty)
        #expect(try YarnPackages.offers(fromJSONLines: #"{"type":"info","data":"All up to date."}"#).isEmpty)
    }

    @Test func bunReadsItsTreeAndBothTableStyles() {
        let installed = BunPackages.installed(fromTree: """
        /Users/me/.bun/install/global node_modules (2 installed)
        ├── @sindresorhus/is@5.0.0
        └── is-number@7.0.0
        """)
        #expect(installed.values.map(\.version).sorted() == ["5.0.0", "7.0.0"])
        #expect(installed.keys.contains { $0.name == "@sindresorhus/is" })

        let ascii = BunPackages.offers(fromTable: """
        bun outdated v1.4.4 (38afee6c8)
        |---------------------------------------|
        | Package   | Current | Update | Latest |
        |-----------|---------|--------|--------|
        | is-number | 6.0.0   | 6.0.0  | 7.0.0  |
        |---------------------------------------|
        """)
        #expect(ascii.mapValues(\.version) == ["bun:is-number": "7.0.0"])
        let boxed = BunPackages.offers(fromTable: """
        ┌──────────────────┬─────────┬────────┬────────┐
        │ Package          │ Current │ Update │ Latest │
        ├──────────────────┼─────────┼────────┼────────┤
        │ @sindresorhus/is │ 5.0.0   │ 5.0.0  │ 8.1.0  │
        └──────────────────┴─────────┴────────┴────────┘
        """)
        #expect(boxed.mapValues(\.version) == ["bun:@sindresorhus/is": "8.1.0"])
    }

    @Test func uvLeavesToolsWithUpperBoundsToThePerson() {
        let installed = UVTools.installed(fromList: """
        cowsay v5.0 [required: ==5.0]
        - cowsay
        kimi-cli v1.17.0
        - kimi
        ruff v0.5.0 [required: >=0.4]
        - ruff
        """)
        let byName = Dictionary(uniqueKeysWithValues: installed.values.map { ($0.package.name, $0) })
        #expect(byName.count == 3)
        #expect(byName["cowsay"]?.canUpgrade == false)
        #expect(byName["cowsay"]?.note == "Installed with the requirement ==5.0. Update it in Terminal.")
        #expect(byName["kimi-cli"]?.canUpgrade == true)
        #expect(byName["ruff"]?.canUpgrade == true)
    }

    @Test func pipListMatchesNormalizedNames() throws {
        let text = #"[{"name": "Kimi_CLI", "version": "1.17.0", "latest_version": "1.20.0"}, {"name": "httpx", "version": "0.1", "latest_version": "0.2"}]"#
        #expect(pipOffer(text, for: try package(.uv, "kimi-cli"))?.version == "1.20.0")
        #expect(pipOffer(text, for: try package(.uv, "cowsay")) == nil)
    }

    @Test func pipxKeepsPinsAndLeavesURLInstallsAlone() throws {
        let installed = try PipxApps.installed(fromJSON: """
        {"pipx_spec_version": "0.1", "venvs": {
          "black": {"metadata": {"main_package": {"package": "black", "package_or_url": "black", "package_version": "24.1.0"}}},
          "tool": {"metadata": {"main_package": {"package": "tool", "package_or_url": "git+https://example.com/tool.git", "package_version": "0.3.0"}}},
          "held": {"metadata": {"main_package": {"package": "held", "package_or_url": "held", "package_version": "2.0", "pinned": true}}}
        }}
        """)
        let byName = Dictionary(uniqueKeysWithValues: installed.values.map { ($0.package.name, $0) })
        #expect(byName["black"]?.canUpgrade == true)
        #expect(byName["tool"]?.canUpgrade == false)
        #expect(byName["held"]?.pinned == true)
    }

    @Test func cargoOnlyUpdatesRegistryCratesToStableReleases() async throws {
        let installed = CargoCrates.installed(fromList: """
        ripgrep v14.1.0:
            rg
        local-tool v0.1.0 (/Users/me/src/local-tool):
            local-tool
        """)
        let byName = Dictionary(uniqueKeysWithValues: installed.values.map { ($0.package.name, $0) })
        #expect(byName["ripgrep"]?.canUpgrade == true)
        #expect(byName["local-tool"]?.canUpgrade == false)

        let index = """
        {"name":"ripgrep","vers":"14.1.0","yanked":false}
        {"name":"ripgrep","vers":"14.1.1","yanked":false}
        {"name":"ripgrep","vers":"15.0.0-beta.1","yanked":false}
        {"name":"ripgrep","vers":"14.2.0","yanked":true}
        """
        #expect(CargoCrates.newestStableVersion(inIndex: index) == "14.1.1")

        let process = UpdaterProcess { arguments, _ in
            guard arguments == ["/cargo", "install", "--list"] else { throw EngineFailure("Unexpected command \(arguments)") }
            return self.output("ripgrep v14.1.0:\n    rg\n")
        }
        let cargo = CargoCrates(executable: "/cargo", process: process, latestVersion: { _ in "14.1.1" })
        #expect(try await cargo.outdated().mapValues(\.version) == ["cargo:ripgrep": "14.1.1"])
    }

    @Test func goReadsProgramsFromBuildInformation() {
        let programs = GoPrograms.programs(fromVersionOutput: """
        /Users/me/go/bin/gopls: go1.22.0
        \tpath\tgolang.org/x/tools/gopls
        \tmod\tgolang.org/x/tools/gopls\tv0.15.0\th1:abc=
        \tdep\tgolang.org/x/mod\tv0.15.0\th1:def=
        \tbuild\t-compiler=gc
        /Users/me/go/bin/mytool: go1.22.0
        \tpath\texample.com/mytool
        \tmod\texample.com/mytool\t(devel)\t
        """)
        #expect(programs.map(\.installed.package.name) == ["golang.org/x/tools/gopls", "example.com/mytool"])
        #expect(programs.first?.module == "golang.org/x/tools/gopls")
        #expect(programs.first?.installed.version == "v0.15.0")
        #expect(programs.last?.installed.canUpgrade == false)
        #expect(ReleaseRepository.compare("v0.16.0", installed: "v0.15.0") == .orderedDescending)
    }

    @Test func composerOffersMajorReleasesOutsideTheConstraintWithoutInstalling() async throws {
        let process = UpdaterProcess { arguments, _ in
            guard arguments == ["/usr/bin/env", "COMPOSER_NO_INTERACTION=1", "/composer", "global", "outdated", "--direct", "--format=json"]
            else { throw EngineFailure("Unexpected command \(arguments)") }
            return self.output("""
            {"installed": [
              {"name": "laravel/installer", "version": "v5.0.0", "latest": "v5.1.0", "latest-status": "semver-safe-update"},
              {"name": "friendsofphp/php-cs-fixer", "version": "v2.19.0", "latest": "v3.0.0", "latest-status": "update-possible"}
            ]}
            """)
        }
        let offers = try await ComposerPackages(executable: "/composer", process: process).outdated()
        #expect(offers["composer:laravel/installer"]?.installable == true)
        #expect(offers["composer:friendsofphp/php-cs-fixer"]?.installable == false)
    }

    @Test func managersThatResolveVersionsThemselvesOnlyNeedToReachTheOffer() throws {
        let tool = try package(.uv, "ruff")
        let newer = InstalledPackage(package: tool, versions: ["0.6.1"], pinned: false, canUpgrade: true)
        let older = InstalledPackage(package: tool, versions: ["0.5.9"], pinned: false, canUpgrade: true)
        let uv = UVTools(executable: "/uv", process: UpdaterProcess())
        #expect(uv.verifies(newer, reached: "0.6.0"))
        #expect(!uv.verifies(older, reached: "0.6.0"))
        let npm = NPMPackages(executable: "/npm", process: UpdaterProcess())
        #expect(!npm.verifies(InstalledPackage(package: try package(.npm, "x"), versions: ["2.1.0"], pinned: false, canUpgrade: true),
                              reached: "2.0.0"))
    }

    @Test(arguments: [true, false])
    func npmUpdateInstallsTheOfferedVersionAndRecordsHistory(installsOffer: Bool) async throws {
        let root = try toolFolder(["npm"])
        defer { try? FileManager.default.removeItem(at: root) }
        let npm = root.appendingPathComponent("npm").path
        let state = root.appendingPathComponent("state", isDirectory: true)
        let version = OSAllocatedUnfairLock(initialState: "53.1.1")
        let commands = OSAllocatedUnfairLock(initialState: [[String]]())
        let runner = UpdaterProcess(searchPath: root.path) { arguments, _ in
            switch arguments {
            case [npm, "ls", "--global", "--depth=0", "--json", "--long"]:
                return self.output(#"{"dependencies": {"vercel": {"version": "\#(version.withLock { $0 })"}}}"#)
            case [npm, "outdated", "--global", "--json"]:
                let current = version.withLock { $0 }
                return current == "68.6.0" ? self.output("{}")
                    : self.output(#"{"vercel": {"current": "\#(current)", "latest": "68.6.0"}}"#, exitCode: 1)
            default:
                commands.withLock { $0.append(arguments) }
                if installsOffer { version.withLock { $0 = "68.6.0" } }
                return self.output("")
            }
        }
        let item = UpdateItem(name: "vercel", bundleID: nil, path: nil, package: try package(.npm, "vercel"),
                              packageCanUpgrade: true, installedVersion: "53.1.1", isRunning: false, isMacAppStoreApp: false,
                              repository: nil, status: .available, action: .install, offeredVersion: "68.6.0")
        let catalog = try UpdateCatalog(configURL: root.appendingPathComponent("config.json"), stateDirectory: state, process: runner)
        if installsOffer {
            let result = try await catalog.install(item)
            #expect(result.status == .current)
            #expect(result.installedVersion == "68.6.0")
        } else {
            let failure = await #expect(throws: EngineFailure.self) { try await catalog.install(item) }
            #expect(failure?.problem == .verify)
        }
        #expect(commands.withLock { $0 } == [[npm, "install", "--global", "vercel@68.6.0"]])
        let report = try JSONDecoder().decode(RunReport.self, from: NativeState(directory: state).status())
        #expect(report.results.first?.bundleID == "npm:vercel")
        #expect(report.results.first?.backend == "npm")
        #expect(report.results.first?.status == (installsOffer ? .updated : .failed))
    }

    @Test func installRefusesAnOfferThatChangedSinceTheCheck() async throws {
        let root = try toolFolder(["pnpm"])
        defer { try? FileManager.default.removeItem(at: root) }
        let pnpm = root.appendingPathComponent("pnpm").path
        let runner = UpdaterProcess(searchPath: root.path) { arguments, _ in
            switch arguments {
            case [pnpm, "list", "--global", "--json"]:
                return self.output(#"[{"dependencies": {"is-number": {"version": "6.0.0"}}}]"#)
            case [pnpm, "outdated", "--global", "--format", "json"]:
                return self.output(#"{"is-number": {"current": "6.0.0", "latest": "7.1.0"}}"#, exitCode: 1)
            default:
                throw EngineFailure("Nothing else should run: \(arguments)")
            }
        }
        let item = UpdateItem(name: "is-number", bundleID: nil, path: nil, package: try package(.pnpm, "is-number"),
                              packageCanUpgrade: true, installedVersion: "6.0.0", isRunning: false, isMacAppStoreApp: false,
                              repository: nil, status: .available, action: .install, offeredVersion: "7.0.0")
        let catalog = try UpdateCatalog(configURL: root.appendingPathComponent("config.json"),
                                        stateDirectory: root.appendingPathComponent("state"), process: runner)
        await #expect(throws: EngineFailure.self) { try await catalog.install(item) }
    }

    @Test func scheduledRunUpdatesEveryManagerAndReportsOneThatFails() async throws {
        let root = try toolFolder(["brew", "npm", "pipx"])
        defer { try? FileManager.default.removeItem(at: root) }
        let brew = root.appendingPathComponent("brew").path
        let npm = root.appendingPathComponent("npm").path
        let pipx = root.appendingPathComponent("pipx").path
        let config = root.appendingPathComponent("config.json")
        try Data(#"{"automatic_runs":true,"hour":8,"timezone":"UTC","schedule_scope":"packages"}"#.utf8).write(to: config)
        let formula = OSAllocatedUnfairLock(initialState: "1.0")
        let global = OSAllocatedUnfairLock(initialState: "1.0.0")
        let runner = UpdaterProcess(searchPath: root.path) { arguments, _ in
            switch arguments {
            case [brew, "--caskroom"]:
                return self.output(root.appendingPathComponent("Caskroom").path)
            case [brew, "info", "--json=v2", "--installed"]:
                return self.output(#"{"formulae":[{"name":"example","installed":[{"version":"\#(formula.withLock { $0 })"}]}],"casks":[]}"#)
            case freshBrewCheck(brew), [brew, "outdated", "--json=v2"]:
                return self.output(#"{"formulae":[{"name":"example","current_version":"2.0"}],"casks":[]}"#)
            case ["/usr/bin/env", "HOMEBREW_NO_ASK=1", "HOMEBREW_NO_AUTO_UPDATE=1", brew, "upgrade", "--formula", "example"]:
                formula.withLock { $0 = "2.0" }
                return self.output("")
            case [npm, "ls", "--global", "--depth=0", "--json", "--long"]:
                return self.output(#"{"dependencies": {"cowsay": {"version": "\#(global.withLock { $0 })"}}}"#)
            case [npm, "outdated", "--global", "--json"]:
                return self.output(#"{"cowsay": {"current": "1.0.0", "latest": "1.6.0"}}"#, exitCode: 1)
            case [npm, "install", "--global", "cowsay@1.6.0"]:
                global.withLock { $0 = "1.6.0" }
                return self.output("")
            case [pipx, "list", "--json"]:
                return self.output("pipx is broken", exitCode: 1)
            default:
                throw EngineFailure("Unexpected command \(arguments)")
            }
        }
        let engine = NativeEngine(configURL: config, stateDirectory: root.appendingPathComponent("state"), process: runner,
                                  platform: FakePlatform([]))
        let run = try await engine.execute(.run, apply: true, due: true, requireAutomaticRuns: true,
                                           now: { date("2026-11-26T08:05:00Z") })
        let results = try JSONDecoder().decode(RunReport.self, from: run.data).results
        #expect(results.contains { $0.bundleID == "brew:formula:example" && $0.status == .updated })
        #expect(results.contains { $0.bundleID == "npm:cowsay" && $0.status == .updated && $0.after == "1.6.0" })
        #expect(results.contains { $0.bundleID == "pipx" && $0.status == .failed })
        #expect(run.exitCode == 2)
    }

    @Test func loginShellPathIsReadBetweenMarkersAndMergedOnce() {
        let output = "Welcome back!\n__EVERGREEN_PATH__/Users/me/.nvm/versions/node/v24/bin:/usr/bin:relative__EVERGREEN_PATH__bye"
        #expect(UpdaterProcess.pathComponents(between: "__EVERGREEN_PATH__", in: output)
                == ["/Users/me/.nvm/versions/node/v24/bin", "/usr/bin"])
        #expect(UpdaterProcess.pathComponents(between: "__EVERGREEN_PATH__", in: "no markers") == [])
        let merged = UpdaterProcess.searchPath(shell: ["/Users/me/.bun/bin", "/usr/bin"], inherited: ["/usr/bin", "/bin"],
                                               standard: ["/opt/homebrew/bin", "/bin"])
        #expect(merged == "/Users/me/.bun/bin:/usr/bin:/bin:/opt/homebrew/bin")
    }

    @Test func onlyAvailableManagersAreListed() throws {
        let root = try toolFolder(["npm", "bun", "cargo"])
        defer { try? FileManager.default.removeItem(at: root) }
        let process = UpdaterProcess(searchPath: root.path) { _, _ in ProcessOutput(exitCode: 1, stdout: Data(), stderr: Data()) }
        #expect(PackageManagers.available(process: process).map(\.id) == [.npm, .bun, .cargo])
    }
}

extension PackageManagersTests {
    @Test func runnersDoNotCreateASecondGlobalInventory() throws {
        let root = try toolFolder(["bunx", "npx", "npmx", "uvx", "pnpx", "pip", "pip3"])
        defer { try? FileManager.default.removeItem(at: root) }
        let process = UpdaterProcess(searchPath: root.path)
        #expect(PackageManagers.available(process: process).map(\.id) == [.pip])
        #expect(PackageManagerID.pip.executable(in: process) == root.appendingPathComponent("pip3").path)
        try FileManager.default.removeItem(at: root.appendingPathComponent("pip3"))
        #expect(PackageManagerID.pip.executable(in: process) == root.appendingPathComponent("pip").path)
    }

    @Test func globalChecksIgnoreTheCurrentWorkingDirectory() throws {
        let process = UpdaterProcess().forGlobalTools()
        #expect(try process.checked(["/bin/pwd"], 5) == "/\n")
    }

    @Test func scheduledGlobalToolsUseScopedCommandsAndVerifyTheResult() async throws {
        let tools = ["npm", "pip3", "gem", "luarocks", "volta", "mise", "dotnet", "gh", "port"]
        let root = try toolFolder(tools)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let applied = OSAllocatedUnfairLock(initialState: [String]())
        let runner = UpdaterProcess(searchPath: root.path) { args, _ in
            guard let index = args.firstIndex(where: { $0.hasPrefix(root.path + "/") }) else {
                throw EngineFailure("Unexpected executable")
            }
            let tool = URL(fileURLWithPath: args[index]).lastPathComponent
            let version = applied.withLock { $0.contains(tool) } ? "2.0.0" : "1.0.0"
            let command = Array(args[index...])
            let program = args[index]
            switch command {
            case [program, "ls", "--global", "--depth=0", "--json", "--long"] where tool == "npm":
                return self.output("{}")
            case [program, "--disable-pip-version-check", "--no-input", "--no-cache-dir", "inspect", "--user"] where tool == "pip3":
                return self.output(#"""
                {"installed":[
                  {"metadata":{"name":"Example_Tool","version":"\#(version)"},"installer":"pip","requested":true},
                  {"metadata":{"name":"dependency","version":"1"},"installer":"pip","requested":false},
                  {"metadata":{"name":"managed","version":"1"},"installer":"other","requested":true},
                  {"metadata":{"name":"git","version":"1"},"installer":"pip","requested":true,"direct_url":{"url":"file:///x"}}
                ]}
                """#)
            case [program, "--disable-pip-version-check", "--no-input", "--no-cache-dir", "list", "--user",
                  "--outdated", "--exclude-editable", "--format=json", "--exclude=dependency", "--exclude=managed", "--exclude=git"] where tool == "pip3":
                return self.output(#"[{"name":"Example.Tool","version":"1.0.0","latest_version":"2.0.0"}]"#)
            case [program, "--disable-pip-version-check", "--no-input", "--no-cache-dir", "config", "list"] where tool == "pip3":
                return self.output("global.index-url='https://example.invalid/simple'")
            case [program, "env"] where tool == "gem":
                return self.output("RubyGems Environment:\n  - USER INSTALLATION DIRECTORY: \(home)/.gem/ruby/4.0.0\n")
            case [program, "list", "--local"] where tool == "gem":
                #expect(args[1] == "GEM_HOME=\(home)/.gem/ruby/4.0.0")
                #expect(args[2] == "GEM_PATH=\(home)/.gem/ruby/4.0.0")
                return self.output("rake (\(version) arm64-darwin, 0.9.0)\nbundled (default: 0.1.0)\n")
            case [program, "outdated"] where tool == "gem":
                return self.output("rake (1.0.0 < 2.0.0)\nbundled (0.1.0 < 1.0.0)")
            case [program, "--tree", home + "/.luarocks", "list", "--porcelain"] where tool == "luarocks":
                return self.output("luatool\t\(version)\tinstalled\t/user\t\nprivate\t3.0-1\tinstalled\t/user\tvendor\n")
            case [program, "--tree", home + "/.luarocks", "list", "--outdated", "--porcelain"] where tool == "luarocks":
                return self.output("luatool\t1.0.0\t2.0.0\t/repo\n")
            case [program, "list", "--default", "--format", "plain", "all"] where tool == "volta":
                return self.output("""
                runtime node@22.0.0 (default)
                package @vendor/tool@\(version) / tool / node@22.0.0 npm@built-in (default)
                package local@project / local / node@project npm@project (current @ /repo)
                """)
            case [program, "view", "@vendor/tool@latest", "version", "--json", "--global", "--prefer-online"] where tool == "npm":
                return self.output(#""2.0.0""#)
            case [program, "ls", "--global", "--json"] where tool == "mise":
                return self.output(#"""
                {"node":[{"active":true,"installed":true,"version":"\#(version)","requested_version":"latest","source":{"path":"\#(home)/.config/mise/config.toml"}}],
                 "locked":[{"active":true,"installed":true,"version":"1.0","requested_version":"1.0","source":{"path":"\#(home)/.config/mise/config.toml"}}],
                 "other":[{"active":true,"installed":true,"version":"1.0","requested_version":"latest","source":{"path":"/etc/mise/config.toml"}}],
                 "linked":[{"active":true,"installed":true,"version":"1.0","requested_version":"latest","symlinked_to":"/tmp/linked","source":{"path":"\#(home)/.config/mise/config.toml"}}]}
                """#)
            case [program, "outdated", "--global", "--json"] where tool == "mise":
                return self.output(#"{"node":{"current":"1.0.0","latest":"2.0.0"},"locked":{"current":"1.0","latest":"2.0"}}"#)
            case [program, "--list-sdks"] where tool == "dotnet":
                #expect(args.contains("DOTNET_GENERATE_ASPNET_CERTIFICATE=0"))
                #expect(args.contains("DOTNET_ADD_GLOBAL_TOOLS_TO_PATH=0"))
                return self.output("9.0.100 [/usr/local/share/dotnet/sdk]")
            case [program, "tool", "list", "--global"] where tool == "dotnet":
                return self.output("Package Id   Version   Commands\n---------------------------\nTool.Name    \(version)    tool\n")
            case [program, "nuget", "list", "source", "--format", "Short"] where tool == "dotnet":
                return self.output("E https://example.invalid/v3/index.json")
            case [program, "package", "search", "tool.name", "--format", "json"] where tool == "dotnet":
                return self.output(#"{"searchResult":[{"packages":[{"id":"Tool.Name.Other","latestVersion":"9.0"},{"id":"Tool.Name","latestVersion":"2.0.0"}]}]}"#)
            case [program, "extension", "list"] where tool == "gh":
                return self.output("gh ext\towner/gh-ext\t\(version)\ngh local\t\tlocal\n")
            case [program, "extension", "upgrade", "owner/gh-ext", "--dry-run"] where tool == "gh":
                return self.output("[ext]: would have upgraded from 1.0.0 to 2.0.0\n")
            case [program, "-q", "installed", "active"] where tool == "port":
                return self.output("  example @1.0_0+universal (active)\n")
            case [program, "-q", "outdated"] where tool == "port":
                return self.output("example                       1.0_0 < 2.0_0          \n")
            default:
                let mutations = [
                    "pip3": ["--disable-pip-version-check", "--no-input", "--no-cache-dir", "install", "--user", "--upgrade", "example-tool==2.0.0"],
                    "gem": ["install", "--user-install", "--no-document", "--remote", "rake", "--version", "2.0.0"],
                    "luarocks": ["--tree", home + "/.luarocks", "install", "luatool", "2.0.0"],
                    "volta": ["install", "@vendor/tool@2.0.0"],
                    "mise": ["upgrade", "--global", "--no-prune", "node"],
                    "dotnet": ["tool", "update", "--global", "tool.name", "--version", "2.0.0"],
                    "gh": ["extension", "upgrade", "owner/gh-ext"]
                ]
                guard mutations[tool] == Array(command.dropFirst()) else {
                    Issue.record("Unexpected command \(args)")
                    throw EngineFailure("Unexpected command")
                }
                applied.withLock { $0.append(tool) }
                return self.output("")
            }
        }
        let managers = PackageManagers.available(process: runner)
        let packages = PackageManagers.installed(managers)
        let eligible = Set(["pip:example-tool", "gem:rake", "luarocks:luatool", "volta:@vendor/tool",
                            "mise:node", "dotnet:tool.name", "gh:owner/gh-ext"])
        #expect(Set(packages.keys.map(\.id)) == eligible.union(["port:example", "mise:locked"]))
        let catalog = try UpdateCatalog(configURL: root.appendingPathComponent("config.json"),
                                        stateDirectory: root.appendingPathComponent("state"), process: runner)
        let preview = try await catalog.scheduledPackages(apply: false, only: [])
        #expect(Set(preview.filter { $0.status == .planned }.map(\.bundleID)) == eligible)
        #expect(applied.withLock { $0 }.isEmpty)
        let results = try await catalog.scheduledPackages(apply: true, only: [])
        #expect(Set(results.filter { $0.status == .updated && $0.after == "2.0.0" }.map(\.bundleID)) == eligible)
        #expect(results.contains { $0.bundleID == "port:example" && $0.status == .unsupported })
        #expect(results.contains { $0.bundleID == "mise:locked" && $0.status == .excluded })
        #expect(applied.withLock { $0 } == ["pip3", "gem", "luarocks", "volta", "mise", "dotnet", "gh"])
    }

    @Test(arguments: [":env:.requirement", "install.editable", "global.break-system-packages", "install.target", ":env:.group"])
    func pipRefusesInstallScopeOverrides(key: String) throws {
        let tool = try package(.pip, "example")
        let process = UpdaterProcess { args, _ in
            #expect(args.suffix(2) == ["config", "list"])
            return self.output("\(key)='value'")
        }
        let pip = PipUserPackages(executable: "/pip", process: process)
        #expect(throws: EngineFailure.self) { try pip.upgrade(tool, to: "1.0") }
    }

    @Test func anUnconfiguredCLIIsEmptyUnlessItHasExtensions() throws {
        let root = temporaryURL()
        defer { try? FileManager.default.removeItem(at: root) }
        let process = UpdaterProcess { args, _ in
            if args.last == "--list-sdks" { return self.output("") }
            #expect(args.suffix(2) == ["extension", "list"])
            return self.output("", exitCode: 4)
        }
        let gh = GitHubExtensions(executable: "/gh", process: process, extensionDirectory: root)
        #expect(try gh.installed().isEmpty)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("gh-example"), withIntermediateDirectories: true)
        #expect(throws: EngineFailure.self) { try gh.installed() }
        #expect(try DotnetTools(executable: "/dotnet", process: process).installed().isEmpty)
    }

    @Test func dotnetDoesNotSearchMixedFeeds() async throws {
        let process = UpdaterProcess { args, _ in
            #expect(args.suffix(5) == ["nuget", "list", "source", "--format", "Short"])
            return self.output("E https://example.invalid/v3/index.json\nE https://public.invalid/v3/index.json")
        }
        await #expect(throws: EngineFailure.self) { try await DotnetTools(executable: "/dotnet", process: process).outdated() }
    }

    @Test func sameVersionMacPortsRebuildsStayManual() async throws {
        let process = UpdaterProcess { args, _ in
            if args.last == "active" { return self.output("  example @1.0_0 (active)") }
            #expect(args.last == "outdated")
            return self.output("example    1.0_0 < 1.0_0 (platform darwin 24 != darwin 25)")
        }
        let manager = MacPorts(executable: "/port", process: process)
        let tool = try package(.macports, "example")
        #expect(try manager.installed()[tool]?.canUpgrade == false)
        #expect(try await manager.outdated()[tool.offerID]?.version == "1.0_0")
        #expect(throws: EngineFailure.self) { try manager.upgrade(tool, to: "1.0_0") }
    }

    @Test func listingTimeoutsReachCoverageEvenForOptionalGlobalDirectories() {
        let timeout = UpdaterProcess { _, _ in throw UpdaterTimeout(command: "fixture") }
        let managers = [PackageManagerID.yarn, .composer].map {
            PackageManagers.make($0, executable: "/fixture", process: timeout)
        }
        #expect(PackageManagers.listing(managers).unavailable == [.yarn, .composer])
    }

    @Test func legitimateEmptyPackageListsRemainEmpty() throws {
        let directory = temporaryURL()
        let absent = UpdaterProcess { args, _ in
            let message = args.contains("dir")
                ? "Usage Error: The 'yarn global' commands have been removed in 2.x"
                : "Composer could not find a composer.json file in /fixture"
            return ProcessOutput(exitCode: 1, stdout: Data(), stderr: Data(message.utf8))
        }
        let empty = UpdaterProcess { args, _ in
            if args.contains("/yarn") { return self.output(directory.path) }
            return self.output(#"{"installed":[],"venvs":{}}"#)
        }
        for id in [PackageManagerID.yarn, .composer] {
            #expect(try PackageManagers.make(id, executable: "/fixture", process: absent).installed().isEmpty)
        }
        for id in [PackageManagerID.yarn, .composer, .pipx] {
            #expect(try PackageManagers.make(id, executable: "/" + id.rawValue, process: empty).installed().isEmpty)
        }
    }

    @Test func commandErrorsAreNotEmptyGlobalFoldersOrDependencyTrees() {
        let failed = UpdaterProcess { _, _ in
            ProcessOutput(exitCode: 1, stdout: Data(), stderr: Data("Access denied".utf8))
        }
        for id in [PackageManagerID.yarn, .composer, .npm] {
            let manager = PackageManagers.make(id, executable: "/fixture", process: failed)
            #expect(throws: EngineFailure.self) { try manager.installed() }
        }
        for response in [#"{"error":{"code":"EACCES"}}"#, #"{"error":{"code":"EACCES"},"dependencies":{}}"#,
                         #"{"dependencies":"invalid"}"#] {
            let invalid = UpdaterProcess { _, _ in self.output(response) }
            for id in [PackageManagerID.npm, .pnpm] {
                let manager = PackageManagers.make(id, executable: "/fixture", process: invalid)
                #expect(throws: EngineFailure.self) { try manager.installed() }
            }
        }
    }

    @Test func outdatedErrorsNeverMarkPreviouslyListedToolsCurrent() async throws {
        for response in ["", #"{"error":{"code":"EACCES"}}"#] {
            let failed = UpdaterProcess { _, _ in self.output(response, exitCode: 1) }
            for id in [PackageManagerID.npm, .pnpm] {
                let manager = PackageManagers.make(id, executable: "/fixture", process: failed)
                await #expect(throws: EngineFailure.self) { try await manager.outdated() }
            }
        }

        let valid = UpdaterProcess { args, _ in
            let response = args.contains("ls")
                ? #"{"error":{"code":"ELSPROBLEMS"},"dependencies":{"error":{"version":"1"}}}"#
                : #"{"error":{"current":"1","latest":"2"}}"#
            return self.output(response, exitCode: 1)
        }
        let npm = NPMPackages(executable: "/fixture", process: valid)
        #expect(try npm.installed().keys.map(\.name) == ["error"])
        #expect(try await npm.outdated()["npm:error"]?.version == "2")
    }

    @Test func failedChecksDoNotBecomeCleanInventories() async throws {
        let partial = UpdaterProcess { _, _ in
            ProcessOutput(exitCode: 0, stdout: Data("{}".utf8), stderr: Data("WARN Could not check 1 tool for updates".utf8))
        }
        await #expect(throws: EngineFailure.self) { try await MiseTools(executable: "/mise", process: partial).outdated() }
        let runner = UpdaterProcess { args, _ in
            if args.contains("inspect") { return self.output(#"{"installed":[]}"#) }
            return ProcessOutput(exitCode: 0, stdout: Data("[]".utf8), stderr: Data("WARNING: Retrying".utf8))
        }
        await #expect(throws: EngineFailure.self) { try await PipUserPackages(executable: "/pip", process: runner).outdated() }
        let invalid = UpdaterProcess { _, _ in self.output("unknown table format") }
        for id in [PackageManagerID.pip, .gem, .luarocks, .volta, .mise, .dotnet, .gh, .macports, .yarn, .composer, .pipx] {
            let manager = PackageManagers.make(id, executable: "/tool", process: invalid)
            #expect(throws: EngineFailure.self) { try manager.installed() }
        }
    }
}

import Foundation
import Testing
@testable import EvergreenKit

func writeCompactTool(in room: URL, token: String = "tool", version: String = "1", tap: String = "homebrew/cask",
                      artifacts: [[String: Any]]? = nil) throws {
    let dir = room.appendingPathComponent(token)
    let metadata = dir.appendingPathComponent(".metadata")
    let files = metadata.appendingPathComponent("1/20261229123456.123/Casks")
    let stage = dir.appendingPathComponent("1")
    try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
    let tool = stage.appendingPathComponent(token)
    try Data("fixture".utf8).write(to: tool)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
    try Data("{}".utf8).write(to: files.appendingPathComponent(token + ".json"))
    try writeReceipt(in: metadata, artifacts: artifacts ?? [["binary": [token]]], tap: tap, version: version)
}

func writeCompactCanvas(in room: URL, bundle: URL) throws {
    let cask = room.appendingPathComponent("canvas")
    let meta = cask.appendingPathComponent(".metadata")
    let files = meta.appendingPathComponent("1/20261229123456.123/Casks")
    let stage = cask.appendingPathComponent("1")
    try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: stage.appendingPathComponent("Canvas.app"), withDestinationURL: bundle)
    try Data("{}".utf8).write(to: files.appendingPathComponent("canvas.json"))
    try writeReceipt(in: meta, artifacts: [["app": ["Canvas.app"]]])
    let config = ["default": ["appdir": "/Applications"], "env": ["appdir": "/Missing"],
                  "explicit": ["appdir": bundle.deletingLastPathComponent().path]]
    try JSONSerialization.data(withJSONObject: config).write(to: meta.appendingPathComponent("config.json"))
}

private func writeReceipt(in metadata: URL, artifacts: [[String: Any]], tap: String = "homebrew/cask",
                          version: String = "1") throws {
    let receipt: [String: Any] = [
        "source": ["version": version, "tap": tap, "path": "/fixture/api/internal/packages.arm64_tahoe.jws.json",
                   "tap_git_head": String(repeating: "a", count: 40)],
        "uninstall_flight_blocks": false, "loaded_from_api": true, "time": 1700000000,
        "uninstall_artifacts": artifacts,
    ]
    try JSONSerialization.data(withJSONObject: receipt).write(to: metadata.appendingPathComponent("INSTALL_RECEIPT.json"))
}

struct CompactCaskTests {
    enum Change: CaseIterable {
        case none, differentVersion, otherTap, app, unknown, partial, missing, malformed, alias, stale, escaped, share
        case orphanReceipt, contradictoryReceipt, equivalentDestination, ambiguousTarget
        case alongsideManual, impossibleTimestamp, duplicateAlias, siblingSymlink, missingRelease, malformedRelease, unrecordedApp, wrongSourcePath
        case invalidReceiptTime, flightBlock, malformedSource, shortRevision, unknownManifest, nullArtifacts, conflictingTool
    }

    @Test(arguments: Change.allCases)
    func revalidatesCompactReceipt(_ change: Change) throws {
        let root = temporaryURL()
        defer { try? FileManager.default.removeItem(at: root) }
        let room = root.appendingPathComponent("Caskroom")
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let brew = bin.appendingPathComponent("brew")
        try Data().write(to: brew)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: brew.path)
        let runner = UpdaterProcess(searchPath: bin.path) { args, _ in
            try #require(args == [brew.path, "--caskroom"])
            return processOutput(stdout: room.path)
        }
        try writeCompactTool(in: room)
        let registry = BackendRegistry(process: runner, config: try EngineConfiguration(url: nil))
        let manifest = room.appendingPathComponent("tool/.metadata/INSTALL_RECEIPT.json")
        switch change {
        case .orphanReceipt, .contradictoryReceipt, .equivalentDestination, .ambiguousTarget:
            let meta = room.appendingPathComponent("sample/.metadata")
            let files = meta.appendingPathComponent("1/date/Casks")
            try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
            if change == .orphanReceipt || change == .contradictoryReceipt {
                try writeReceipt(in: meta, artifacts: [["app": ["Sample.app"]]])
                if change == .contradictoryReceipt {
                    try Data(#"{"artifacts":[]}"#.utf8).write(to: files.appendingPathComponent("sample.json"))
                }
            } else {
                let row = change == .equivalentDestination
                    ? #"{"artifacts":[{"app":["./Sample.app"]}]}"#
                    : #"{"artifacts":[{"app":["Other.app",{"target":"Other.app"}],"target":"Sample.app"}]}"#
                try Data(row.utf8).write(to: files.appendingPathComponent("sample.json"))
            }
        case .alongsideManual:
            var artifacts: [[String: Any]] = [["binary": ["tool"]]]
            for (kind, file) in [("manpage","tool.1"), ("bash_completion","tool.bash"),
                                 ("zsh_completion","_tool"), ("fish_completion","tool.fish")] {
                try Data().write(to: room.appendingPathComponent("tool/1/" + file))
                artifacts.append([kind: [file]])
            }
            try writeCompactTool(in: room, artifacts: artifacts)
        case .impossibleTimestamp:
            let version = room.appendingPathComponent("tool/.metadata/1")
            let current = version.appendingPathComponent("20261229123456.123")
            try FileManager.default.moveItem(at: current, to: version.appendingPathComponent("20261329123456.123"))
            try FileManager.default.createDirectory(at: current.appendingPathComponent("Casks"), withIntermediateDirectories: true)
            try Data(#"{"artifacts":[{"app":["Sample.app"]}]}"#.utf8).write(to: current.appendingPathComponent("Casks/tool.json"))
        case .duplicateAlias:
            let files = room.appendingPathComponent("sibling/.metadata/1/date/Casks")
            try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
            try Data(#"{"old_tokens":["tool"],"artifacts":[{"app":["Other.app"]}]}"#.utf8)
                .write(to: files.appendingPathComponent("sibling.json"))
        case .siblingSymlink:
            try FileManager.default.createSymbolicLink(at: room.appendingPathComponent("broken"), withDestinationURL: root.appendingPathComponent("missing"))
        case .missingRelease, .malformedRelease:
            let files = room.appendingPathComponent("tool/.metadata/2/20261230123456.123/Casks")
            try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
            if change == .malformedRelease { try Data("invalid".utf8).write(to: files.appendingPathComponent("tool.json")) }
        case .unrecordedApp:
            try FileManager.default.createSymbolicLink(at: room.appendingPathComponent("tool/1/Sample.app"),
                                                       withDestinationURL: root.appendingPathComponent("Sample.app"))
        case .wrongSourcePath, .invalidReceiptTime, .flightBlock, .malformedSource, .shortRevision:
            var tab = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
            var source = try #require(tab["source"] as? [String: String])
            switch change {
            case .wrongSourcePath: source["path"] = "/fixture/other.json"
            case .invalidReceiptTime: tab["time"] = true
            case .flightBlock: tab["uninstall_flight_blocks"] = true
            case .shortRevision: source["tap_git_head"] = "abcd"
            default: source["token"] = "other"
            }
            tab["source"] = source
            try JSONSerialization.data(withJSONObject: tab).write(to: manifest)
        case .unknownManifest, .nullArtifacts, .conflictingTool:
            let json = change == .unknownManifest ? #"{"garbage":1}"# :
                change == .nullArtifacts ? #"{"artifacts":null}"# : #"{"artifacts":[]}"#
            try Data(json.utf8).write(to: room.appendingPathComponent("tool/.metadata/1/20261229123456.123/Casks/tool.json"))
        case .none: break
        case .differentVersion: try writeCompactTool(in: room, version: "2")
        case .otherTap: try writeCompactTool(in: room, tap: "other/vendor")
        case .app: try writeCompactTool(in: room, artifacts: [["binary": ["tool"]], ["app": ["Sample.app"]]])
        case .unknown: try writeCompactTool(in: room, artifacts: [["binary": ["tool"]], ["other": []]])
        case .partial: try writeCompactTool(in: room, artifacts: [])
        case .missing: try FileManager.default.removeItem(at: manifest)
        case .malformed: try Data("{".utf8).write(to: manifest)
        case .alias: try FileManager.default.createSymbolicLink(atPath: room.appendingPathComponent("alias").path,
                                                                withDestinationPath: "tool")
        case .stale: try FileManager.default.removeItem(at: room.appendingPathComponent("tool/1/tool"))
        case .escaped: try writeCompactTool(in: room, artifacts: [["binary": ["../1/tool"]]])
        case .share:
            let share = root.appendingPathComponent("share/tool/data")
            try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: room.appendingPathComponent("tool/1/data"), withDestinationURL: share)
            let destination = try #require(canonicalPath(share.path))
            let tool = share.appendingPathComponent("tool")
            try Data().write(to: tool)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
            try writeCompactTool(in: room, artifacts: [["binary": [destination + "/tool"]], ["artifact": ["data", ["target": destination]]]])
        }
        if change == .none || change == .share || change == .alongsideManual {
            try registry.confirmCaskOwnership(of: "/Applications/Sample.app")
        } else {
            #expect(throws: BackendRegistry.ownershipUnavailable) {
                try registry.confirmCaskOwnership(of: "/Applications/Sample.app")
            }
        }
    }

    enum Registration: CaseIterable {
        case compact, full, nested, renamed, redirectedDirectory, historical, explicitEmpty, explicitEmptyConflict
        case wrongVersion, wrongTap, wrongAlias, wrongToken, wrongFile, wrongStage, missingStage, wrongOptions
        case badConfig, wrongSource, missingReceipt, unknownApp, conflictingRelease, extraRelease, extraFile, twoOwners
        case invalidOnlyPath, linkedTab, badTimestamp, tooLarge, escapedStage, straySource, noArtifacts, stagedWithoutTab
        case hiddenApp, escapedSourceParent, finderMetadata, fontSibling, fakeFont, stagedFont
        case wrongTapHead, conflictingSource, duplicateKey, ambiguousLegacy, untrackedAlias, invalidVersion, wrongShape, wrongRoot
    }

    @Test(arguments: Registration.allCases)
    func reconcilesEveryRegistration(_ scenario: Registration) throws {
        let root = temporaryURL()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let room = root.appendingPathComponent("Caskroom")
        let bundle = root.appendingPathComponent("Canvas.app")
        try fm.createDirectory(at: bundle, withIntermediateDirectories: true)
        try writeCompactTool(in: room)
        try writeCompactCanvas(in: room, bundle: bundle)
        let cask = room.appendingPathComponent("canvas")
        let stage = cask.appendingPathComponent("1")
        let link = stage.appendingPathComponent("Canvas.app")
        let meta = cask.appendingPathComponent(".metadata")
        let tab = meta.appendingPathComponent("INSTALL_RECEIPT.json")
        let config = meta.appendingPathComponent("config.json")
        let files = meta.appendingPathComponent("1/20261229123456.123/Casks")
        let manifest = files.appendingPathComponent("canvas.json")
        let path = try #require(canonicalPath(bundle.path))
        func save(_ data: [String: Any], to url: URL) throws {
            try JSONSerialization.data(withJSONObject: data).write(to: url)
        }
        switch scenario {
        case .compact, .wrongRoot: break
        case .wrongTapHead:
            try save(["artifacts": [["app": ["Canvas.app"]]], "tap_git_head": String(repeating: "b", count: 40)], to: manifest)
        case .conflictingSource:
            var data = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: tab)) as? [String: Any])
            data["artifacts"] = [["app": ["Different.app"]]]
            try save(data, to: tab)
        case .duplicateKey:
            let body = try String(contentsOf: tab, encoding: .utf8)
            try Data((#"{"uninstall_artifacts":[],"# + body.dropFirst()).utf8).write(to: tab)
        case .ambiguousLegacy:
            let sibling = room.appendingPathComponent("legacy/.metadata")
            for (version, stamp) in [("1","20261229123456.123"), ("2","20261230123456.123")] {
                let folder = sibling.appendingPathComponent("\(version)/\(stamp)/Casks")
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                try save(["artifacts": version == "1" ? [["app": ["Sample.app"]]] : []], to: folder.appendingPathComponent("legacy.json"))
            }
        case .untrackedAlias:
            try fm.createSymbolicLink(at: stage.appendingPathComponent("alias"), withDestinationURL: root)
        case .invalidVersion:
            try fm.moveItem(at: meta.appendingPathComponent("1"), to: meta.appendingPathComponent(" "))
            try fm.moveItem(at: stage, to: cask.appendingPathComponent(" "))
            try writeReceipt(in: meta, artifacts: [["app": ["Canvas.app"]]], version: " ")
        case .wrongShape: try save(["url_specs": ["bogus": "data"]], to: manifest)
        case .hiddenApp:
            let sibling = room.appendingPathComponent("new/.metadata")
            let valid = sibling.appendingPathComponent("1/20261229123456.123/Casks")
            let later = sibling.appendingPathComponent("2/later/Casks")
            for folder in [valid, later] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
            try save(["artifacts": [["app": ["Sample.app"]]]], to: valid.appendingPathComponent("new.json"))
            try save(["artifacts": []], to: later.appendingPathComponent("new.json"))
        case .escapedSourceParent:
            let outside = root.appendingPathComponent("outside")
            try fm.createDirectory(at: outside, withIntermediateDirectories: true)
            try fm.moveItem(at: link, to: outside.appendingPathComponent("Canvas.app"))
            try fm.createSymbolicLink(at: stage.appendingPathComponent("files"), withDestinationURL: outside)
            try writeReceipt(in: meta, artifacts: [["app": ["files/Canvas.app"]]])
        case .finderMetadata:
            for folder in [cask, meta, files] { try Data().write(to: folder.appendingPathComponent(".DS_Store")) }
        case .fontSibling, .fakeFont, .stagedFont:
            let font = room.appendingPathComponent("font")
            let metadata = font.appendingPathComponent(".metadata")
            let sibling = metadata.appendingPathComponent("1/20261229123456.123/Casks")
            try fm.createDirectory(at: sibling, withIntermediateDirectories: true)
            let artifacts = [["font": [scenario == .fakeFont ? "Sample.app" : "Example.ttf"]]]
            if scenario == .stagedFont {
                try fm.createDirectory(at: font.appendingPathComponent("1"), withIntermediateDirectories: true)
                try Data().write(to: root.appendingPathComponent("Example.ttf"))
                try fm.createSymbolicLink(at: font.appendingPathComponent("1/Example.ttf"), withDestinationURL: root.appendingPathComponent("Example.ttf"))
                try writeReceipt(in: metadata, artifacts: artifacts)
                try save([:], to: sibling.appendingPathComponent("font.json"))
            } else {
                try save(["artifacts": artifacts], to: sibling.appendingPathComponent("font.json"))
            }
        case .full:
            try save(["full_token": "canvas", "tap": "homebrew/cask", "token": "canvas", "version": "1",
                      "artifacts": [["app": ["Canvas.app"], "target": path]]], to: manifest)
        case .nested:
            try save(["url_specs": ["only_path": "files"], "version": "1"], to: manifest)
            try fm.createDirectory(at: stage.appendingPathComponent("files"), withIntermediateDirectories: true)
            try fm.moveItem(at: link, to: stage.appendingPathComponent("files/Canvas.app"))
        case .renamed:
            try fm.moveItem(at: link, to: stage.appendingPathComponent("Old.app"))
            try writeReceipt(in: meta, artifacts: [["app": ["Old.app", ["target": "Canvas.app"]]]])
        case .redirectedDirectory:
            let alias = root.appendingPathComponent("Apps")
            try fm.createSymbolicLink(at: alias, withDestinationURL: root)
            try save(["env": ["appdir": alias.path]], to: config)
        case .historical, .conflictingRelease, .badTimestamp:
            let date = scenario == .historical ? "20251229123456.123" : scenario == .badTimestamp ? "later" : "20261229123456.123"
            let old = meta.appendingPathComponent("0/\(date)/Casks")
            try fm.createDirectory(at: old, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: old.appendingPathComponent("canvas.json"))
        case .extraRelease:
            try fm.createDirectory(at: cask.appendingPathComponent("2"), withIntermediateDirectories: true)
        case .explicitEmpty, .explicitEmptyConflict:
            try save(["artifacts": []], to: manifest)
            if scenario == .explicitEmpty {
                try fm.removeItem(at: link)
                try writeReceipt(in: meta, artifacts: [])
            }
        case .wrongVersion: try save(["version": "2"], to: manifest)
        case .wrongTap, .wrongToken, .wrongAlias:
            var data: [String: Any] = ["artifacts": [["app": ["Canvas.app"]]]]
            if scenario == .wrongAlias { data["aliases"] = ["tool"] }
            else { data[scenario == .wrongTap ? "tap" : "token"] = scenario == .wrongTap ? "other/tap" : "other" }
            try save(data, to: manifest)
        case .wrongFile: try fm.moveItem(at: manifest, to: files.appendingPathComponent("sample.json"))
        case .extraFile: try save(["artifacts": []], to: files.appendingPathComponent("other.json"))
        case .wrongStage:
            try fm.removeItem(at: link)
            try fm.createSymbolicLink(at: link, withDestinationURL: cask)
        case .missingStage: try fm.removeItem(at: link)
        case .wrongOptions: try save(["explicit": ["appdir": cask.path]], to: config)
        case .badConfig: try save(["env": ["appdir": false]], to: config)
        case .wrongSource: try save(["artifacts": [["app": ["Different.app"]]]], to: manifest)
        case .missingReceipt: try fm.removeItem(at: tab)
        case .unknownApp: try writeReceipt(in: meta, artifacts: [["app": ["Canvas.app", ["unexpected": path]]]])
        case .twoOwners:
            let sibling = room.appendingPathComponent("sibling/.metadata/1/date/Casks")
            try fm.createDirectory(at: sibling, withIntermediateDirectories: true)
            try save(["artifacts": [["app": [bundle.path]]]], to: sibling.appendingPathComponent("sibling.json"))
        case .invalidOnlyPath: try save(["url_specs": ["only_path": "../1"]], to: manifest)
        case .linkedTab:
            let moved = root.appendingPathComponent("tab")
            try fm.moveItem(at: tab, to: moved)
            try fm.createSymbolicLink(at: tab, withDestinationURL: moved)
        case .tooLarge: try Data((String(repeating: " ", count: 2 << 20) + "{}").utf8).write(to: manifest)
        case .escapedStage:
            try save(["url_specs": ["only_path": "alias"]], to: manifest)
            try fm.createSymbolicLink(at: stage.appendingPathComponent("alias"), withDestinationURL: stage)
        case .straySource:
            try fm.createSymbolicLink(at: stage.appendingPathComponent("Other.app"), withDestinationURL: bundle)
        case .noArtifacts: try writeReceipt(in: meta, artifacts: [])
        case .stagedWithoutTab:
            try fm.removeItem(at: tab)
            try save(["artifacts": []], to: manifest)
        }
        let result = CaskInventory(at: scenario == .wrongRoot ? root.appendingPathComponent("missing") : room)
        switch scenario {
        case .compact, .full, .nested, .renamed, .redirectedDirectory, .historical, .finderMetadata, .fontSibling, .stagedFont:
            #expect(result.complete)
            #expect(result.names == [path: "canvas"])
        case .explicitEmpty:
            #expect(result.complete && result.names.isEmpty)
        default: #expect(!result.complete)
        }
    }
}

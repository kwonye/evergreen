import Testing
@testable import EvergreenKit

@Suite struct UpdateBatchPreviewTests {
    private func app(_ name: String, path: String? = nil) -> UpdateItem {
        UpdateItem(name: name, bundleID: "example.\(name)", path: path ?? "/Fixtures/\(name).app",
                   installedVersion: "1.0", isRunning: false, isMacAppStoreApp: false,
                   repository: nil, status: .available, action: .install)
    }

    @Test func reviewsAllSixCapturedTargetsInOrder() {
        let names = ["Arc", "Editor", "Chat", "Notes", "Photos", "Mail"]
        let targets = names.map { app($0) }
        let preview = UpdateBatchPreview(targets: targets, visibleIDs: nil)

        #expect(preview.targets == targets)
        #expect(preview.rows.map(\.id) == targets.map(\.id))
        #expect(preview.rows.map(\.name) == names)
        #expect(preview.rows.allSatisfy { $0.location == nil && !$0.isOutsideSearch })
    }

    @Test func duplicateNamesUseShortestDistinguishingPathSuffix() {
        let targets = [
            app("Editor", path: "/Fixtures/Primary/Applications/Editor.app"),
            app("editor", path: "/Fixtures/Backup/Applications/Editor.app"),
            app("Editor", path: "/Fixtures/Backup/Applications/Editor Beta.app"),
            app("Chat", path: "/Fixtures/Personal/Chat.app"),
        ]
        let preview = UpdateBatchPreview(targets: targets, visibleIDs: nil)

        #expect(preview.rows.map(\.location) == [
            "…/Primary/Applications/Editor.app",
            "…/Backup/Applications/Editor.app",
            "…/Editor Beta.app",
            nil,
        ])
    }

    @Test func searchMarksRowsByIdentityWithoutChangingTargetsOrLocations() {
        let first = app("Editor", path: "/Fixtures/Primary/Editor.app").withRunningStatus(true)
        let second = app("Editor", path: "/Fixtures/Backup/Editor.app")
        let chat = app("Chat")
        let targets = [first, second, chat]
        let filtered = UpdateBatchPreview(targets: targets, visibleIDs: [first.id, chat.id, app("Not eligible").id])
        let unfiltered = UpdateBatchPreview(targets: targets, visibleIDs: nil)

        #expect(filtered.targets == targets)
        #expect(unfiltered.targets == targets)
        #expect(filtered.rows.map(\.id) == unfiltered.rows.map(\.id))
        #expect(filtered.rows.map(\.location) == unfiltered.rows.map(\.location))
        #expect(filtered.rows.map(\.isOutsideSearch) == [false, true, false])
        #expect(unfiltered.rows.allSatisfy { !$0.isOutsideSearch })
        #expect(filtered.outsideSearchCount == 1)
        #expect(unfiltered.outsideSearchCount == 0)
    }

    @Test func duplicateHomebrewNamesShowTheirKindsAndKeepApprovedIDsInOrder() throws {
        let cask = try #require(ManagedPackage(name: "shared-name", kind: .cask))
        let formula = try #require(ManagedPackage(name: "shared-name", kind: .formula))
        let unique = try #require(ManagedPackage(name: "unique-name", kind: .formula))
        let targets = [cask, unique, formula].map { package in
            UpdateItem(name: package.name, bundleID: nil, path: nil, package: package,
                       installedVersion: "1.0", isRunning: false, isMacAppStoreApp: false,
                       repository: nil, status: .available, action: .install)
        }
        let approvedIDs = ["brew:cask:shared-name", "brew:formula:unique-name", "brew:formula:shared-name"]
        let preview = UpdateBatchPreview(targets: targets, visibleIDs: nil)

        #expect(preview.rows.map(\.name) == ["shared-name", "unique-name", "shared-name"])
        #expect(preview.rows.map(\.packageKindLabel) == ["Cask", nil, "Formula"])
        #expect(preview.rows.map(\.id) == approvedIDs)
        #expect(preview.targets.map(\.id) == approvedIDs)
        #expect(preview.targets == targets)
    }

    @Test func noMatchingResultsMarksEveryCapturedTarget() {
        let targets = [app("Editor"), app("Chat")]
        let preview = UpdateBatchPreview(targets: targets, visibleIDs: [])
        #expect(preview.targets == targets)
        #expect(preview.rows.map(\.isOutsideSearch) == [true, true])
        #expect(preview.outsideSearchCount == 2)
    }

    @Test func emptyBatchHasNoRows() {
        let preview = UpdateBatchPreview(targets: [], visibleIDs: [])
        #expect(preview.rows.isEmpty)
        #expect(preview.outsideSearchCount == 0)
    }
}

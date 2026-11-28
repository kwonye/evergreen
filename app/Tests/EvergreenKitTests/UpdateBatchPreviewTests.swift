import Testing
@testable import EvergreenKit

@Suite struct UpdateBatchPreviewTests {
    private func app(_ name: String, occurrence: Int = 1) -> UpdateItem {
        UpdateItem(name: name, bundleID: "example.\(name)", path: "/Fixtures/\(occurrence)/\(name).app",
                   installedVersion: "1.0", isRunning: false, isMacAppStoreApp: false,
                   repository: nil, status: .available, action: .install)
    }

    @Test func capsPreviewWithoutDroppingOrReorderingTargets() {
        let targets = ["Arc", "Editor", "Chat", "Notes", "Photos", "Mail"].map { app($0) }
        let preview = UpdateBatchPreview(targets: targets, visibleIDs: nil)
        #expect(preview.targets == targets)
        #expect(preview.previewNames == ["Arc", "Editor", "Chat", "Notes"])
        #expect(preview.additionalCount == 2)
        #expect(preview.outsideSearchCount == 0)
        #expect(preview.summary.contains("2 more"))
        #expect(!preview.summary.contains("outside the current search"))
    }

    @Test func searchVisibilityUsesIdentityAndDoesNotFilterApprovedTargets() {
        let first = app("Editor")
        let second = app("Editor", occurrence: 2)
        let chat = app("Chat")
        let targets = [first, second, chat]
        let preview = UpdateBatchPreview(targets: targets, visibleIDs: [first.id, chat.id, app("Not eligible").id])
        #expect(preview.targets == targets)
        #expect(preview.outsideSearchCount == 1)
        #expect(preview.summary.contains("One update is outside the current search and is still included."))
    }

    @Test func noMatchingResultsStillWarnsAboutEveryApprovedTarget() {
        let targets = [app("Editor"), app("Chat")]
        let preview = UpdateBatchPreview(targets: targets, visibleIDs: [])
        #expect(preview.targets == targets)
        #expect(preview.outsideSearchCount == 2)
        #expect(preview.summary.contains("2 updates are outside the current search and are still included."))
    }

    @Test func emptyBatchHasNoPreview() {
        let preview = UpdateBatchPreview(targets: [], visibleIDs: [])
        #expect(preview.previewNames.isEmpty)
        #expect(preview.additionalCount == 0)
        #expect(preview.outsideSearchCount == 0)
        #expect(preview.summary.isEmpty)
    }
}

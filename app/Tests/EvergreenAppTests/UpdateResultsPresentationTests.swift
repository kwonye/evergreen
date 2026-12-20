import Testing
@testable import EvergreenApp
@testable import EvergreenKit

struct UpdateResultsPresentationTests {
    @Test func searchesVisibleStatusAndActionAlongsideAppIdentity() {
        let available = app("Sketchpad", status: .available, action: .install)
        let excluded = app("Archive", status: .excluded)
        let manual = app("Compass", status: .checkInApp, action: .openApp)
        let rows = [available, excluded, manual].map {
            UpdateRowPresentation(item: $0, hasHeaderAction: false, isInstalling: false)
        }

        func matches(_ query: String) -> [UpdateItem] {
            rows.filter { $0.matches(query) }.map(\.item)
        }

        #expect(matches("CHECK IN APP") == [manual])
        #expect(matches("eXcLuDeD") == [excluded])
        #expect(matches("Unknown") == [manual])
        #expect(matches("Open App").isEmpty)
        #expect(matches("sketchPAD") == [available])
        #expect(matches("/fixtures/archive.app") == [excluded])
        #expect(matches("example.compass") == [manual])
    }

    @Test func managedInstallersLinkToInstructionsWithoutRerunningSetup() {
        var installer = app("Setup", status: .readyToCheck)
        UpdateManagement.hermesInstaller.describe(&installer)
        let row = UpdateRowPresentation(item: installer, hasHeaderAction: false, isInstalling: false)
        #expect(row.actionTitle == "Update Guide")
        #expect(row.matches("installer"))
        #expect(!row.matches("Check in App"))
        #expect(installer.action != .openApp)
    }

    @Test func searchesBrewStatusesAndVisibleActions() throws {
        let package = try #require(ManagedPackage(name: "pencil", kind: .formula))
        var item = UpdateItem(name: package.name, bundleID: nil, path: nil, package: package,
                              installedVersion: "1.0", isRunning: false, isMacAppStoreApp: false,
                              repository: nil, status: .newerRelease, action: .install)
        let newer = UpdateRowPresentation(item: item, hasHeaderAction: false, isInstalling: false)
        item.status = .excluded
        item.action = nil
        let excluded = UpdateRowPresentation(item: item, hasHeaderAction: false, isInstalling: false)

        #expect(newer.matches("PENCIL"))
        #expect(newer.matches("newer release"))
        #expect(newer.matches("UPDATE"))
        #expect(!newer.matches("excluded"))
        #expect(excluded.matches("EXCLUDED"))
        #expect(!excluded.matches("update"))
    }

    @Test func excludesSuppressedActionsAndReplacedStatuses() {
        let system = UpdateItem(name: "macOS", bundleID: nil, path: nil,
                                installedVersion: "14.0", isRunning: true, isMacAppStoreApp: false,
                                repository: nil, status: .readyToCheck, action: .openSystemSettings)
        let suppressed = UpdateRowPresentation(item: system, hasHeaderAction: true, isInstalling: false)
        #expect(suppressed.actionTitle == nil)
        #expect(!suppressed.matches("Open Updater"))
        #expect(!suppressed.matches("Open System Settings"))
        #expect(suppressed.matches("Ready to check"))

        let available = app("Sketchpad", status: .available, action: .install)
        let allowed = UpdateRowPresentation(item: available, hasHeaderAction: true, isInstalling: false)
        #expect(allowed.actionTitle == "Update")
        let installing = UpdateRowPresentation(item: available, hasHeaderAction: false, isInstalling: true)
        #expect(installing.matches("UPDATING"))
        #expect(!installing.matches("Update"))
    }

    @Test func storeOptInSurvivesCacheAndRemainsVisibleBesideTheListing() {
        let inventory = UpdateItem(name: "Example", bundleID: "com.example.store", path: "/Applications/Example.app",
                                   installedVersion: "1", isRunning: false, isMacAppStoreApp: true,
                                   status: .readyToCheck, action: .openStore)
        var checked = inventory
        checked.action = .enableStoreUpdates
        checked.status = .available
        let cache = UpdateCheckCache(attemptedAt: .now, checkedAt: .now, items: [checked])
        let restored = cache.restore(into: [inventory])
        #expect(restored.first == checked)
        let row = UpdateRowPresentation(item: checked, hasHeaderAction: true, isInstalling: false)
        #expect(row.actionTitle == "Update…")
    }

    @Test func newSearchReopensCollapsedSectionAndCanBeCollapsedAgain() {
        let item = app("Sketchpad", status: .available, action: .install)
        let row = UpdateRowPresentation(item: item, hasHeaderAction: false, isInstalling: false)
        func defaults(_ query: String) -> UpdateSectionExpansion.Defaults {
            .init(search: query, hasUpdates: row.matches(query) && item.status == .available)
        }

        var expansion = UpdateSectionExpansion()
        let initial = defaults("")
        let searching = defaults("Update available")
        #expect(expansion.isExpanded(initial))
        expansion.override = false
        #expect(!expansion.isExpanded(initial))

        expansion.defaultsChanged(from: initial, to: searching)
        #expect(expansion.isExpanded(searching))
        expansion.override = false
        #expect(!expansion.isExpanded(searching))
        expansion.defaultsChanged(from: searching, to: searching)
        #expect(!expansion.isExpanded(searching))

        let next = defaults("sketchpad")
        expansion.defaultsChanged(from: searching, to: next)
        #expect(expansion.isExpanded(next))
    }

    private func app(_ name: String, status: UpdateItem.Status, action: UpdateItem.Action? = nil) -> UpdateItem {
        UpdateItem(name: name, bundleID: "example.\(name.lowercased())", path: "/Fixtures/\(name).app",
                   installedVersion: "1.0", isRunning: false, isMacAppStoreApp: false,
                   repository: nil, status: status, action: action)
    }
}

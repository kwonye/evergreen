import EvergreenKit
import Foundation

extension UpdateItem {
    /// A confirmed release stays visible even when it requires a manual update.
    var hasAvailableUpdate: Bool { status == .available || status == .newerRelease }
    var isBatchCandidate: Bool { hasAvailableUpdate && action == .install }

    var displayedOffer: String? {
        guard hasAvailableUpdate, !offeredVersion.isEmpty else { return nil }
        return usesStoreInstaller ? "\(offeredVersion) (listed)" : offeredVersion
    }

    var checkIncomplete: Bool {
        status == .failed || status == .inconclusive || status == .readyToCheck
    }

    var isSystem: Bool { package == nil && path == nil }

    var needsManualAttention: Bool {
        guard !isSystem else { return false }
        if hasAvailableUpdate {
            return action != .install && action != .enableStoreUpdates
        }
        return status == .openUpdater || status == .checkInApp
    }
}

/// A check can find updates, miss individual items and fail to list whole package managers at once.
struct UpdateCoverage {
    let items: [UpdateItem]
    let unavailableManagers: Set<PackageManagerID>
    let incompleteCount: Int

    init(items: [UpdateItem], unavailableManagers: Set<PackageManagerID>, scope: UpdatesModel.Scope) {
        self.items = items.filter(scope.includes)
        self.unavailableManagers = scope == .software ? [] : unavailableManagers
        incompleteCount = self.items.count(where: \.checkIncomplete)
    }

    var isIncomplete: Bool { incompleteCount > 0 || !unavailableManagers.isEmpty }

    var listingMessage: String? {
        guard !unavailableManagers.isEmpty else { return nil }
        let names = PackageManagerID.allCases.filter(unavailableManagers.contains).map(\.title)
        return "Couldn’t list packages from \(names.formatted(.list(type: .and)))."
    }

    var summary: String {
        let count = items.count(where: \.hasAvailableUpdate)
        if count > 0 { return count == 1 ? "1 update available" : "\(count) updates available" }
        if isIncomplete { return "Check incomplete" }
        if items.isEmpty { return "No items found" }
        if items.contains(where: \.needsManualAttention) { return "Manual checks needed" }
        if items.allSatisfy({ $0.status == .current }) { return "Up to date" }
        if !items.contains(where: { $0.status == .current }) { return "No items checked" }
        return "No updates found"
    }

    var detail: String? {
        let separate = items.count { $0.hasAvailableUpdate && !$0.isBatchCandidate }
        if separate > 0 { return separate == 1 ? "1 needs a separate step" : "\(separate) need a separate step" }
        let excluded = items.count { $0.status == .excluded }
        return excluded > 0 ? "\(excluded) excluded" : nil
    }

    func missingListing(in category: UpdateResultsFilter.Category) -> Bool {
        switch category {
        case .all, .packages: !unavailableManagers.isEmpty
        case .manager(let manager): unavailableManagers.contains(manager)
        default: false
        }
    }
}

struct UpdateResultsFilter: Hashable {
    enum Group: String, CaseIterable {
        case updates = "Updates"
        case installed = "Installed"
    }

    enum Category: Hashable {
        case all, apps, packages, system, appStore, current, manual, incomplete, excluded
        case manager(PackageManagerID)

        var title: String {
            switch self {
            case .all: "All"
            case .apps: "Apps"
            case .packages: "Packages"
            case .system: "macOS"
            case .appStore: "App Store"
            case .current: "Up to date"
            case .manual: "Manual"
            case .incomplete: "Incomplete"
            case .excluded: "Excluded"
            case .manager(let manager): manager.title
            }
        }
    }

    let group: Group
    let category: Category

    static let installed = Self(group: .installed, category: .all)
    static let updates = Self(group: .updates, category: .all)
    static let incomplete = Self(group: .installed, category: .incomplete)

    static func initial(for items: [UpdateItem], searching: Bool) -> Self {
        !searching && items.contains(where: \.hasAvailableUpdate) ? .updates : .installed
    }

    /// Keep a selected manager visible through a partial refresh, including when all its rows disappear.
    func managerCategories(in items: [UpdateItem], unavailable: Set<PackageManagerID>) -> [Category] {
        var managers = Set(items.compactMap(\.package?.manager)).union(unavailable)
        if case .manager(let active) = category {
            managers.insert(active)
        } else if managers.count < 2 {
            return []
        }
        return PackageManagerID.allCases.filter(managers.contains).map { .manager($0) }
    }

    func hasIncompleteChecks(in items: [UpdateItem]) -> Bool {
        let inventory = Self(group: .installed, category: category)
        return items.contains { $0.checkIncomplete && inventory.includes($0) }
    }

    func includes(_ item: UpdateItem) -> Bool {
        guard group == .installed || item.hasAvailableUpdate else { return false }
        return switch category {
        case .all: true
        case .apps: item.path != nil && item.package == nil
        case .packages: item.package != nil
        case .system: item.isSystem
        case .appStore: item.isMacAppStoreApp
        case .current: item.status == .current
        case .manual: item.needsManualAttention
        case .incomplete: item.checkIncomplete
        case .excluded: item.status == .excluded
        case .manager(let manager): item.package?.manager == manager
        }
    }
}

struct UpdateRowPresentation {
    static let storeVersionNotice = "The App Store may install a different version if its listing changes. Evergreen then checks for an exact match with the version shown here."

    let item: UpdateItem
    let hasHeaderAction: Bool
    let isInstalling: Bool

    var statusTitle: String {
        if isInstalling { return "Updating…" }
        return switch item.status {
        case .readyToCheck: "Ready to check"
        case .available: "Update available"
        case .current: item.isMacAppStoreApp ? "Latest listed" : "Up to date"
        case .newerRelease: "Newer release"
        case .checkInApp: "Unknown"
        case .managedElsewhere: "Managed separately"
        case .openUpdater: item.isMacAppStoreApp ? "In App Store" : item.action == .install ? "Check and update" : "Check needed"
        case .excluded: "Excluded"
        case .inconclusive: "Check needed"
        case .failed: "Check failed"
        }
    }

    var actionTitle: String? {
        guard !isInstalling, let action = item.action, !hasHeaderAction || action == .install || action == .enableStoreUpdates else { return nil }
        if item.status == .managedElsewhere, case .openLink = action { return "Update Guide" }
        if item.status == .openUpdater, action == .install { return "Check and Update" }
        return action == .openApp && item.status == .checkInApp ? "Check in App" : action.title
    }

    func matches(_ search: String) -> Bool {
        search.isEmpty || [item.name, item.bundleID, item.path, item.package?.manager.title, statusTitle, actionTitle,
                           item.status == .managedElsewhere ? item.detail : nil]
            .compactMap { $0 }
            .contains { $0.localizedCaseInsensitiveContains(search) }
    }
}

struct UpdateSectionExpansion {
    struct Context: Equatable {
        let filter: UpdateResultsFilter
        let search: String
    }

    var isExpanded = true

    mutating func contextChanged(from old: Context, to new: Context) {
        if old != new { isExpanded = true }
    }
}

extension ManagedPackage {
    /// Casks are apps; everything else installs command-line tools.
    var symbolName: String { kind == .cask ? "shippingbox" : "terminal" }
}

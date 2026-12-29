import EvergreenKit
import Foundation

extension UpdateItem {
    /// A confirmed release stays visible even when it requires a manual update.
    var hasAvailableUpdate: Bool { status == .available || status == .newerRelease }

    var checkIncomplete: Bool {
        status == .failed || status == .inconclusive || status == .readyToCheck
    }

    var isSystem: Bool { package == nil && path == nil }

    var needsManualAttention: Bool {
        guard !isSystem, status != .current, status != .managedElsewhere, status != .readyToCheck else { return false }
        if hasAvailableUpdate {
            return action != .install && action != .enableStoreUpdates
        }
        return true
    }
}

struct UpdateResultsFilter: Hashable {
    enum Group: String, CaseIterable {
        case updates = "Updates"
        case installed = "Installed"
    }

    enum Category: Hashable {
        case all, apps, packages, system, appStore, current, manual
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
            case .manager(let manager): manager.title
            }
        }
    }

    let group: Group
    let category: Category

    static let installed = Self(group: .installed, category: .all)
    static let updates = Self(group: .updates, category: .all)

    static func initial(for items: [UpdateItem], searching: Bool) -> Self {
        !searching && items.contains(where: \.hasAvailableUpdate) ? .updates : .installed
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
        case .manager(let manager): item.package?.manager == manager
        }
    }
}

struct UpdateRowPresentation {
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

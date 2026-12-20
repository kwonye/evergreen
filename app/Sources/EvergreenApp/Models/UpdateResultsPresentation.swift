import EvergreenKit
import Foundation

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
    struct Defaults: Equatable {
        let search: String
        let hasUpdates: Bool

        var expandsAutomatically: Bool { !search.isEmpty || hasUpdates }
    }

    var override: Bool?

    func isExpanded(_ defaults: Defaults) -> Bool {
        override ?? defaults.expandsAutomatically
    }

    mutating func defaultsChanged(from old: Defaults, to new: Defaults) {
        if old.expandsAutomatically != new.expandsAutomatically || (!new.search.isEmpty && old.search != new.search) {
            override = nil
        }
    }
}

extension ManagedPackage {
    /// Casks are apps; everything else installs command-line tools.
    var symbolName: String { kind == .cask ? "shippingbox" : "terminal" }
}

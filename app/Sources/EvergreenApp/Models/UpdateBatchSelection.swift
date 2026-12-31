import EvergreenKit
import Foundation
import Observation

/// Capture the user's scope before refreshing. The menu bar explicitly requests all updates.
struct UpdateReviewRequest: Equatable {
    static func menuBar(hasPackageManagers: Bool) -> Self {
        Self(scope: hasPackageManagers ? .all : .software, filter: .updates, search: "", combined: true)
    }

    let scope: UpdatesModel.Scope
    let filter: UpdateResultsFilter
    let search: String
    var combined = false

    var isFiltered: Bool { !combined && (filter.category != .all || !search.isEmpty) }

    func includes(_ item: UpdateItem) -> Bool {
        guard item.isBatchCandidate, combined || scope.includes(item) else { return false }
        guard isFiltered else { return true }
        // Direct install actions stay visible even when the section has its own action.
        return filter.includes(item)
            && UpdateRowPresentation(item: item, hasHeaderAction: false, isInstalling: false).matches(search)
    }

    func buttonTitle(count: Int) -> String {
        let action = isFiltered ? "Update Matches" : "Update All"
        return count > 0 ? "\(action) (\(count))…" : "\(action)…"
    }

    func unavailableReason(count: Int, checked: Bool) -> String? {
        guard count == 0 else { return nil }
        if isFiltered { return "No matching updates are ready to install." }
        return checked ? "No updates are ready to install. Check for updates again to refresh the list." : nil
    }
}

/// One request spans the window, menu and any replacement scan. A presented
/// selection belongs to exactly one sheet, including during dismissal.
@MainActor
enum UpdateReviewState {
    case idle
    case checking(UpdateReviewRequest)
    case ready(UpdateBatchSelection)
    case empty(UpdateReviewRequest)

    var isActive: Bool { isPreparing || selection != nil }

    var isPreparing: Bool {
        if case .checking = self { return true }
        return false
    }

    var selection: UpdateBatchSelection? {
        if case .ready(let review) = self { return review }
        return nil
    }

    mutating func finishCheck(items: [UpdateItem], running: Set<ApplicationIdentity>, completed: Bool, superseded: Bool) {
        guard case .checking(let request) = self else { return }
        guard !superseded else { return }
        guard completed else { self = .idle; return }
        if let review = UpdateBatchSelection(request: request, items: items, running: running) {
            self = .ready(review)
        } else {
            self = .empty(request)
        }
    }

    mutating func clearRequest(in scope: UpdatesModel.Scope? = nil, filtersChanged: Bool = false) {
        switch self {
        // A menu check belongs to the window. Discovery can replace its starting
        // pane when package managers change. Cancel Check passes no pane.
        case .checking(let request) where request.combined && scope != nil: break
        case .checking(let request), .empty(let request):
            guard scope == nil || request.scope == scope || (filtersChanged && request.combined) else { return }
            self = .idle
        case .idle, .ready: break
        }
    }

    mutating func dismiss(_ review: UpdateBatchSelection) {
        if selection === review { self = .idle }
    }
}

/// Only reviewed rows can ever be selected, even after changing bulk selection or restart options.
@MainActor
@Observable
final class UpdateBatchSelection: Identifiable {
    struct Row: Identifiable {
        let item: UpdateItem
        let location: String?
        var id: String { item.id }

        var accessibilityLabel: String {
            let offered = item.displayedOffer.map {
                item.usesStoreInstaller ? "App Store lists version \(item.offeredVersion)" : "Update to \($0)"
            }
            return [item.name, item.package?.kindTitle, location, item.installedVersion, offered,
                    item.isRunning ? "Running" : nil].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
        }
    }

    let id = UUID()
    let isFiltered: Bool
    let showsAllDespiteFilter: Bool
    private var primary: [Row]
    private(set) var secondary: [Row]
    var includeSecondary: Bool
    var skipRunning = false
    private var excludedIDs = Set<String>()

    init?(request: UpdateReviewRequest, items: [UpdateItem], running: Set<ApplicationIdentity>) {
        isFiltered = request.isFiltered
        showsAllDespiteFilter = request.combined
        let candidates = request.isFiltered ? items.filter(request.includes) : items.filter(\.isBatchCandidate)
        let preview = UpdateBatchPreview(targets: candidates, visibleIDs: nil, identifyingAmong: items)
        let rows = zip(candidates, preview.rows).map { item, label in
            Row(item: UpdatesModel.withLiveRunningStatus(item, running: running), location: label.location)
        }
        primary = rows.filter { request.scope.includes($0.item) }
        secondary = rows.filter { !request.scope.includes($0.item) }
        includeSecondary = request.combined
        guard !primary.isEmpty || (includeSecondary && !secondary.isEmpty) else { return nil }
    }

    var rows: [Row] { includeSecondary ? primary + secondary : primary }
    var selectedTargets: [UpdateItem] { rows.filter(isSelected).map(\.item) }

    func matches(_ candidates: [UpdateItem]) -> Bool {
        let current = Dictionary(grouping: candidates, by: \.id)
        return selectedTargets.allSatisfy { item in
            guard let matches = current[item.id], matches.count == 1, let live = matches.first else { return false }
            return live.isBatchCandidate && UpdatesModel.matchesOffer(live, item)
        }
    }

    /// Stop before starting the queue if any approved app opened or closed during review.
    /// Refresh only the selection so a skipped app can never be added by a change in state.
    func deselectChangedApps(running: Set<ApplicationIdentity>) -> Bool {
        let selected = Set(selectedTargets.map(\.id))
        var changed = Set<String>()
        func refresh(_ row: Row) -> Row {
            guard selected.contains(row.id) else { return row }
            let latest = UpdatesModel.withLiveRunningStatus(row.item, running: running)
            guard latest.isRunning != row.item.isRunning else { return row }
            changed.insert(row.id)
            return Row(item: latest, location: row.location)
        }
        primary = primary.map(refresh)
        secondary = secondary.map(refresh)
        excludedIDs.formUnion(changed)
        return !changed.isEmpty
    }

    func isSkipped(_ row: Row) -> Bool { skipRunning && row.item.isRunning }
    func isSelected(_ row: Row) -> Bool { !isSkipped(row) && !excludedIDs.contains(row.id) }

    func select(_ row: Row, _ selected: Bool) {
        guard !isSkipped(row) else { return }
        if selected { excludedIDs.remove(row.id) } else { excludedIDs.insert(row.id) }
    }

    var allEligibleSelected: Bool {
        let eligible = rows.filter { !isSkipped($0) }
        return !eligible.isEmpty && eligible.allSatisfy(isSelected)
    }

    func toggleAll() {
        let selectAll = !allEligibleSelected
        for row in rows { select(row, selectAll) }
    }
}

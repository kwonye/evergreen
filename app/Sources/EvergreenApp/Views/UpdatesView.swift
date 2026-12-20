import AppKit
import Combine
import EvergreenKit
import SwiftUI

struct UpdatesView: View {
    let model: UpdatesModel
    let config: ConfigModel
    let scope: UpdatesModel.Scope
    var hasPackageManagers: Bool = false
    var activity: AppModel.Activity = .idle
    var busyReason: String? = nil
    var canEditConfig: Bool = true
    var pendingCombinedBatch: Binding<Bool> = .constant(false)
    @Environment(\.undoManager) private var undoManager
    @State private var runningApps = Set<ApplicationIdentity>()
    @State private var search = ""
    @State private var filter: UpdatesFilter = .all
    @State private var expandedIDs: Set<String> = []
    @State private var storeConfirmation: UpdateItem?
    @State private var batchConfirmation: BatchReviewContext?

    private enum UpdatesFilter: Hashable {
        case all, updates, apps, packages, appStore, current, manual
        case manager(PackageManagerID)

        /// Keys a section's expansion so changing the filter resets it.
        var key: String {
            switch self {
            case .manager(let id): "manager-\(id.rawValue)"
            default: String(describing: self)
            }
        }
    }

    private struct BatchReviewContext: Identifiable {
        let id = UUID()
        let primaryScope: UpdatesModel.Scope
        let primaryTargets: [UpdateItem]
        let secondaryTargets: [UpdateItem]
        let visibleIDs: Set<String>?
        let initiallyIncludeSecondary: Bool
    }

    private var isAll: Bool { scope == .all }
    private var isPackages: Bool { scope == .packages }
    private var otherScope: UpdatesModel.Scope? {
        switch scope {
        case .all: nil
        case .software: .packages
        case .packages: .software
        }
    }
    private var title: String {
        switch scope {
        case .all: "All Updates"
        case .software: "Apps"
        case .packages: "Packages"
        }
    }
    private var accessibilityPrefix: String {
        switch scope {
        case .all: "all"
        case .software: "updates"
        case .packages: "packages"
        }
    }
    private var scopedItems: [UpdateItem] { model.items.filter(scope.includes) }

    private var duplicatePaths: Set<String> {
        let apps = model.items.filter { $0.path != nil }
        let groups = [Dictionary(grouping: apps, by: { $0.name.localizedLowercase }),
                      Dictionary(grouping: apps, by: { $0.bundleID ?? $0.id })]
        return Set(groups.flatMap { $0.values.filter { $0.count > 1 }.flatMap { $0.compactMap(\.path) } })
    }

    private struct ResultSection: Identifiable {
        let id: String
        let title: String
        let subtitle: String?
        let rows: [UpdateRowPresentation]
        let defaultExpanded: Bool
        let showSourceBadges: Bool
        let headerAction: (title: String, run: () -> Void)?
    }

    private func makeSection(
        id: String? = nil,
        _ title: String,
        subtitle: String? = nil,
        items: [UpdateItem],
        defaultExpanded: Bool,
        showSourceBadges: Bool = false,
        headerAction: (title: String, run: () -> Void)? = nil
    ) -> ResultSection {
        let rows = items.map {
            UpdateRowPresentation(item: $0.showingOwnerStatus(in: model.items), hasHeaderAction: headerAction != nil,
                                  isInstalling: model.installingID == $0.id)
        }.filter { $0.matches(search) }
        return ResultSection(
            id: id ?? title,
            title: title,
            subtitle: subtitle,
            rows: rows,
            defaultExpanded: defaultExpanded,
            showSourceBadges: showSourceBadges,
            headerAction: headerAction
        )
    }

    var body: some View {
        let sections = isAll ? allSections : (isPackages ? packageSections : softwareSections)
        let visibleSections = sections.filter { !$0.rows.isEmpty || ($0.headerAction != nil && search.isEmpty && filter == .all) }
        let hasRows = sections.contains { !$0.rows.isEmpty }
        let recent = model.recentUpdates(in: scope)

        Group {
            if let error = model.state.errorMessage {
                ErrorStateView(title: isPackages ? "Couldn’t Load Packages" : "Couldn’t Load Updates",
                               message: error,
                               retryDisabled: !model.canCheck) {
                    Task { await model.check() }
                }
            } else if activity == .runningScheduledUpdates && scopedItems.isEmpty {
                LoadingView(message: "Running scheduled updates…")
            } else if (model.state == .idle || model.state.isLoading || model.isChecking) && scopedItems.isEmpty {
                LoadingView(message: isAll ? "Finding apps and packages…" : (isPackages ? "Finding packages…" : "Finding apps…"))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        heroBanner(sections: sections)
                        if !recent.isEmpty && search.isEmpty {
                            RecentUpdatesCard(entries: recent) {
                                withAnimation(.easeInOut(duration: 0.16)) {
                                    model.clearRecentUpdates(in: scope)
                                }
                            }
                        }
                        if !hasRows && !search.isEmpty {
                            EvergreenCard {
                                ContentUnavailableView.search(text: search)
                                    .padding(.vertical, 40)
                                    .frame(maxWidth: .infinity)
                            }
                        } else if isPackages && scopedItems.isEmpty {
                            EvergreenCard {
                                ContentUnavailableView("No Packages", systemImage: "shippingbox",
                                                       description: Text("Packages installed globally with Homebrew, npm, pnpm, Yarn, Bun, uv, pipx, Cargo, Go, or Composer appear here."))
                                    .padding(.vertical, 44)
                                    .frame(maxWidth: .infinity)
                            }
                        } else if visibleSections.isEmpty {
                            EvergreenCard {
                                ContentUnavailableView("Nothing in This View", systemImage: "checkmark.circle",
                                                       description: Text("Try switching filters or checking for updates."))
                                    .padding(.vertical, 40)
                                    .frame(maxWidth: .infinity)
                            }
                        } else {
                            ForEach(visibleSections) { sectionView($0) }
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: EvergreenTheme.maxContentWidth)
                    .frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier("\(accessibilityPrefix).list")
            }
        }
        .navigationTitle(title)
        .searchable(text: $search, placement: .toolbar,
                    prompt: isAll ? "App, package, status, or action" : (isPackages ? "Package, manager, status, or action" : "App name, status, or action"))
        .onAppear {
            refreshRunningApps()
            consumeCombinedBatchRequest()
        }
        .onChange(of: scope) {
            filter = .all
            expandedIDs.removeAll()
        }
        .onChange(of: pendingCombinedBatch.wrappedValue) { _, requested in
            if requested { consumeCombinedBatchRequest() }
        }
        .onChange(of: model.state) {
            consumeCombinedBatchRequest()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)
            .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification))
            .receive(on: RunLoop.main)) { _ in refreshRunningApps() }
        .task { await model.load() }
        .onChange(of: config.patterns) { Task { await model.syncInventoryIfNeeded() } }
        .onChange(of: model.canCheck) { _, canCheck in
            if !canCheck {
                storeConfirmation = nil
            } else {
                consumeCombinedBatchRequest()
                Task { await model.syncInventoryIfNeeded() }
            }
        }
        .alert("Enable in-app App Store updates?", isPresented: Binding(
            get: { storeConfirmation != nil }, set: { if !$0 { storeConfirmation = nil } }
        ), presenting: storeConfirmation) { item in
            Button("Enable and Update") {
                Task { await model.enableStoreUpdates(for: item) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            Text("Evergreen will refresh the App Store listing and update \(item.name). macOS handles authorization.")
        }
        .sheet(item: $batchConfirmation) { context in
            UpdateBatchReview(
                model: model,
                busyReason: busyReason,
                primaryScope: context.primaryScope,
                primaryTargets: context.primaryTargets,
                secondaryTargets: context.secondaryTargets,
                visibleIDs: context.visibleIDs,
                initiallyIncludeSecondary: context.initiallyIncludeSecondary
            )
        }
    }

    private func consumeCombinedBatchRequest() {
        guard pendingCombinedBatch.wrappedValue else { return }
        if model.installingID != nil || model.isFinalizingInstall || model.isEnablingStoreUpdates {
            pendingCombinedBatch.wrappedValue = false
            return
        }
        guard model.state == .loaded, model.canCheck else { return }
        pendingCombinedBatch.wrappedValue = false
        openCombinedBatchReview()
    }

    private func openCombinedBatchReview() {
        guard model.canCheck else { return }
        refreshRunningApps()
        if isAll {
            let targets = model.batchCandidates(in: .all).map(withLiveRunningStatus)
            guard !targets.isEmpty else { return }
            batchConfirmation = BatchReviewContext(
                primaryScope: .all,
                primaryTargets: targets,
                secondaryTargets: [],
                visibleIDs: nil,
                initiallyIncludeSecondary: false
            )
            return
        }
        let primary = model.batchCandidates(in: scope).map(withLiveRunningStatus)
        let secondary = (hasPackageManagers ? otherScope.map { model.batchCandidates(in: $0).map(withLiveRunningStatus) } : nil) ?? []
        guard !primary.isEmpty || !secondary.isEmpty else { return }
        batchConfirmation = BatchReviewContext(
            primaryScope: scope,
            primaryTargets: primary,
            secondaryTargets: secondary,
            visibleIDs: nil,
            initiallyIncludeSecondary: !secondary.isEmpty
        )
    }

    // MARK: - Hero Banner

    private func heroBanner(sections: [ResultSection]) -> some View {
        let batchCount = model.batchCandidates(in: scope).count
        let fraction = model.installingID != nil ? model.installProgress?.fractionCompleted : nil
        let showIndeterminateSpinner = model.isChecking || model.isEnablingStoreUpdates
            || activity == .runningScheduledUpdates || activity == .finalizingInstall
            || activity == .installingSelfUpdate
            || (model.installingID != nil && fraction == nil && model.activeBatchProgress == nil)

        return EvergreenHeroBanner(
            eyebrow: isAll ? "Apps, Packages & macOS" : (isPackages ? "Packages" : "Applications & macOS"),
            title: summary,
            subtitle: heroSubtitle,
            titleAccessibilityID: "\(accessibilityPrefix).summary",
            progress: model.installingID != nil ? model.activeBatchProgress : nil,
            progressFraction: fraction,
            isBusy: showIndeterminateSpinner,
            busyAccessibilityLabel: busyReason ?? "Working"
        ) {
            if model.installingID != nil {
                HStack(spacing: 10) {
                    if model.canStopAfterCurrent {
                        Button {
                            model.stopAfterCurrent()
                        } label: {
                            Label("Stop After Current", systemImage: "stop.circle")
                        }
                        .buttonStyle(HeroButtonStyle(prominent: false))
                        .accessibilityIdentifier("\(accessibilityPrefix).stopAfterCurrent")
                    }

                    Button {
                        model.cancelCurrentInstall()
                    } label: {
                        Label(model.isCancellingInstall ? "Cancelling…" : "Cancel", systemImage: "xmark.circle")
                    }
                    .buttonStyle(HeroButtonStyle(prominent: false))
                    .disabled(!model.canCancelInstall)
                    .help(model.isCancellingInstall ? "Cancelling current update…" : "Cancel current update")
                    .accessibilityIdentifier("\(accessibilityPrefix).cancelInstall")
                }
            } else if model.isEnablingStoreUpdates {
                HStack(spacing: 10) {
                    Button {} label: {
                        Label("Enabling…", systemImage: "hourglass")
                    }
                    .buttonStyle(HeroButtonStyle(prominent: false))
                    .disabled(true)
                    .help(busyReason ?? "")

                    Button {} label: {
                        Label(batchCount > 0 ? "Update All (\(batchCount))…" : "Update All…",
                              systemImage: "arrow.down.circle.fill")
                    }
                    .buttonStyle(HeroButtonStyle(prominent: true))
                    .disabled(true)
                    .help(busyReason ?? "")
                    .accessibilityIdentifier("\(accessibilityPrefix).updateAll")
                }
            } else if model.isChecking {
                HStack(spacing: 10) {
                    Button {
                        model.cancelCheck()
                    } label: {
                        Label(model.isCancellingCheck ? "Stopping…" : "Cancel Check", systemImage: "xmark.circle")
                    }
                    .buttonStyle(HeroButtonStyle(prominent: false))
                    .disabled(!model.canCancelCheck)
                    .help(model.isCancellingCheck ? (busyReason ?? "") : "Stop checking for updates")
                    .accessibilityIdentifier("\(accessibilityPrefix).cancelCheck")

                    Button {} label: {
                        Label(batchCount > 0 ? "Update All (\(batchCount))…" : "Update All…",
                              systemImage: "arrow.down.circle.fill")
                    }
                    .buttonStyle(HeroButtonStyle(prominent: true))
                    .disabled(true)
                    .help(busyReason ?? "")
                    .accessibilityIdentifier("\(accessibilityPrefix).updateAll")
                }
            } else {
                HStack(spacing: 10) {
                    Button {
                        Task { await model.check() }
                    } label: {
                        Label("Check for Updates", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(HeroButtonStyle(prominent: false))
                    .disabled(!model.canCheck)
                    .help(!model.canCheck ? (busyReason ?? "") : "Check for updates")
                    .accessibilityIdentifier("\(accessibilityPrefix).check")

                    Button {
                        let targets = model.batchCandidates(in: scope).map(withLiveRunningStatus)
                        guard !targets.isEmpty else { return }
                        let secondary = (hasPackageManagers ? otherScope.map { model.batchCandidates(in: $0).map(withLiveRunningStatus) } : nil) ?? []
                        let visibleIDs = search.isEmpty ? nil : Set(sections.flatMap { $0.rows.map(\.item.id) })
                        batchConfirmation = BatchReviewContext(
                            primaryScope: scope,
                            primaryTargets: targets,
                            secondaryTargets: secondary,
                            visibleIDs: visibleIDs,
                            initiallyIncludeSecondary: false
                        )
                    } label: {
                        Label(batchCount > 0 ? "Update All (\(batchCount))…" : "Update All…",
                              systemImage: "arrow.down.circle.fill")
                    }
                    .buttonStyle(HeroButtonStyle(prominent: true))
                    .disabled(!model.canCheck || batchCount == 0)
                    .help(!model.canCheck ? (busyReason ?? "") : "")
                    .accessibilityIdentifier("\(accessibilityPrefix).updateAll")
                }
            }
        } footer: {
            if !scopedItems.isEmpty {
                filterStrip
            }
        }
    }

    @ViewBuilder
    private var filterStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            EvergreenGlassGroup(spacing: 8) {
                HStack(spacing: 8) {
                    if isAll {
                        let items = scopedItems
                        let updates = model.updateCount(in: .all)
                        let appCount = items.count { $0.package == nil }
                        let packageCount = items.count { $0.package != nil }
                        let store = items.count(where: \.isMacAppStoreApp)
                        let current = items.count { $0.status == .current && ($0.path != nil || $0.package != nil) }
                        let manual = items.count { isManualRelease($0) || isManualOrOther($0) || ($0.package != nil && $0.status == .excluded) }

                        HeroFilterChip(title: "All", count: items.count, isSelected: filter == .all) { filter = .all }
                        if updates > 0 {
                            HeroFilterChip(title: "Updates", count: updates, isSelected: filter == .updates) { filter = .updates }
                        }
                        HeroFilterChip(title: "Apps", count: appCount, isSelected: filter == .apps) { filter = .apps }
                        if packageCount > 0 {
                            HeroFilterChip(title: "Packages", count: packageCount, isSelected: filter == .packages) { filter = .packages }
                        }
                        if store > 0 {
                            HeroFilterChip(title: "App Store", count: store, isSelected: filter == .appStore) { filter = .appStore }
                        }
                        if current > 0 {
                            HeroFilterChip(title: "Up to date", count: current, isSelected: filter == .current) { filter = .current }
                        }
                        if manual > 0 {
                            HeroFilterChip(title: "Manual", count: manual, isSelected: filter == .manual) { filter = .manual }
                        }
                    } else if isPackages {
                        let items = scopedItems
                        let updates = items.count { $0.status == .available || $0.status == .newerRelease }
                        let managers = Dictionary(grouping: items.compactMap(\.package?.manager), by: { $0 })
                        let current = items.count { $0.status == .current }

                        HeroFilterChip(title: "All", count: items.count, isSelected: filter == .all) { filter = .all }
                        if updates > 0 {
                            HeroFilterChip(title: "Updates", count: updates, isSelected: filter == .updates) { filter = .updates }
                        }
                        if managers.count > 1 {
                            ForEach(PackageManagerID.allCases.filter { managers[$0] != nil }, id: \.self) { manager in
                                HeroFilterChip(title: manager.title, count: managers[manager]?.count,
                                               isSelected: filter == .manager(manager)) { filter = .manager(manager) }
                            }
                        }
                        if current > 0 {
                            HeroFilterChip(title: "Up to date", count: current, isSelected: filter == .current) { filter = .current }
                        }
                    } else {
                        let items = scopedItems
                        let updates = model.updateCount(in: .software)
                        let store = items.count(where: \.isMacAppStoreApp)
                        let current = items.count { $0.path != nil && $0.status == .current }
                        let manual = items.count { isManualRelease($0) || isManualOrOther($0) }

                        HeroFilterChip(title: "All", count: items.count, isSelected: filter == .all) { filter = .all }
                        if updates > 0 {
                            HeroFilterChip(title: "Updates", count: updates, isSelected: filter == .updates) { filter = .updates }
                        }
                        if store > 0 {
                            HeroFilterChip(title: "App Store", count: store, isSelected: filter == .appStore) { filter = .appStore }
                        }
                        if current > 0 {
                            HeroFilterChip(title: "Up to date", count: current, isSelected: filter == .current) { filter = .current }
                        }
                        if manual > 0 {
                            HeroFilterChip(title: "Manual", count: manual, isSelected: filter == .manual) { filter = .manual }
                        }
                    }
                }
            }
        }
    }

    private var heroSubtitle: String? {
        if let installingID = model.installingID {
            let name = model.items.first(where: { $0.id == installingID })?.name
            let phase = model.installProgress?.summary ?? "Updating…"
            let stopNote = if model.isCancellingInstall {
                " · Cancelling…"
            } else if model.isStoppingAfterCurrent {
                " · Stopping after current"
            } else {
                ""
            }
            if !isAll, let active = model.installingScope, active != scope {
                let prefix = active == .packages ? "Package update in progress" : "App update in progress"
                if let name { return "\(prefix): \(name) · \(phase)\(stopNote)" }
                return "\(prefix) · \(phase)\(stopNote)"
            }
            if let name { return "\(name) · \(phase)\(stopNote)" }
            return "\(phase)\(stopNote)"
        }
        if model.isEnablingStoreUpdates {
            return "Updating settings and refreshing App Store updates…"
        }
        if model.isFinalizingInstall {
            return "Refreshing update status and history…"
        }
        if activity == .runningScheduledUpdates {
            return "Scheduled updates are currently running…"
        }
        if activity == .installingSelfUpdate {
            return "Evergreen is installing its own update…"
        }
        if model.isChecking {
            if model.isCancellingCheck { return "Stopping update check…" }
            if isAll { return "Checking installed apps, packages, and macOS…" }
            return isPackages ? "Checking installed packages…" : "Checking installed apps, catalogs, and macOS…"
        }
        if let checkedAt = model.checkedAt {
            if isAll {
                let apps = model.updateCount(in: .software)
                let packages = model.updateCount(in: .packages)
                if apps > 0 && packages > 0 {
                    return "\(apps) \(apps == 1 ? "app" : "apps") · \(packages) \(packages == 1 ? "package" : "packages") · Last checked \(checkedAt.relativeDescription)"
                }
            }
            return "Last checked \(checkedAt.relativeDescription)"
        }
        if isAll { return "Check for updates to apps, packages, and macOS." }
        return isPackages ? "Check for updates to packages from Homebrew, npm, and other package managers." : "Check for updates to apps and macOS."
    }

    private var summary: String {
        if model.installingID != nil {
            if let progress = model.activeBatchProgress, isAll || model.installingScope == scope {
                return "Updating \(progress.current) of \(progress.total)…"
            }
            if !isAll, let active = model.installingScope, active != scope {
                return active == .packages ? "Package update in progress…" : "App update in progress…"
            }
            return model.installingScope == .packages ? "Updating package…" : "Updating app…"
        }
        if model.isEnablingStoreUpdates { return "Enabling App Store updates…" }
        if model.isFinalizingInstall { return "Finishing update…" }
        if activity == .runningScheduledUpdates { return "Running scheduled updates…" }
        if activity == .installingSelfUpdate { return "Updating Evergreen…" }
        if model.isChecking { return model.isCancellingCheck ? "Stopping check…" : "Checking for updates…" }
        if model.state.isLoading { return isPackages ? "Finding packages…" : "Reading installed software…" }
        if model.checkedAt != nil {
            let count = model.updateCount(in: scope)
            if count == 1 { return "1 update ready" }
            if count > 1 { return "\(count) updates ready" }
            if scopedItems.contains(where: { $0.status == .failed || $0.status == .inconclusive || $0.status == .readyToCheck }) {
                return "Some updates couldn’t be checked"
            }
            if scopedItems.contains(where: { $0.status == .newerRelease || $0.status == .checkInApp || $0.status == .openUpdater }) {
                return "Some updates need a manual check"
            }
            if scopedItems.contains(where: { $0.status == .managedElsewhere }) { return "No updates found for checked items" }
            return isPackages ? "All packages are up to date" : "Everything is up to date"
        }
        if isAll { return "All Updates" }
        return isPackages ? "Package Updates" : "Software Updates"
    }

    // MARK: - Section Grouping

    private func isReadyToUpdate(_ item: UpdateItem) -> Bool {
        item.path != nil
            && (item.status == .available || item.status == .newerRelease)
            && (item.action == .install || item.action == .enableStoreUpdates)
    }

    private func isUpdaterCheck(_ item: UpdateItem) -> Bool {
        item.path != nil && !item.isMacAppStoreApp && item.status == .openUpdater && item.action == .install
    }

    private func isManualRelease(_ item: UpdateItem) -> Bool {
        item.path != nil
            && (item.status == .available || item.status == .newerRelease)
            && item.action != .install && item.action != .enableStoreUpdates
    }

    private func isManualOrOther(_ item: UpdateItem) -> Bool {
        guard item.path != nil, item.status != .managedElsewhere else { return false }
        if item.isMacAppStoreApp {
            return item.status != .available && item.status != .newerRelease && item.status != .current
        }
        return !isReadyToUpdate(item) && !isUpdaterCheck(item) && !isManualRelease(item) && item.status != .current
    }

    private var allSections: [ResultSection] {
        let software = scopedItems.filter { $0.package == nil }
        let packages = scopedItems.filter { $0.package != nil }

        let readyApps = software.filter(isReadyToUpdate).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let packagesAvailable = packages.filter { $0.status == .available || $0.status == .newerRelease }
        let updaters = software.filter(isUpdaterCheck)
        let manualReleases = software.filter(isManualRelease)
        let systemItems = software.filter { $0.path == nil }
        let allStore = software.filter(\.isMacAppStoreApp)
        let otherStore = allStore.filter { !isReadyToUpdate($0) }
        let currentApps = software.filter { $0.path != nil && !$0.isMacAppStoreApp && $0.status == .current }
        let packagesCurrent = packages.filter { $0.status == .current }
        let packagesExcluded = packages.filter { $0.status == .excluded }
        let packagesOther = packages.filter {
            $0.status != .available && $0.status != .newerRelease && $0.status != .excluded && $0.status != .current
        }
        let otherApps = software.filter { !$0.isMacAppStoreApp && isManualOrOther($0) }
        let hasPending = !readyApps.isEmpty || !packagesAvailable.isEmpty || !updaters.isEmpty || !manualReleases.isEmpty

        switch filter {
        case .updates:
            return [
                makeSection("Apps ready to update", items: readyApps, defaultExpanded: true, showSourceBadges: true),
                makeSection("Package updates available", items: packagesAvailable, defaultExpanded: true),
                makeSection("Check via app updater", subtitle: "Runs the vendor’s native updater",
                            items: updaters, defaultExpanded: true),
                makeSection("Manual releases", items: manualReleases, defaultExpanded: true, showSourceBadges: true),
                makeSection("System", items: systemItems.filter { $0.status == .available }, defaultExpanded: true,
                            headerAction: ("Open System Settings", model.openSystemSettings)),
            ]
        case .apps:
            return makeSoftwareSections(from: software, filter: .all)
        case .packages:
            return makePackageSections(from: packages, filter: .all)
        case .appStore:
            let sorted = allStore.filter { $0.status == .available || $0.status == .newerRelease }
                + allStore.filter { $0.status != .available && $0.status != .newerRelease }
            return [
                makeSection("Mac App Store", items: sorted, defaultExpanded: true,
                            headerAction: ("Open App Store", model.openAppStore)),
            ]
        case .current:
            let allCurrentApps = software.filter { $0.path != nil && $0.status == .current }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            return [
                makeSection("Up to date · Apps", items: allCurrentApps, defaultExpanded: true, showSourceBadges: true),
                makeSection("Up to date · Packages", items: packagesCurrent, defaultExpanded: true),
            ]
        case .manual:
            return [
                makeSection("Manual releases", items: manualReleases, defaultExpanded: true, showSourceBadges: true),
                makeSection("Check in app & other", items: software.filter(isManualOrOther), defaultExpanded: true, showSourceBadges: true),
                makeSection("Pinned & other packages", items: packagesExcluded + packagesOther, defaultExpanded: true),
            ]
        default:
            var list: [ResultSection] = []
            list.append(makeSection("Apps ready to update", items: readyApps, defaultExpanded: true, showSourceBadges: true))
            list.append(makeSection("Package updates available", items: packagesAvailable, defaultExpanded: true))
            if !updaters.isEmpty {
                list.append(makeSection("Check via app updater", subtitle: "Runs each app’s built-in updater",
                                        items: updaters, defaultExpanded: true))
            }
            if !manualReleases.isEmpty {
                list.append(makeSection("Newer releases", items: manualReleases, defaultExpanded: true, showSourceBadges: true))
            }
            list.append(makeSection("System", items: systemItems,
                                    defaultExpanded: systemItems.contains { $0.status == .available } || !hasPending,
                                    headerAction: ("Open System Settings", model.openSystemSettings)))
            list.append(makeSection("Mac App Store", items: otherStore,
                                    defaultExpanded: otherStore.contains { $0.status == .available } || !hasPending,
                                    headerAction: ("Open App Store", model.openAppStore)))
            list.append(makeSection("Up to date", items: currentApps + packagesCurrent, defaultExpanded: !hasPending))
            list.append(makeSection("Managed separately", items: software.filter { $0.status == .managedElsewhere }, defaultExpanded: !hasPending))
            list.append(makeSection("Pinned & other", items: otherApps + packagesExcluded + packagesOther, defaultExpanded: !hasPending))
            return list
        }
    }

    private var packageSections: [ResultSection] {
        makePackageSections(from: scopedItems, filter: filter)
    }

    private func makePackageSections(from items: [UpdateItem], filter activeFilter: UpdatesFilter) -> [ResultSection] {
        let base = items.filter { item in
            if case .manager(let manager) = activeFilter { return item.package?.manager == manager }
            return true
        }
        let available = base.filter { $0.status == .available || $0.status == .newerRelease }
        let excluded = base.filter { $0.status == .excluded }
        let other = base.filter {
            $0.status != .available && $0.status != .newerRelease && $0.status != .excluded && $0.status != .current
        }
        let current = base.filter { $0.status == .current }
        let hasUpdates = !available.isEmpty

        switch activeFilter {
        case .updates:
            return [makeSection("Updates available", items: available, defaultExpanded: true)]
        case .current:
            return [makeSection("Up to date", items: current, defaultExpanded: true)]
        default:
            return [
                makeSection("Updates available", items: available, defaultExpanded: true),
                makeSection("Pinned and excluded", items: excluded, defaultExpanded: !hasUpdates),
                makeSection("Other packages", items: other, defaultExpanded: !hasUpdates),
                makeSection("Up to date", items: current, defaultExpanded: !hasUpdates),
            ]
        }
    }

    private var softwareSections: [ResultSection] {
        makeSoftwareSections(from: scopedItems, filter: filter)
    }

    private func makeSoftwareSections(from items: [UpdateItem], filter activeFilter: UpdatesFilter) -> [ResultSection] {
        let ready = items.filter(isReadyToUpdate).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let updaters = items.filter(isUpdaterCheck)
        let manualReleases = items.filter(isManualRelease)
        let systemItems = items.filter { $0.path == nil }
        let allStore = items.filter(\.isMacAppStoreApp)
        let otherStore = allStore.filter { !isReadyToUpdate($0) }
        let currentApps = items.filter { $0.path != nil && !$0.isMacAppStoreApp && $0.status == .current }
        let otherApps = items.filter { !$0.isMacAppStoreApp && isManualOrOther($0) }
        let hasPending = !ready.isEmpty || !updaters.isEmpty || !manualReleases.isEmpty

        switch activeFilter {
        case .updates:
            return [
                makeSection("Ready to update", items: ready, defaultExpanded: true, showSourceBadges: true),
                makeSection("Check via app updater", subtitle: "Runs the vendor’s native updater",
                            items: updaters, defaultExpanded: true),
                makeSection("Manual releases", items: manualReleases, defaultExpanded: true, showSourceBadges: true),
                makeSection("System", items: systemItems.filter { $0.status == .available }, defaultExpanded: true,
                            headerAction: ("Open System Settings", model.openSystemSettings)),
            ]
        case .appStore:
            let sorted = allStore.filter { $0.status == .available || $0.status == .newerRelease }
                + allStore.filter { $0.status != .available && $0.status != .newerRelease }
            return [
                makeSection("Mac App Store", items: sorted, defaultExpanded: true,
                            headerAction: ("Open App Store", model.openAppStore)),
            ]
        case .current:
            let allCurrent = items.filter { $0.path != nil && $0.status == .current }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            return [
                makeSection("Up to date", items: allCurrent, defaultExpanded: true, showSourceBadges: true),
            ]
        case .manual:
            return [
                makeSection("Manual releases", items: manualReleases, defaultExpanded: true, showSourceBadges: true),
                makeSection("Check in app & other", items: items.filter(isManualOrOther), defaultExpanded: true, showSourceBadges: true),
            ]
        default:
            var list: [ResultSection] = []
            list.append(makeSection("Ready to update", items: ready, defaultExpanded: true, showSourceBadges: true))
            if !updaters.isEmpty {
                list.append(makeSection("Check via app updater", subtitle: "Runs each app’s built-in updater",
                                        items: updaters, defaultExpanded: true))
            }
            if !manualReleases.isEmpty {
                list.append(makeSection("Newer releases", items: manualReleases, defaultExpanded: true, showSourceBadges: true))
            }
            list.append(makeSection("System", items: systemItems,
                                    defaultExpanded: systemItems.contains { $0.status == .available } || !hasPending,
                                    headerAction: ("Open System Settings", model.openSystemSettings)))
            list.append(makeSection("Mac App Store", items: otherStore,
                                    defaultExpanded: otherStore.contains { $0.status == .available } || !hasPending,
                                    headerAction: ("Open App Store", model.openAppStore)))
            list.append(makeSection("Up to date", items: currentApps, defaultExpanded: !hasPending))
            list.append(makeSection("Managed separately", items: items.filter { $0.status == .managedElsewhere }, defaultExpanded: !hasPending))
            list.append(makeSection("Check in app & other", items: otherApps, defaultExpanded: !hasPending))
            return list
        }
    }

    // MARK: - Section Rendering

    private func storeOptIn(for result: ResultSection) -> (action: () -> Void, isEnabled: Bool)? {
        guard !config.settings.directAppStoreUpdates,
              result.rows.contains(where: { $0.item.isMacAppStoreApp && $0.item.status == .available }) else { return nil }
        return ({ Task { await model.enableStoreUpdates() } }, model.canCheck && canEditConfig)
    }

    @ViewBuilder
    private func sectionView(_ result: ResultSection) -> some View {
        let copies = duplicatePaths
        let effectiveSearch = filter == .all ? search : "\(filter.key):\(search)"
        UpdateSectionCard(
            title: result.title,
            subtitle: result.subtitle,
            count: result.rows.count,
            defaults: UpdateSectionExpansion.Defaults(search: effectiveSearch, hasUpdates: result.defaultExpanded),
            headerAction: result.headerAction,
            enableStoreUpdates: storeOptIn(for: result),
            busyReason: busyReason
        ) {
            ForEach(Array(result.rows.enumerated()), id: \.element.item.id) { index, presentation in
                let item = presentation.item
                let current = withLiveRunningStatus(item)
                let exactWhitelist = current.bundleID.flatMap { config.exactEntry(for: $0) }
                let matchedByPattern = current.bundleID.map { Whitelist.matches(patterns: config.patterns, bundleID: $0) } ?? false
                if index > 0 {
                    Rectangle()
                        .fill(EvergreenTheme.rowDivider)
                        .frame(height: 0.5)
                        .padding(.leading, 64)
                }
                UpdateCardRow(
                    presentation: presentation,
                    isRunning: current.isRunning,
                    location: item.path.flatMap { copies.contains($0) ? $0 : nil },
                    showSourceBadge: result.showSourceBadges,
                    canActivate: model.canActivate(current),
                    canQueue: model.canQueue(current),
                    isAnotherInstalling: model.installingID != nil && model.installingID != current.id,
                    isQueued: model.isQueued(current.id),
                    isCancellingInstall: model.isCancellingInstall,
                    isStoppingBatch: model.isStoppingBatch,
                    busyReason: busyReason,
                    installProgress: presentation.isInstalling ? model.installProgress : nil,
                    failure: model.rowFailures[current.id],
                    isExpanded: expandedIDs.contains(current.id),
                    whitelistLabel: exactWhitelist != nil ? "Remove from Whitelist" : (matchedByPattern ? nil : "Add to Whitelist"),
                    canEditWhitelist: canEditConfig,
                    onToggleExpand: {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            if expandedIDs.contains(current.id) {
                                expandedIDs.remove(current.id)
                            } else {
                                expandedIDs.insert(current.id)
                            }
                        }
                    },
                    activate: {
                        if current.action == .install {
                            Task { await model.enqueue(current) }
                        } else if current.action == .enableStoreUpdates {
                            storeConfirmation = current
                        } else {
                            model.open(current)
                        }
                    },
                    onCancelInstall: { model.cancelCurrentInstall() },
                    onDequeue: { model.dequeue(current.id) },
                    onRetry: { Task { await model.enqueue(current) } },
                    onShowHistory: { model.showHistory() },
                    onOpenAppStore: { model.openAppStore() },
                    onDismissFailure: { model.dismissFailure(for: current.id) },
                    onToggleWhitelist: current.path != nil && current.bundleID != nil ? {
                        guard let id = current.bundleID else { return }
                        if let exact = exactWhitelist {
                            config.remove([exact.pattern], undoManager: undoManager)
                        } else if !matchedByPattern {
                            config.add(id, undoManager: undoManager)
                        }
                    } : nil,
                    onRevealInFinder: current.path.map { path in
                        { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
                    },
                    onCopyBundleID: current.bundleID.map { id in
                        {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(id, forType: .string)
                        }
                    },
                    onOpenRelease: current.repository.map { repo in
                        { NSWorkspace.shared.open(repo.releasesURL) }
                    }
                )
                .contextMenu { appActions(for: current) }
                .accessibilityIdentifier("\(accessibilityPrefix).row.\(item.bundleID ?? (item.package == nil ? "macos" : item.id))")
            }
        }
    }

    // MARK: - Helpers & Actions

    private func refreshRunningApps() {
        runningApps = UpdatesModel.liveRunningApps()
    }

    private func withLiveRunningStatus(_ item: UpdateItem) -> UpdateItem {
        UpdatesModel.withLiveRunningStatus(item, running: runningApps)
    }

    @ViewBuilder
    private func appActions(for item: UpdateItem) -> some View {
        if let path = item.path, let id = item.bundleID {
            if let exact = config.exactEntry(for: id) {
                Button("Remove from Whitelist") { config.remove([exact.pattern], undoManager: undoManager) }
                    .disabled(!canEditConfig)
            } else if !Whitelist.matches(patterns: config.patterns, bundleID: id) {
                Button("Add to Whitelist") { config.add(id, undoManager: undoManager) }
                    .disabled(!canEditConfig)
            }
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            }
            Button("Copy Bundle ID") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(id, forType: .string)
            }
        }
    }
}

// MARK: - Updated This Session Card

private struct RecentUpdatesCard: View {
    let entries: [UpdatesModel.RecentUpdate]
    let clear: () -> Void
    @State private var isExpanded = true

    var body: some View {
        EvergreenCard {
            HStack(spacing: 10) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) { isExpanded.toggle() }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 12)
                            .accessibilityHidden(true)
                        Image(systemName: "checkmark.seal.fill")
                            .font(.callout)
                            .foregroundStyle(EvergreenTheme.accent)
                            .accessibilityHidden(true)
                        Text("Updated this session")
                            .font(.subheadline.weight(.semibold))
                        Text("\(entries.count)")
                            .font(.caption2.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(EvergreenTheme.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(EvergreenTheme.accent.opacity(0.13), in: Capsule())
                        Spacer(minLength: 8)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button("Clear", action: clear)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)

            if isExpanded {
                Rectangle()
                    .fill(EvergreenTheme.rowDivider)
                    .frame(height: 0.75)
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                    if index > 0 {
                        Rectangle()
                            .fill(EvergreenTheme.rowDivider)
                            .frame(height: 0.5)
                            .padding(.leading, 64)
                    }
                    HStack(spacing: 14) {
                        if let path = entry.path {
                            AppIconView(path: path, size: 32)
                        } else {
                            Image(systemName: entry.package?.symbolName ?? "shippingbox")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(EvergreenTheme.accent)
                                .frame(width: 32, height: 32)
                                .background(EvergreenTheme.accent.opacity(0.11),
                                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .accessibilityHidden(true)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.name)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                            VersionDiffView(
                                installed: entry.fromVersion,
                                offered: entry.toVersion != entry.fromVersion ? entry.toVersion : nil,
                                prefix: entry.package?.kindTitle
                            )
                        }
                        Spacer(minLength: 8)
                        HStack(spacing: 5) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption.weight(.semibold))
                                .accessibilityHidden(true)
                            Text("Updated")
                                .font(.caption.weight(.medium))
                        }
                        .foregroundStyle(EvergreenTheme.accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(EvergreenTheme.accent.opacity(0.11), in: Capsule())
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                }
            }
        }
        .accessibilityIdentifier("updates.recentSession")
    }
}

// MARK: - Section Card

private struct UpdateSectionCard<Rows: View>: View {
    let title: String
    let subtitle: String?
    let count: Int
    let defaults: UpdateSectionExpansion.Defaults
    let headerAction: (title: String, run: () -> Void)?
    let enableStoreUpdates: (action: () -> Void, isEnabled: Bool)?
    var busyReason: String? = nil
    @ViewBuilder let rows: () -> Rows
    @State private var expansion = UpdateSectionExpansion()

    private var isExpanded: Bool { expansion.isExpanded(defaults) }

    var body: some View {
        EvergreenCard {
            HStack(spacing: 10) {
                if count > 0 {
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            expansion.override = !isExpanded
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.secondary)
                                .frame(width: 12)
                                .accessibilityHidden(true)
                            Text(title)
                                .font(.subheadline.weight(.semibold))
                            Text("\(count)")
                                .font(.caption2.weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(.primary.opacity(0.07), in: Capsule())
                            if let subtitle {
                                Text("· \(subtitle)")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 8)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
                } else {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 8)
                }

                if let enableStoreUpdates {
                    Button("Enable In-App Updates", action: enableStoreUpdates.action)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(!enableStoreUpdates.isEnabled)
                        .help(!enableStoreUpdates.isEnabled ? (busyReason ?? "") : "")
                }
                if let headerAction {
                    Button(headerAction.title, action: headerAction.run)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)

            if count > 0 && isExpanded {
                Rectangle()
                    .fill(EvergreenTheme.rowDivider)
                    .frame(height: 0.75)
                rows()
            }
        }
        .onChange(of: defaults) { old, new in
            expansion.defaultsChanged(from: old, to: new)
        }
    }
}

// MARK: - App & Package Row

private struct UpdateCardRow: View {
    let presentation: UpdateRowPresentation
    let isRunning: Bool
    let location: String?
    let showSourceBadge: Bool
    let canActivate: Bool
    let canQueue: Bool
    let isAnotherInstalling: Bool
    let isQueued: Bool
    let isCancellingInstall: Bool
    let isStoppingBatch: Bool
    let busyReason: String?
    let installProgress: InstallProgress?
    let failure: UpdatesModel.RowFailure?
    let isExpanded: Bool
    let whitelistLabel: String?
    let canEditWhitelist: Bool
    let onToggleExpand: () -> Void
    let activate: () -> Void
    let onCancelInstall: () -> Void
    let onDequeue: () -> Void
    let onRetry: () -> Void
    let onShowHistory: () -> Void
    let onOpenAppStore: () -> Void
    let onDismissFailure: () -> Void
    let onToggleWhitelist: (() -> Void)?
    let onRevealInFinder: (() -> Void)?
    let onCopyBundleID: (() -> Void)?
    let onOpenRelease: (() -> Void)?

    private var item: UpdateItem { presentation.item }
    private var isDirectUpgrade: Bool {
        (item.status == .available || item.status == .newerRelease)
            && (item.action == .install || item.action == .enableStoreUpdates)
    }

    private var hasDetails: Bool {
        !item.sourceLabel.isEmpty || item.bundleID != nil || item.path != nil || !item.detail.isEmpty || onOpenRelease != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                Button(action: { if hasDetails { onToggleExpand() } }) {
                    HStack(spacing: 14) {
                        leadingIcon

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 7) {
                                Text(item.name)
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                if showSourceBadge && item.isMacAppStoreApp {
                                    MicroBadge(title: "App Store", tint: .secondary)
                                }
                                if item.status == .excluded {
                                    MicroBadge(title: item.package != nil ? "Pinned" : "Whitelisted", tint: .secondary)
                                }
                            }

                            VersionDiffView(
                                installed: item.installedVersion,
                                offered: (item.status == .available || item.status == .newerRelease) ? item.offeredVersion : nil,
                                prefix: item.path == nil ? item.package?.kindTitle : nil
                            )

                            if let location {
                                Text((location as NSString).abbreviatingWithTildeInPath)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(location)
                            }

                            if !item.detail.isEmpty && !isDirectUpgrade {
                                Text(item.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 8)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                trailingControls
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .hoverRowHighlight()

            if let failure {
                inlineFailureBanner(failure)
                    .padding(.leading, 64)
                    .padding(.trailing, 16)
                    .padding(.bottom, 10)
            }

            if isExpanded && hasDetails {
                inlineDetailsDrawer
                    .padding(.leading, 64)
                    .padding(.trailing, 16)
                    .padding(.bottom, 12)
            }
        }
    }

    @ViewBuilder
    private func inlineFailureBanner(_ failure: UpdatesModel.RowFailure) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.orange)
                .padding(.top, 2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(failure.message)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    if item.action == .install {
                        Button("Retry", action: onRetry)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(!canQueue)
                    }
                    if failure.recommendsHistory {
                        Button("Show History", action: onShowHistory)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                    if failure.offersAppStore {
                        Button("Open App Store", action: onOpenAppStore)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
            }
            Spacer(minLength: 4)
            Button(action: onDismissFailure) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Dismiss error")
            .accessibilityLabel("Dismiss error")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.24), lineWidth: 0.75)
        )
    }

    @ViewBuilder
    private var inlineDetailsDrawer: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                if !item.sourceLabel.isEmpty {
                    detailField("Source", value: item.sourceLabel)
                }
                if let bundleID = item.bundleID {
                    detailField("Bundle ID", value: bundleID, monospaced: true)
                }
                if let path = item.path {
                    detailField("Location", value: (path as NSString).abbreviatingWithTildeInPath, help: path)
                }
                if let pkg = item.package {
                    detailField("Package", value: pkg.name, monospaced: true)
                    detailField("Installed with", value: pkg.kind == .global ? pkg.manager.title : "Homebrew (\(pkg.kindTitle.lowercased()))")
                }
                if !item.detail.isEmpty && isDirectUpgrade {
                    detailField("Notes", value: item.detail)
                }
            }

            if onToggleWhitelist != nil || onRevealInFinder != nil || onCopyBundleID != nil || onOpenRelease != nil {
                HStack(spacing: 8) {
                    if let label = whitelistLabel, let onToggleWhitelist {
                        Button(label, action: onToggleWhitelist)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(!canEditWhitelist)
                            .help(!canEditWhitelist ? (busyReason ?? "") : "")
                    }
                    if let onRevealInFinder {
                        Button("Show in Finder", action: onRevealInFinder)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                    if let onCopyBundleID {
                        Button("Copy Bundle ID", action: onCopyBundleID)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                    if let onOpenRelease {
                        Button("View Releases", action: onOpenRelease)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(EvergreenTheme.rowDivider, lineWidth: 0.75)
        )
    }

    private func detailField(_ label: String, value: String, monospaced: Bool = false, help: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(width: 68, alignment: .leading)
            Text(value)
                .font(monospaced ? .caption.monospaced() : .caption)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(help ?? value)
        }
    }

    @ViewBuilder
    private var leadingIcon: some View {
        if let path = item.path {
            ZStack(alignment: .bottomTrailing) {
                AppIconView(path: path, size: 36)
                if isRunning {
                    Circle()
                        .fill(EvergreenTheme.accent)
                        .frame(width: 9, height: 9)
                        .overlay(Circle().stroke(EvergreenTheme.canvasBackground, lineWidth: 1.5))
                        .offset(x: 1, y: 1)
                        .help("Running")
                        .accessibilityLabel("Running")
                }
            }
            .frame(width: 36, height: 36)
        } else {
            let symbol = item.package?.symbolName ?? "laptopcomputer"
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(isDirectUpgrade ? EvergreenTheme.accent : .secondary)
                .frame(width: 36, height: 36)
                .background((isDirectUpgrade ? EvergreenTheme.accent.opacity(0.11) : Color.primary.opacity(0.06)),
                            in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var trailingControls: some View {
        HStack(spacing: 10) {
            if presentation.isInstalling {
                HStack(spacing: 8) {
                    if isCancellingInstall {
                        ProgressView().controlSize(.small)
                        Text("Cancelling…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else if let fraction = installProgress?.fractionCompleted {
                        VStack(alignment: .trailing, spacing: 3) {
                            Text(installProgress?.summary ?? "Downloading…")
                                .font(.caption.weight(.medium))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                            ProgressView(value: min(max(fraction, 0), 1))
                                .progressViewStyle(.linear)
                                .tint(EvergreenTheme.accent)
                                .frame(width: 110)
                        }
                    } else {
                        ProgressView().controlSize(.small)
                        Text(installProgress?.summary ?? "Updating…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Button(action: onCancelInstall) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.body)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(isCancellingInstall)
                    .opacity(isCancellingInstall ? 0.45 : 1)
                    .help(isCancellingInstall ? "Cancelling update…" : "Cancel update")
                    .accessibilityLabel("Cancel update for \(item.name)")
                }
            } else if isQueued {
                HStack(spacing: 5) {
                    Image(systemName: "clock.fill")
                        .font(.caption2.weight(.semibold))
                        .accessibilityHidden(true)
                    Text("Queued")
                        .font(.caption.weight(.medium))
                    Button(action: onDequeue) {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                    }
                    .buttonStyle(.plain)
                    .disabled(isStoppingBatch)
                    .opacity(isStoppingBatch ? 0.45 : 1)
                    .help("Remove from queue")
                    .accessibilityLabel("Remove \(item.name) from queue")
                }
                .foregroundStyle(EvergreenTheme.accent)
                .padding(.horizontal, 9)
                .padding(.vertical, 4.5)
                .background(EvergreenTheme.accent.opacity(0.11), in: Capsule())
            } else if isDirectUpgrade, let title = presentation.actionTitle {
                let buttonTitle = (item.action == .install && isAnotherInstalling) ? "Queue" : title
                Button(action: activate) {
                    Text(buttonTitle)
                        .frame(minWidth: 68)
                }
                .buttonStyle(RowPrimaryButtonStyle())
                .disabled(!canActivate)
                .help(!canActivate ? (busyReason ?? "") : "")
                .accessibilityLabel("\(buttonTitle) for \(item.name)")
            } else {
                if shouldShowStatusChip {
                    statusChip
                }
                if let title = presentation.actionTitle {
                    let buttonTitle = (item.action == .install && isAnotherInstalling) ? "Queue" : title
                    Button(action: activate) {
                        Text(buttonTitle)
                            .lineLimit(1)
                            .frame(minWidth: 84)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(!canActivate)
                    .help(!canActivate ? (busyReason ?? "") : "")
                    .accessibilityLabel("\(buttonTitle) for \(item.name)")
                }
            }
        }
    }

    private var shouldShowStatusChip: Bool {
        switch item.status {
        case .current, .failed, .inconclusive, .readyToCheck: true
        case .available, .newerRelease: !isDirectUpgrade
        case .openUpdater: item.isMacAppStoreApp
        case .checkInApp, .managedElsewhere, .excluded: false
        }
    }

    private var statusChip: some View {
        HStack(spacing: 5) {
            Image(systemName: statusSymbol)
                .font(.caption.weight(.semibold))
                .accessibilityHidden(true)
            Text(presentation.statusTitle)
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
        .foregroundStyle(statusColor)
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(statusColor.opacity(0.10), in: Capsule())
    }

    private var statusSymbol: String {
        switch item.status {
        case .available, .newerRelease: "arrow.down.circle.fill"
        case .current: "checkmark.circle.fill"
        case .checkInApp, .managedElsewhere, .openUpdater: "arrow.up.right.circle"
        case .failed: "exclamationmark.triangle.fill"
        case .excluded: "minus.circle"
        case .readyToCheck, .inconclusive: "circle.dashed"
        }
    }

    private var statusColor: Color {
        switch item.status {
        case .available, .newerRelease: EvergreenTheme.accent
        case .current: EvergreenTheme.accent.opacity(0.85)
        case .failed: .orange
        default: .secondary
        }
    }
}

private struct MicroBadge: View {
    let title: String
    var tint: Color = .secondary

    var body: some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(tint.opacity(0.11), in: Capsule())
    }
}

// MARK: - Batch Confirmation Sheet

private struct UpdateBatchReview: View {
    let model: UpdatesModel
    let busyReason: String?
    let primaryScope: UpdatesModel.Scope
    let primaryTargets: [UpdateItem]
    let secondaryTargets: [UpdateItem]
    let visibleIDs: Set<String>?
    @Environment(\.dismiss) private var dismiss
    @State private var includeSecondary: Bool
    @State private var skipRunning = false
    @State private var excludedIDs: Set<String> = []
    @State private var submissionError: String?

    init(
        model: UpdatesModel,
        busyReason: String?,
        primaryScope: UpdatesModel.Scope,
        primaryTargets: [UpdateItem],
        secondaryTargets: [UpdateItem],
        visibleIDs: Set<String>?,
        initiallyIncludeSecondary: Bool
    ) {
        self.model = model
        self.busyReason = busyReason
        self.primaryScope = primaryScope
        self.primaryTargets = primaryTargets
        self.secondaryTargets = secondaryTargets
        self.visibleIDs = visibleIDs
        _includeSecondary = State(initialValue: initiallyIncludeSecondary)
    }

    private var activeTargets: [UpdateItem] {
        primaryTargets + (includeSecondary ? secondaryTargets : [])
    }

    private var preview: UpdateBatchPreview {
        UpdateBatchPreview(targets: activeTargets, visibleIDs: includeSecondary ? nil : visibleIDs)
    }

    private var targetsByID: [String: UpdateItem] {
        Dictionary(uniqueKeysWithValues: activeTargets.map { ($0.id, $0) })
    }

    private var selectedTargets: [UpdateItem] {
        activeTargets.filter { !excludedIDs.contains($0.id) && (!skipRunning || !$0.isRunning) }
    }

    private var runningCount: Int {
        activeTargets.count(where: \.isRunning)
    }

    private var hasMixedActiveScopes: Bool {
        activeTargets.contains { $0.package == nil } && activeTargets.contains { $0.package != nil }
    }

    private var hasMixedScopes: Bool {
        let hasApps = selectedTargets.contains { $0.package == nil }
        let hasPackages = selectedTargets.contains { $0.package != nil }
        return hasApps && hasPackages
    }

    private var reviewTitle: String {
        let count = selectedTargets.count
        if count == 0 { return "Select updates to install" }
        if hasMixedScopes {
            return count == 1 ? "Update 1 item?" : "Update \(count) items?"
        }
        let onlyPackages = selectedTargets.allSatisfy { $0.package != nil }
        let noun = onlyPackages ? "package" : "app"
        return count == 1 ? "Update 1 \(noun)?" : "Update \(count) \(noun)s?"
    }

    private var warningText: String {
        let hasRunning = selectedTargets.contains(where: \.isRunning)
        let hasStore = selectedTargets.contains(where: \.isMacAppStoreApp)
        if !hasRunning {
            let base = "Evergreen updates selected items one at a time."
            return hasStore ? base + " macOS may ask for administrator approval." : base
        }
        let base = "Save your work first. Evergreen updates items one at a time and may close and reopen running apps."
        return hasStore ? base + " macOS may ask for administrator approval." : base
    }

    private var searchNotice: String? {
        guard preview.outsideSearchCount > 0 else { return nil }
        let item = primaryScope == .all ? "item" : (primaryScope == .packages ? "package" : "app")
        let count = preview.outsideSearchCount
        return "Includes \(count) \(count == 1 ? item : item + "s") outside the current search."
    }

    private var secondaryLabel: String {
        let noun = primaryScope == .packages ? "app" : "package"
        return "Include \(secondaryTargets.count) \(noun) \(secondaryTargets.count == 1 ? "update" : "updates")"
    }

    private var allEligibleSelected: Bool {
        let eligible = activeTargets.filter { !skipRunning || !$0.isRunning }
        return !eligible.isEmpty && eligible.allSatisfy { !excludedIDs.contains($0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                Text(reviewTitle)
                    .font(.system(.title3, design: .serif))
                    .accessibilityAddTraits(.isHeader)
                Text(warningText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let searchNotice {
                Label(searchNotice, systemImage: "line.3.horizontal.decrease.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("updateBatchReview.searchNotice")
            }

            // Selection & scope controls
            HStack(spacing: 12) {
                Button(allEligibleSelected ? "Deselect All" : "Select All") {
                    if allEligibleSelected {
                        excludedIDs = Set(activeTargets.map(\.id))
                    } else {
                        excludedIDs.removeAll()
                    }
                }
                .buttonStyle(.link)
                .font(.caption.weight(.medium))

                Spacer()

                if runningCount > 0 {
                    Toggle("Skip running (\(runningCount))", isOn: $skipRunning)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                }
            }

            if !secondaryTargets.isEmpty {
                Toggle(secondaryLabel, isOn: $includeSecondary)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(.callout)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(EvergreenTheme.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            EvergreenCard {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(preview.rows.enumerated()), id: \.element.id) { index, row in
                            if index > 0 {
                                Rectangle().fill(EvergreenTheme.rowDivider).frame(height: 0.5).padding(.leading, 48)
                            }
                            let target = targetsByID[row.id]
                            let skippedByRunning = skipRunning && (target?.isRunning == true)
                            let isChecked = !skippedByRunning && !excludedIDs.contains(row.id)

                            Button {
                                guard !skippedByRunning else { return }
                                if excludedIDs.contains(row.id) {
                                    excludedIDs.remove(row.id)
                                } else {
                                    excludedIDs.insert(row.id)
                                }
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                                        .font(.body)
                                        .foregroundStyle(isChecked ? EvergreenTheme.accent : .secondary)
                                        .accessibilityHidden(true)

                                    if let path = target?.path {
                                        ZStack(alignment: .bottomTrailing) {
                                            AppIconView(path: path, size: 26)
                                            if target?.isRunning == true {
                                                Circle()
                                                    .fill(EvergreenTheme.accent)
                                                    .frame(width: 7, height: 7)
                                                    .overlay(Circle().stroke(EvergreenTheme.cardBackground, lineWidth: 1))
                                                    .offset(x: 1, y: 1)
                                            }
                                        }
                                    } else {
                                        Image(systemName: target?.package?.symbolName ?? "shippingbox")
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(.secondary)
                                            .frame(width: 26, height: 26)
                                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                                    }

                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(row.name)
                                                .font(.callout.weight(.medium))
                                                .foregroundStyle(.primary)
                                            if hasMixedActiveScopes {
                                                MicroBadge(title: target?.package?.kindTitle ?? "App", tint: .secondary)
                                            }
                                        }
                                        if let target {
                                            VersionDiffView(
                                                installed: target.installedVersion,
                                                offered: target.offeredVersion,
                                                prefix: row.packageKindLabel
                                            )
                                        }
                                        if let location = row.location {
                                            Text((location as NSString).abbreviatingWithTildeInPath)
                                                .font(.caption2)
                                                .foregroundStyle(.tertiary)
                                        }
                                    }
                                    Spacer()
                                    if skippedByRunning {
                                        MicroBadge(title: "Running · skipped", tint: .orange)
                                    } else if row.isOutsideSearch {
                                        MicroBadge(title: "Outside search", tint: .secondary)
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .contentShape(Rectangle())
                                .opacity(skippedByRunning ? 0.5 : 1)
                            }
                            .buttonStyle(.plain)
                            .accessibilityElement(children: .combine)
                            .accessibilityValue(isChecked ? "Selected" : "Not selected")
                        }
                    }
                }
                .frame(height: 250)
                .accessibilityLabel("Updates to install")
            }

            if !model.canCheck {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(busyReason ?? "Wait for the current activity to finish.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if let submissionError {
                Label(submissionError, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Text("\(selectedTargets.count) of \(activeTargets.count) selected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(selectedTargets.count == activeTargets.count ? "Update All (\(selectedTargets.count))" : "Update \(selectedTargets.count)") {
                    let chosen = selectedTargets
                    if model.startInstallSelection(chosen) {
                        dismiss()
                    } else {
                        submissionError = busyReason ?? "Selected updates are no longer available to install."
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedTargets.isEmpty || !model.canCheck)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 510)
    }
}

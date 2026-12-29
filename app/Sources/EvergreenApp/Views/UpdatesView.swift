import AppKit
import Combine
import EvergreenKit
import SwiftUI

struct UpdatesView: View {
    let model: UpdatesModel
    let config: ConfigModel
    let scope: UpdatesModel.Scope
    var activity: AppModel.Activity = .idle
    var busyReason: String? = nil
    var canEditConfig: Bool = true
    var pendingCombinedBatch: Binding<Bool> = .constant(false)
    @Environment(\.undoManager) private var undoManager
    @State private var runningApps = Set<ApplicationIdentity>()
    @State private var search = ""
    @State private var selection: UpdateResultsFilter?
    @State private var expandedIDs: Set<String> = []
    @State private var storeConfirmation: UpdateItem?
    @State private var batchConfirmation: BatchReviewContext?
    @State private var awaitingBatchReview = false

    private var filter: UpdateResultsFilter {
        selection ?? .initial(for: scopedItems, searching: !search.isEmpty)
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
        case .all: SidebarSection.all.title
        case .software: SidebarSection.updates.title
        case .packages: SidebarSection.packages.title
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
        var id: String { title }
        let title: String
        let rows: [UpdateRowPresentation]
        let showSourceBadges: Bool
        let headerAction: (title: String, run: () -> Void)?
    }

    private func makeSection(
        _ title: String,
        items: [UpdateItem],
        showSourceBadges: Bool = false,
        headerAction: (title: String, run: () -> Void)? = nil
    ) -> ResultSection {
        let rows = items.map {
            UpdateRowPresentation(item: $0.showingOwnerStatus(in: model.items), hasHeaderAction: headerAction != nil,
                                  isInstalling: model.installingID == $0.id)
        }.filter { $0.matches(search) }
        return ResultSection(
            title: title,
            rows: rows,
            showSourceBadges: showSourceBadges,
            headerAction: headerAction
        )
    }

    var body: some View {
        let visibleSections = resultSections.filter { !$0.rows.isEmpty }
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
                        heroBanner
                        if !recent.isEmpty && search.isEmpty {
                            RecentUpdatesCard(entries: recent) {
                                withAnimation(.easeInOut(duration: 0.16)) {
                                    model.clearRecentUpdates(in: scope)
                                }
                            }
                        }
                        if visibleSections.isEmpty && !search.isEmpty {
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
                        } else if visibleSections.isEmpty && filter.group == .updates {
                            EvergreenCard {
                                if model.isChecking || model.state.isLoading {
                                    LoadingView(message: "Checking for updates…")
                                        .padding(.vertical, 40)
                                } else if model.checkedAt == nil || filter.hasIncompleteChecks(in: scopedItems) {
                                    ContentUnavailableView("Check Incomplete", systemImage: "arrow.clockwise",
                                                           description: Text("Choose Installed to see check status, or check for updates again."))
                                        .padding(.vertical, 40)
                                        .frame(maxWidth: .infinity)
                                } else {
                                    ContentUnavailableView("No Updates Found", systemImage: "arrow.down.circle",
                                                           description: Text("Choose Installed to see all items and their check status."))
                                        .padding(.vertical, 40)
                                        .frame(maxWidth: .infinity)
                                }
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
        .onDisappear { awaitingBatchReview = false }
        .onChange(of: scope) {
            awaitingBatchReview = false
            selection = nil
            expandedIDs.removeAll()
        }
        .onChange(of: extraCategories) { old, new in
            if let selection, old.contains(selection.category), !new.contains(selection.category) {
                self.selection = .init(group: selection.group, category: .all)
            }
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
        guard model.canCheck else { return }
        pendingCombinedBatch.wrappedValue = false
        requestBatchReview(combined: true)
    }

    private func requestBatchReview(combined: Bool) {
        guard model.canCheck else { return }
        awaitingBatchReview = true
        model.startCheck {
            guard awaitingBatchReview else { return }
            awaitingBatchReview = false
            refreshRunningApps()
            let primary = model.batchCandidates(in: scope).map(withLiveRunningStatus)
            let secondary = otherScope.map { model.batchCandidates(in: $0).map(withLiveRunningStatus) } ?? []
            guard !primary.isEmpty || (combined && !secondary.isEmpty) else { return }
            // The new check may have added or removed matches for the current search.
            let visibleIDs = combined || search.isEmpty ? nil : Set(resultSections.flatMap { $0.rows.map(\.item.id) })
            batchConfirmation = BatchReviewContext(
                primaryScope: scope,
                primaryTargets: primary,
                secondaryTargets: secondary,
                visibleIDs: visibleIDs,
                initiallyIncludeSecondary: combined && !secondary.isEmpty
            )
        }
    }

    // MARK: - Hero Banner

    private var heroBanner: some View {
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
                heroActions {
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
                heroActions {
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
                heroActions {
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
                heroActions {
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
                        requestBatchReview(combined: false)
                    } label: {
                        Label(batchCount > 0 ? "Update All (\(batchCount))…" : "Update All…",
                              systemImage: "arrow.down.circle.fill")
                    }
                    .buttonStyle(HeroButtonStyle(prominent: true))
                    .disabled(!model.canCheck)
                    .help(!model.canCheck ? (busyReason ?? "") : "Check for updates and review what to install")
                    .accessibilityIdentifier("\(accessibilityPrefix).updateAll")
                }
            }
        } footer: {
            if !scopedItems.isEmpty {
                filterStrip
            }
        }
    }

    private func heroActions(@ViewBuilder buttons: () -> some View) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10, content: buttons).fixedSize()
            VStack(alignment: .trailing, spacing: 8, content: buttons).fixedSize()
        }
    }

    private var extraCategories: [UpdateResultsFilter.Category] {
        if isPackages {
            let managers = Set(scopedItems.compactMap(\.package?.manager))
            guard managers.count > 1 else { return [] }
            return PackageManagerID.allCases.filter(managers.contains).map { .manager($0) }
        }
        return scopedItems.contains(where: \.isMacAppStoreApp) ? [.appStore] : []
    }

    private var filterStrip: some View {
        let items = scopedItems
        let active = filter
        let extra = extraCategories
        var primary: [UpdateResultsFilter.Category] = [.all]
        if !isPackages { primary.append(.apps) }
        if isAll { primary.append(.packages) }
        if items.contains(where: \.isSystem) { primary.append(.system) }

        return EvergreenGlassGroup(spacing: 8) {
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 9) {
                ForEach(UpdateResultsFilter.Group.allCases, id: \.self) { group in
                    GridRow {
                        Text(group.rawValue)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.trailing, 6)
                        ForEach(primary, id: \.self) { category in
                            filterChip(.init(group: group, category: category), in: items, active: active)
                        }
                        let categories = group == .installed ? extra + [.current, .manual] : extra
                        if !categories.isEmpty {
                            extraFilters(categories.map { .init(group: group, category: $0) }, in: items, active: active)
                        }
                    }
                }
            }
        }
    }

    private func extraFilters(_ options: [UpdateResultsFilter], in items: [UpdateItem], active: UpdateResultsFilter) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Rectangle().fill(.white.opacity(0.25)).frame(width: 1, height: 16).padding(.horizontal, 3)
                ForEach(options, id: \.self) { option in
                    filterChip(option, in: items, active: active)
                }
            }
            .fixedSize()
            Menu {
                ForEach(options, id: \.self) { option in
                    Button {
                        selection = option
                    } label: {
                        let title = "\(option.category.title) (\(items.count(where: option.includes)))"
                        if option == active { Label(title, systemImage: "checkmark") }
                        else { Text(title) }
                    }
                }
            } label: {
                Text(options.contains(active) ? active.category.title : "More")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .menuStyle(.borderlessButton)
            .accessibilityLabel("\(options.first?.group.rawValue ?? "") filters")
            .accessibilityValue(options.contains(active) ? active.category.title : "More")
            .fixedSize()
            .tint(.white)
            .environment(\.colorScheme, .dark)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.white.opacity(0.15), in: Capsule())
        }
    }

    private func filterChip(_ option: UpdateResultsFilter, in items: [UpdateItem], active: UpdateResultsFilter) -> some View {
        let count = items.count(where: option.includes)
        return HeroFilterChip(title: option.category.title, count: count, isSelected: active == option) {
            selection = option
        }
        .accessibilityLabel("\(option.group.rawValue), \(option.category.title), \(count)")
        .accessibilityAddTraits(active == option ? .isSelected : [])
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
            if count == 1 { return "1 update available" }
            if count > 1 { return "\(count) updates available" }
            if scopedItems.contains(where: \.checkIncomplete) {
                return "Some updates couldn’t be checked"
            }
            if scopedItems.contains(where: { $0.status == .checkInApp || $0.status == .openUpdater }) {
                return "Some updates need a manual check"
            }
            if scopedItems.contains(where: { $0.status == .managedElsewhere }) { return "No updates found for checked items" }
            return isPackages ? "All packages are up to date" : "Everything is up to date"
        }
        if isAll { return "All Updates" }
        return isPackages ? "Package Updates" : "Software Updates"
    }

    // MARK: - Section Grouping

    private var resultSections: [ResultSection] {
        let active = filter
        let items = scopedItems.filter(active.includes)
        let apps = items.filter { $0.path != nil && $0.package == nil }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let packages = items.filter { $0.package != nil }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let system = items.filter(\.isSystem)

        if active.category == .appStore {
            return [
                makeSection("Mac App Store", items: apps,
                            headerAction: ("Open App Store", model.openAppStore)),
            ]
        }

        var list: [ResultSection] = []
        if active.group == .updates {
            list.append(makeSection("Apps ready to update", items: apps.filter { !$0.needsManualAttention },
                                    showSourceBadges: true))
            list.append(makeSection("Package updates available", items: packages))
            list.append(makeSection("Manual releases", items: apps.filter(\.needsManualAttention),
                                    showSourceBadges: true))
        } else if active.category == .manual {
            let releases = apps.filter(\.hasAvailableUpdate)
            let checks = apps.filter { !$0.hasAvailableUpdate }
            list.append(makeSection("Manual releases", items: releases, showSourceBadges: true))
            list.append(makeSection("Check in app & other", items: checks, showSourceBadges: true))
            list.append(makeSection("Pinned & other packages", items: packages))
        } else {
            let current = active.category == .current
            list.append(makeSection(current ? "Up to date · Apps" : "Installed apps", items: apps,
                                    showSourceBadges: true))
            list.append(makeSection(current ? "Up to date · Packages" : "Installed packages", items: packages))
        }
        if !system.isEmpty {
            list.append(makeSection("System", items: system,
                                    headerAction: ("Open System Settings", model.openSystemSettings)))
        }
        return list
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
        UpdateSectionCard(
            title: result.title,
            count: result.rows.count,
            context: .init(filter: filter, search: search),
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
    let count: Int
    let context: UpdateSectionExpansion.Context
    let headerAction: (title: String, run: () -> Void)?
    let enableStoreUpdates: (action: () -> Void, isEnabled: Bool)?
    var busyReason: String? = nil
    @ViewBuilder let rows: () -> Rows
    @State private var expansion = UpdateSectionExpansion()

    private var isExpanded: Bool { expansion.isExpanded }

    var body: some View {
        EvergreenCard {
            HStack(spacing: 10) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        expansion.isExpanded.toggle()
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
                        Spacer(minLength: 8)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")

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

            if isExpanded {
                Rectangle()
                    .fill(EvergreenTheme.rowDivider)
                    .frame(height: 0.75)
                rows()
            }
        }
        .onChange(of: context) { old, new in
            expansion.contextChanged(from: old, to: new)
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

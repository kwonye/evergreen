import AppKit
import Combine
import EvergreenKit
import SwiftUI

struct UpdatesView: View {
    let model: UpdatesModel
    let config: ConfigModel
    let scope: UpdatesModel.Scope
    @Environment(\.undoManager) private var undoManager
    @State private var runningApps = Set<ApplicationIdentity>()
    @State private var search = ""
    @State private var storeConfirmation: UpdateItem?
    @State private var batchConfirmation: UpdateBatchPreview?

    private var isBrew: Bool { scope == .brew }
    private var title: String { isBrew ? "Brew" : "Apps" }
    private var accessibilityPrefix: String { isBrew ? "brew" : "updates" }
    private var scopedItems: [UpdateItem] { model.items.filter(scope.includes) }

    private var duplicatePaths: Set<String> {
        let apps = model.items.filter { $0.path != nil }
        let groups = [Dictionary(grouping: apps, by: { $0.name.localizedLowercase }),
                      Dictionary(grouping: apps, by: { $0.bundleID ?? $0.id })]
        return Set(groups.flatMap { $0.values.filter { $0.count > 1 }.flatMap { $0.compactMap(\.path) } })
    }

    private struct ResultSection: Identifiable {
        let title: String
        let rows: [UpdateRowPresentation]
        let headerAction: (title: String, run: () -> Void)?

        var id: String { title }
    }

    private func results(_ title: String, items: [UpdateItem],
                         headerAction: (title: String, run: () -> Void)? = nil) -> ResultSection {
        let rows = items.map {
            UpdateRowPresentation(item: $0, hasHeaderAction: headerAction != nil,
                                  isInstalling: model.installingID == $0.id)
        }.filter { $0.matches(search) }
        return ResultSection(title: title, rows: rows, headerAction: headerAction)
    }

    var body: some View {
        let sections = isBrew ? brewSections : softwareSections
        let hasResults = sections.contains { !$0.rows.isEmpty }
        VStack(spacing: 0) {
            header(sections: sections)
            Divider()
            if let error = model.state.errorMessage {
                ErrorStateView(title: isBrew ? "Couldn’t Load Brew" : "Couldn’t Load Updates", message: error) {
                    Task { await model.check() }
                }
            } else if (model.state.isLoading || model.isChecking) && scopedItems.isEmpty {
                LoadingView(message: isBrew ? "Finding Homebrew packages…" : "Finding apps…")
            } else if !hasResults && !search.isEmpty {
                ContentUnavailableView.search(text: search)
            } else if isBrew && !hasResults {
                ContentUnavailableView("No Homebrew Packages", systemImage: "shippingbox",
                                       description: Text("Installed formulae and casks appear here."))
            } else {
                List {
                    ForEach(sections) { section($0) }
                }
                .listStyle(.inset)
                .accessibilityIdentifier("\(accessibilityPrefix).list")
            }
        }
        .navigationTitle(title)
        .searchable(text: $search, placement: .toolbar, prompt: isBrew ? "Package name, status, or action" : "App name, status, or action")
        .onAppear(perform: refreshRunningApps)
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)
            .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification))
            .receive(on: RunLoop.main)) { _ in refreshRunningApps() }
        .task { await model.load() }
        .onChange(of: config.patterns) { Task { await model.load() } }
        .onChange(of: model.canCheck) {
            if model.canCheck { Task { await model.load() } }
        }
        .alert("Enable in-app App Store updates?", isPresented: Binding(
            get: { storeConfirmation != nil }, set: { if !$0 { storeConfirmation = nil } }
        ), presenting: storeConfirmation) { item in
            Button("Enable and Update") { enableStoreUpdates(target: item) }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            Text("Evergreen will refresh the App Store listing and update \(item.name). macOS handles authorization.")
        }
        .sheet(item: $batchConfirmation) { preview in
            UpdateBatchReview(
                title: batchTitle(count: preview.targets.count),
                warning: batchWarning(for: preview.targets),
                searchNotice: batchSearchNotice(outsideCount: preview.outsideSearchCount),
                rows: preview.rows,
                confirm: { Task { await model.installAll(preview.targets, in: scope) } }
            )
        }
        .alert(title, isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            if model.offerAppStoreOnError {
                Button("Open App Store", action: model.openAppStore)
            }
            if model.offerHistoryOnError {
                Button("Show History", action: model.showHistory)
            }
            Button("OK") { model.error = nil }
        } message: {
            Text(model.error ?? "")
        }
    }

    private var brewSections: [ResultSection] {
        let items = scopedItems
        return [
            results("Updates available", items: items.filter { $0.status == .available || $0.status == .newerRelease }),
            results("Pinned and excluded", items: items.filter { $0.status == .excluded }),
            results("Other packages", items: items.filter {
                $0.status != .available && $0.status != .newerRelease && $0.status != .excluded && $0.status != .current
            }),
            results("Up to date", items: items.filter { $0.status == .current }),
        ]
    }

    private var softwareSections: [ResultSection] {
        let items = scopedItems.filter { !$0.isMacAppStoreApp }
        let storeApps = scopedItems.filter(\.isMacAppStoreApp)
        return [
            results("Updates available", items: items.filter { $0.path != nil && $0.status == .available }),
            results("Newer releases", items: items.filter { $0.status == .newerRelease }),
            results("System", items: items.filter { $0.path == nil },
                    headerAction: ("Open System Settings", model.openSystemSettings)),
            results("Mac App Store", items: storeApps.filter { $0.status == .available }
                    + storeApps.filter { $0.status == .newerRelease }
                    + storeApps.filter { $0.status != .available && $0.status != .newerRelease },
                    headerAction: ("Open App Store Updates", model.openAppStore)),
            results("Other apps", items: items.filter {
                $0.path != nil && $0.status != .available && $0.status != .newerRelease && $0.status != .current
            }),
            results("Up to date", items: items.filter { $0.path != nil && $0.status == .current }),
        ]
    }

    private func batchTitle(count: Int) -> String {
        let item = isBrew ? "package" : "app"
        return count == 1 ? "Update 1 \(item)?" : "Update \(count) \(item)s?"
    }

    private func batchSearchNotice(outsideCount: Int) -> String? {
        guard outsideCount > 0 else { return nil }
        let item = isBrew ? "package" : "app"
        return "Includes \(outsideCount) \(outsideCount == 1 ? item : item + "s") outside the current search."
    }

    private func batchWarning(for targets: [UpdateItem]) -> String {
        if isBrew {
            return targets.contains(where: \.isRunning)
                ? "Evergreen updates packages one at a time and may close and reopen running apps."
                : "Evergreen updates the selected Homebrew packages one at a time."
        }
        let message = "Save your work first. Evergreen updates apps one at a time and may close and reopen running apps."
        return targets.contains(where: \.isMacAppStoreApp)
            ? message + " macOS may ask for administrator approval." : message
    }

    private func header(sections: [ResultSection]) -> some View {
        HStack(alignment: .center, spacing: 16) {
            Image(systemName: isBrew ? "shippingbox.fill" : "arrow.down.app.fill")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 52, height: 52)
                .background(Color.accentColor.opacity(0.11), in: RoundedRectangle(cornerRadius: 15))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(summary).font(.title2.weight(.semibold))
                    .accessibilityIdentifier("\(accessibilityPrefix).summary")
                if let progress = model.batchProgress(in: scope) {
                    ProgressView(value: Double(progress.current - 1), total: Double(progress.total))
                        .controlSize(.small)
                        .accessibilityLabel("Update progress")
                } else if let active = model.installingScope, active != scope {
                    Text(active == .brew ? "Brew updates in progress" : "App updates in progress")
                        .foregroundStyle(.secondary)
                } else if let checkedAt = model.checkedAt, !model.isChecking {
                    Text("Last checked \(checkedAt, style: .relative) ago")
                        .foregroundStyle(.secondary)
                } else if !model.isChecking {
                    Text(isBrew ? "Check for updates to Homebrew formulae and casks." : "Check for updates to apps and macOS.")
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 12)
            if model.isChecking {
                ProgressView().controlSize(.small)
                    .accessibilityLabel("Checking for updates")
            }
            Button("Check for Updates") { Task { await model.check() } }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(!model.canCheck)
                .accessibilityIdentifier("\(accessibilityPrefix).check")
            Button("Update All…") {
                let targets = model.batchCandidates(in: scope).map(withLiveRunningStatus)
                guard !targets.isEmpty else { return }
                let visibleIDs = search.isEmpty ? nil : Set(sections.flatMap { $0.rows.map(\.item.id) })
                batchConfirmation = UpdateBatchPreview(targets: targets, visibleIDs: visibleIDs)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!model.canCheck || model.batchCandidates(in: scope).isEmpty)
            .accessibilityIdentifier("\(accessibilityPrefix).updateAll")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 19)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var summary: String {
        if let progress = model.batchProgress(in: scope) { return "Updating \(progress.current) of \(progress.total)…" }
        if model.installingScope == scope { return isBrew ? "Updating package…" : "Updating app…" }
        if model.isChecking { return "Checking for updates…" }
        if model.checkedAt != nil {
            let count = model.updateCount(in: scope)
            if count == 1 { return "1 update available" }
            if count > 1 { return "\(count) updates available" }
            return "Update check complete"
        }
        return isBrew ? "Homebrew Updates" : "Software Updates"
    }

    private func refreshRunningApps() {
        runningApps = Set(NSWorkspace.shared.runningApplications.compactMap { app in
            guard !app.isTerminated, app.activationPolicy != .prohibited,
                  let id = app.bundleIdentifier, let url = app.bundleURL else { return nil }
            return ApplicationIdentity(bundleID: id, path: url.path)
        })
    }

    private func withLiveRunningStatus(_ item: UpdateItem) -> UpdateItem {
        guard let path = item.path, let id = item.bundleID else { return item }
        let running = ApplicationIdentity(bundleID: id, path: path)
        return item.withRunningStatus(runningApps.contains(running))
    }

    @ViewBuilder
    private func appActions(for item: UpdateItem) -> some View {
        if let path = item.path, let id = item.bundleID {
            if let exact = config.exactEntry(for: id) {
                Button("Remove from Whitelist") { config.remove([exact.pattern], undoManager: undoManager) }
                    .disabled(!config.canEdit || !model.canCheck)
            } else if !Whitelist.matches(patterns: config.patterns, bundleID: id) {
                Button("Add to Whitelist") { config.add(id, undoManager: undoManager) }
                    .disabled(!config.canEdit || !model.canCheck)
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

    private func enableStoreUpdates(target: UpdateItem? = nil) {
        var settings = config.settings
        settings.directAppStoreUpdates = true
        guard config.save(settings: settings) else { return }
        Task {
            await model.check()
            guard let target, model.error == nil else { return }
            guard let row = model.items.first(where: { $0.id == target.id && $0.bundleID == target.bundleID }),
                  row.action == .install, row.offeredVersion == target.offeredVersion else {
                model.error = "The update offer for \(target.name) changed. Review the refreshed list."
                return
            }
            await model.install(withLiveRunningStatus(row))
        }
    }

    private func storeOptIn(for result: ResultSection) -> (() -> Void)? {
        guard !config.settings.directAppStoreUpdates, config.canEdit, model.canCheck,
              result.rows.contains(where: { $0.item.isMacAppStoreApp && $0.item.status == .available }) else { return nil }
        return { enableStoreUpdates() }
    }

    @ViewBuilder
    private func section(_ result: ResultSection) -> some View {
        if !result.rows.isEmpty || (result.headerAction != nil && search.isEmpty) {
            let copies = duplicatePaths
            UpdateSection(title: result.title, hasRows: !result.rows.isEmpty,
                          defaults: UpdateSectionExpansion.Defaults(search: search, hasUpdates: result.rows.contains {
                              $0.item.status == .available || $0.item.status == .newerRelease
                          }), headerAction: result.headerAction, enableStoreUpdates: storeOptIn(for: result)) {
                ForEach(result.rows, id: \.item.id) { presentation in
                    let item = presentation.item
                    let current = withLiveRunningStatus(item)
                    UpdateListRow(presentation: presentation, isRunning: current.isRunning,
                                  location: item.path.flatMap { copies.contains($0) ? $0 : nil },
                                  canInstall: model.canCheck, activate: {
                        if current.action == .install {
                            Task { await model.install(current) }
                        } else if current.action == .enableStoreUpdates {
                            storeConfirmation = current
                        } else {
                            model.open(current)
                        }
                    })
                    .contextMenu { appActions(for: current) }
                    .accessibilityIdentifier("\(accessibilityPrefix).row.\(item.bundleID ?? (item.brewPackage == nil ? "macos" : item.id))")
                }
            }
        }
    }
}

private struct UpdateBatchReview: View {
    let title: String
    let warning: String
    let searchNotice: String?
    let rows: [UpdateBatchPreview.Row]
    let confirm: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(warning)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let searchNotice {
                Text(searchNotice)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("updateBatchReview.searchNotice")
            }
            List(rows) { row in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.name)
                        Group {
                            if let packageKind = row.packageKindLabel {
                                Text(packageKind)
                            }
                            if let location = row.location {
                                Text(location)
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if row.isOutsideSearch {
                        Text("Outside current search")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            .listStyle(.inset)
            .frame(height: 240)
            .accessibilityLabel("Updates to install")
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Update All") {
                    dismiss()
                    confirm()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

private struct UpdateSection<Rows: View>: View {
    let title: String
    let hasRows: Bool
    let defaults: UpdateSectionExpansion.Defaults
    let headerAction: (title: String, run: () -> Void)?
    let enableStoreUpdates: (() -> Void)?
    @ViewBuilder let rows: () -> Rows
    @State private var expansion = UpdateSectionExpansion()

    private var isExpanded: Bool { expansion.isExpanded(defaults) }

    var body: some View {
        Section(isExpanded: Binding(get: { isExpanded }, set: { expansion.override = $0 })) {
            rows()
        } header: {
            HStack {
                if hasRows {
                    Button {
                        expansion.override = !isExpanded
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                .font(.caption.weight(.semibold))
                                .frame(width: 12)
                                .accessibilityHidden(true)
                            Text(title)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
                } else {
                    Text(title)
                    Spacer()
                }
                if let enableStoreUpdates {
                    Button("Enable In-App Updates", action: enableStoreUpdates)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                if let headerAction {
                    Button(headerAction.title, action: headerAction.run)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
        }
        .onChange(of: defaults) { old, new in
            expansion.defaultsChanged(from: old, to: new)
        }
    }
}

private struct UpdateListRow: View {
    let presentation: UpdateRowPresentation
    let isRunning: Bool
    let location: String?
    let canInstall: Bool
    let activate: () -> Void

    private var item: UpdateItem { presentation.item }

    var body: some View {
        HStack(spacing: 12) {
            if let path = item.path {
                AppIconView(path: path, size: 35)
            } else {
                Image(systemName: item.brewPackage == nil ? "laptopcomputer" : "shippingbox")
                    .font(.system(size: 19, weight: .medium))
                    .frame(width: 35, height: 35)
                    .foregroundStyle(.secondary)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.name).font(.body.weight(.medium))
                    if item.path != nil && isRunning {
                        TagBadge(title: "Running", symbol: "circle.fill", tint: .green)
                    }
                }
                Text(item.path == nil && item.brewPackage != nil
                     ? (item.brewPackage?.kind == .formula ? "Formula · " : "Cask · ") + versions : versions)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                if let location {
                    Text((location as NSString).abbreviatingWithTildeInPath)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(location)
                }
                if !item.detail.isEmpty {
                    Text(item.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            status
                .frame(width: 128, alignment: .leading)
            primaryAction
                .frame(width: 116)
        }
        .padding(.vertical, 6)
        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        .alignmentGuide(.listRowSeparatorTrailing) { $0[.trailing] }
    }

    private var status: some View {
        HStack(spacing: 6) {
            Group {
                if presentation.isInstalling {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: statusSymbol)
                }
            }
            .frame(width: 16)
            .accessibilityHidden(true)
            Text(presentation.statusTitle)
                .lineLimit(1)
        }
        .font(.callout)
        .foregroundStyle(presentation.isInstalling ? .secondary : statusColor)
    }

    @ViewBuilder
    private var primaryAction: some View {
        if let title = presentation.actionTitle {
            Button(action: activate) {
                Text(title)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled((item.action == .install || item.action == .enableStoreUpdates) && !canInstall)
            .accessibilityLabel("\(title) for \(item.name)")
        } else {
            Color.clear.frame(height: 0).accessibilityHidden(true)
        }
    }

    private var versions: String {
        let installed = item.installedVersion.isEmpty ? "Version unavailable" : item.installedVersion
        if item.status == .available || item.status == .newerRelease,
           !item.offeredVersion.isEmpty, item.offeredVersion != installed {
            return "\(installed) → \(item.offeredVersion)"
        }
        return installed
    }

    private var statusSymbol: String {
        switch item.status {
        case .available, .newerRelease: "arrow.down.circle.fill"
        case .current: "checkmark.circle"
        case .checkInApp, .openUpdater: "arrow.up.right.circle"
        case .failed: "exclamationmark.circle"
        case .excluded: "minus.circle"
        case .readyToCheck, .inconclusive: "circle.dashed"
        }
    }

    private var statusColor: Color {
        switch item.status {
        case .available, .newerRelease: .accentColor
        case .failed: .orange
        default: .secondary
        }
    }
}

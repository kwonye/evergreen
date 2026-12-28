import EvergreenKit
import SwiftUI

struct ContentView: View {
    @Bindable var model: AppModel
    @State private var showingSetup = false
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        NavigationSplitView {
            List(selection: $model.selection) {
                Section {
                    ForEach(model.sidebarSections) { section in
                        Label(section.title, systemImage: section.symbol)
                            .badge(badge(for: section))
                            .help("\(section.title) (⌘\(String(section.shortcut)))")
                            .tag(section)
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 190, ideal: 214, max: 260)
            .safeAreaInset(edge: .top, spacing: 0) { SidebarBrandHeader() }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 6) {
                    SidebarSchedulePill(settings: model.config.settings) {
                        model.openSettings(tab: "schedule")
                    }
                    EngineStatusFooter(model: model, openSettings: { model.openSettings(tab: nil) })
                }
            }
        } detail: {
            detail
                .frame(minWidth: 640, minHeight: 460)
                .background(EvergreenTheme.canvasBackground)
                .safeAreaInset(edge: .top, spacing: 0) {
                    if let missed = model.scheduler.missed, relevant(missed) {
                        HStack(spacing: 12) {
                            if model.scheduler.isBusy {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "clock.badge.exclamationmark")
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(.orange)
                            }
                            VStack(alignment: .leading, spacing: 1) {
                                Text(model.scheduler.isBusy ? "Running missed updates" : "Scheduled update missed")
                                    .font(.callout.weight(.medium))
                                Text(missedBannerSubtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Run Updates Now") {
                                Task { await model.scheduler.runMissedNow(expectedAt: missed.scheduledAt) }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(!model.updates.canCheck || model.scheduler.hasQueuedRun)
                            .help((!model.updates.canCheck ? model.busyReason : nil) ?? "")
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.orange.opacity(0.10))
                        .overlay(alignment: .bottom) {
                            Rectangle().fill(.orange.opacity(0.22)).frame(height: 0.5)
                        }
                    }
                }
                .alert(updatesAlertTitle, isPresented: Binding(
                    get: { model.updates.error != nil },
                    set: { presented in
                        if !presented { model.updates.dismissError(id: model.updates.errorID) }
                    }
                )) {
                    if model.updates.offerAppStoreOnError {
                        Button("Open App Store") { model.updates.openAppStore() }
                    }
                    if model.updates.offerHistoryOnError {
                        Button("Show History") { model.updates.showHistory() }
                    }
                    Button("OK") { model.updates.dismissError(id: model.updates.errorID) }
                } message: {
                    Text(model.updates.error ?? "")
                }
        }
        .task {
            await model.startIfNeeded()
            if model.shouldOfferSetup { showingSetup = true }
            if let directory = model.launchOptions.snapshotDirectory {
                await Snapshotter.run(model: model, directory: directory)
            }
        }
        .sheet(isPresented: $showingSetup) { SetupView(model: model) }
        .onAppear {
            if model.launchOptions.openSettings { openSettings() }
        }
        .onChange(of: model.settingsRequest) { openSettings() }
        .onChange(of: model.selection, initial: true) {
            if let pane = model.selection {
                model.telemetry.capture(.paneViewed, ["pane": pane.rawValue])
            }
        }
        .alert("Couldn’t Update Whitelist", isPresented: Binding(
            get: { model.config.actionError != nil }, set: { if !$0 { model.config.actionError = nil } })
        ) {
            Button("OK") { model.config.actionError = nil }
        } message: {
            Text(model.config.actionError ?? "")
        }
    }

    private var missedBannerSubtitle: String {
        if model.scheduler.isBusy { return "Running scheduled updates…" }
        if model.scheduler.hasQueuedRun { return "Queued to run when the current activity finishes." }
        if model.activity.isBusy { return model.busyReason ?? "Available when the current activity finishes." }
        return "Ready to run pending updates now."
    }

    private var updatesAlertTitle: String {
        (model.selection ?? model.defaultUpdatesSection).title
    }

    private func relevant(_ reminder: ScheduleReminder) -> Bool {
        switch model.selection ?? model.defaultUpdatesSection {
        case .all: true
        case .updates: reminder.scope != .brew
        case .packages: reminder.scope != .apps
        default: false
        }
    }

    private func badge(for section: SidebarSection) -> Int {
        switch section {
        case .all: model.updates.updateCount(in: .all)
        case .updates: model.updates.updateCount(in: .software)
        case .packages: model.updates.updateCount(in: .packages)
        case .whitelist: model.config.entries.count
        default: 0
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch model.engineState {
        case .loading:
            LoadingView(message: "Starting Evergreen…")
        default:
            switch model.selection ?? model.defaultUpdatesSection {
            case .all:
                UpdatesView(model: model.updates, config: model.config, scope: .all,
                            hasPackageManagers: model.hasPackageManagers,
                            activity: model.activity, busyReason: model.busyReason,
                            canEditConfig: model.canEditConfiguration,
                            pendingCombinedBatch: $model.pendingCombinedBatch)
            case .updates:
                UpdatesView(model: model.updates, config: model.config, scope: .software,
                            hasPackageManagers: model.hasPackageManagers,
                            activity: model.activity, busyReason: model.busyReason,
                            canEditConfig: model.canEditConfiguration,
                            pendingCombinedBatch: $model.pendingCombinedBatch)
            case .packages:
                UpdatesView(model: model.updates, config: model.config, scope: .packages,
                            hasPackageManagers: model.hasPackageManagers,
                            activity: model.activity, busyReason: model.busyReason,
                            canEditConfig: model.canEditConfiguration,
                            pendingCombinedBatch: $model.pendingCombinedBatch)
            case .whitelist:
                WhitelistView(config: model.config, inventory: model.inventory,
                              addRequest: model.whitelistAddRequest,
                              canEdit: model.canEditConfiguration,
                              busyReason: model.busyReason)
            case .history:
                HistoryView(history: model.history, stateDirectory: model.stateDirectory,
                            reveal: model.revealStateDirectoryInFinder)
            }
        }
    }
}

private struct SidebarBrandHeader: View {
    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "tree.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 26, height: 26)
                .background(EvergreenTheme.heroGradient, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .accessibilityHidden(true)
            Text("Evergreen")
                .font(.system(.headline, design: .serif))
                .lineLimit(1)
            if AppInfo.isDevelopmentBuild {
                Text("DEV")
                    .font(.system(size: 9, weight: .bold))
                    .tracking(0.6)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .foregroundStyle(EvergreenTheme.accent)
                    .background(EvergreenTheme.accent.opacity(0.14), in: Capsule())
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }
}

private struct SidebarSchedulePill: View {
    let settings: EngineSettings
    let action: () -> Void

    private var scheduleText: String {
        guard settings.automaticRuns else { return "Schedule off" }
        var components = DateComponents()
        components.hour = settings.hour
        components.minute = settings.minute
        let time = Calendar.current.date(from: components)?
            .formatted(date: .omitted, time: .shortened)
            ?? String(format: "%02d:%02d", settings.hour, settings.minute)
        switch settings.cadence {
        case .daily:
            return "Daily · \(time)"
        case .weekdays:
            return "Weekdays · \(time)"
        case .weekly:
            let dayIndex = max(0, min(6, settings.weekday.rawValue - 1))
            let day = Calendar.current.shortWeekdaySymbols[dayIndex]
            return "\(day) · \(time)"
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: "calendar.badge.clock")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(settings.automaticRuns ? EvergreenTheme.accent : .secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(scheduleText)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(settings.automaticRuns ? .primary : .secondary)
                    if settings.automaticRuns {
                        Text(settings.scheduleScope.title)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .hoverRowHighlight(cornerRadius: 10)
        .padding(.horizontal, 10)
        .help(settings.automaticRuns ? "Automatic updates: \(scheduleText). Click to edit schedule." : "Automatic updates are off. Click to configure a schedule.")
        .accessibilityIdentifier("sidebar.schedule")
    }
}

private struct EngineStatusFooter: View {
    let model: AppModel
    let openSettings: () -> Void

    var body: some View {
        let bar = HStack(spacing: 8) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Group {
                if model.activity == .idle, model.scheduler.error != nil, !model.scheduler.waitingForNetwork {
                    Button(text) {
                        if model.scheduler.reviewCount > 0 { model.selection = .history }
                        else { model.openSettings(tab: "schedule") }
                    }
                    .buttonStyle(.plain)
                    .help(model.scheduler.error ?? text)
                } else {
                    Text(text)
                }
            }
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Button(action: openSettings) {
                Image(systemName: "gearshape")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverRowHighlight(cornerRadius: 6)
            .help("Settings (⌘,)")
            .accessibilityLabel("Settings")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)

        Group {
            if #available(macOS 26.0, *) {
                bar
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
            } else {
                VStack(spacing: 0) {
                    Divider().opacity(0.6)
                    bar
                }
            }
        }
        .help(text)
    }

    private var color: Color {
        switch model.activity {
        case .starting: .yellow
        case .idle: model.scheduler.error != nil ? .orange : EvergreenTheme.accent
        default: EvergreenTheme.accent
        }
    }

    private var text: String {
        if model.activity == .idle {
            if model.scheduler.waitingForNetwork { return "Waiting for network" }
            if model.scheduler.reviewCount > 0 { return "Review (\(model.scheduler.reviewCount))" }
            return model.scheduler.error != nil ? "Schedule error" : "Ready"
        }
        return model.busyReason ?? "Ready"
    }
}

import EvergreenKit
import SwiftUI

struct ContentView: View {
    @Bindable var model: AppModel
    @State private var showingSetup = false
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        NavigationSplitView {
            List(model.sidebarSections, selection: $model.selection) { section in
                Label(section.title, systemImage: section.symbol)
                    .badge(badge(for: section))
                    .help("\(section.title) (⌘\(String(section.shortcut)))")
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 260)
            .safeAreaInset(edge: .bottom) { EngineStatusFooter(model: model) }
        } detail: {
            detail
                .frame(minWidth: 600, minHeight: 420)
                .safeAreaInset(edge: .top, spacing: 0) {
                    if let missed = model.scheduler.missed, relevant(missed) {
                        HStack {
                            Label("Scheduled update missed", systemImage: "clock.badge.exclamationmark")
                            Spacer()
                            Button("Run Updates Now") { Task { await model.scheduler.runMissedNow(expectedAt: missed.scheduledAt) } }
                                .disabled(!model.updates.canCheck)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(.bar)
                    }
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
        .alert("Couldn’t Update Whitelist", isPresented: Binding(
            get: { model.config.actionError != nil }, set: { if !$0 { model.config.actionError = nil } })
        ) {
            Button("OK") { model.config.actionError = nil }
        } message: {
            Text(model.config.actionError ?? "")
        }
    }

    private func relevant(_ reminder: ScheduleReminder) -> Bool {
        switch model.selection ?? .updates {
        case .updates: reminder.scope != .brew
        case .brew: reminder.scope != .apps
        default: false
        }
    }

    private func badge(for section: SidebarSection) -> Int {
        switch section {
        case .updates: model.updates.updateCount(in: .software)
        case .brew: model.updates.updateCount(in: .brew)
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
            switch model.selection ?? .updates {
            case .updates:
                UpdatesView(model: model.updates, config: model.config, scope: .software)
            case .brew:
                UpdatesView(model: model.updates, config: model.config, scope: .brew)
            case .whitelist:
                WhitelistView(config: model.config, inventory: model.inventory, addRequest: model.whitelistAddRequest)
            case .history:
                HistoryView(history: model.history, stateDirectory: model.stateDirectory,
                            reveal: model.revealStateDirectoryInFinder)
            }
        }
    }
}

private struct EngineStatusFooter: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .help(text)
        .accessibilityElement(children: .combine)
    }

    private var color: Color {
        switch model.engineState {
        case .ready:
            if model.scheduler.isBusy || model.updates.isBusy { .blue }
            else if model.scheduler.error != nil { .orange }
            else { .green }
        case .loading: .yellow
        }
    }

    private var text: String {
        switch model.engineState {
        case .ready:
            if model.updates.installingID != nil { return "Installing update…" }
            if model.updates.isChecking { return "Checking for updates…" }
            if !model.scheduler.isBusy, model.scheduler.error != nil { return "Scheduled run needs attention" }
            return model.scheduler.isBusy ? "Scheduled updates…" : "Engine ready"
        case .loading: return "Starting engine…"
        }
    }

}

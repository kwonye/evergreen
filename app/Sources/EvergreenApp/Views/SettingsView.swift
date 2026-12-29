import AppKit
import EvergreenKit
import SwiftUI

struct SettingsView: View {
    enum Tab: String { case general, behavior, schedule }

    let model: AppModel
    @State private var tab: Tab

    init(model: AppModel) {
        self.model = model
        let initial = (model.requestedSettingsTab ?? model.launchOptions.settingsTab).flatMap(Tab.init(rawValue:)) ?? .general
        _tab = State(initialValue: initial)
    }

    var body: some View {
        TabView(selection: $tab) {
            GeneralSettingsView(model: model)
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(Tab.general)
            BehaviorSettingsView(model: model, schedule: false)
                .tabItem { Label("Updates", systemImage: "arrow.triangle.2.circlepath") }
                .tag(Tab.behavior)
            BehaviorSettingsView(model: model, schedule: true)
                .tabItem { Label("Schedule", systemImage: "calendar.badge.clock") }
                .tag(Tab.schedule)
        }
        .frame(width: 580)
        .frame(minHeight: 320, idealHeight: 540, maxHeight: 540)
        .onAppear(perform: applyRequestedTab)
        .onChange(of: model.settingsRequest) { applyRequestedTab() }
    }

    private func applyRequestedTab() {
        if let requested = model.requestedSettingsTab.flatMap(Tab.init(rawValue:)) {
            tab = requested
            model.requestedSettingsTab = nil
        }
    }
}

/// Edits the engine's own configuration keys; everything else in the file is preserved.
private struct BehaviorSettingsView: View {
    let model: AppModel
    let schedule: Bool
    @State private var draft = EngineSettings()
    @State private var initialized = false
    @State private var saved = false
    @State private var saveError: String?

    private var config: ConfigModel { model.config }
    private var problems: [String] { draft.validationErrors() }
    private var isDirty: Bool { draft != config.settings }

    var body: some View {
        Form {
            if let error = config.loadError {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text("See General › Advanced in Settings for details.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button("Reload") { config.reload(); draft = config.settings }
                }
            }
            if model.activity.isBusy {
                Section {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.busyReason ?? "An activity is in progress.")
                                .font(.callout)
                            Text("Settings can be changed once this finishes.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if schedule {
                ScheduleFields(draft: $draft, hasPackageManagers: model.hasPackageManagers)
                    .disabled(!model.canEditConfiguration)
                UpcomingRunSection(model: model, settings: draft, pendingChange: isDirty)
                Section {
                    Toggle(ScheduleSetupCopy.backgroundToggleTitle(appName: AppInfo.displayName), isOn: Binding(
                        get: { model.backgroundUpdates.isRegistered },
                        set: { enabled in
                            do { try model.backgroundUpdates.setRegistered(enabled) }
                            catch { saveError = error.localizedDescription }
                        }
                    ))
                    .disabled(!model.backgroundUpdates.isAvailable || !model.canEditConfiguration)
                    if model.backgroundUpdates.needsApproval {
                        Button(ScheduleSetupCopy.approvalTitle, action: model.backgroundUpdates.openLoginItemsSettings)
                    }
                    Button("Missed Run Notifications…") {
                        Task { await ScheduleNotifications.requestPermission(openSettingsIfDenied: true) }
                    }
                } header: {
                    Text("Background and Reminders")
                } footer: {
                    Text(ScheduleSetupCopy.backgroundFooter(appName: AppInfo.displayName,
                                                            dockIconHidden: model.hideDockIcon))
                }
            } else {
                UpdateBehaviorFields(draft: $draft)
                    .disabled(!model.canEditConfiguration)
                AppManagementFields()
            }
            if !problems.isEmpty {
                Section {
                    ForEach(problems, id: \.self) {
                        Label($0, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                    }
                }
            }
            Section {
                HStack {
                    if saved && !isDirty {
                        Label("Saved", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(EvergreenTheme.accent)
                            .font(.callout)
                    } else if isDirty && !problems.isEmpty {
                        Text("Fix the errors above to save.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else if model.canEditConfiguration {
                        Text("Changes save automatically.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if model.activity.isBusy {
                        Text(model.busyReason ?? "Settings are locked while busy.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if isDirty {
                        Button("Revert") { draft = config.settings }
                            .disabled(!model.canEditConfiguration)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            initialized = false
            config.reload()
            draft = config.settings
            initialized = true
            if schedule { model.backgroundUpdates.refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if schedule { model.backgroundUpdates.refresh() }
        }
        .onChange(of: config.settings) { old, updated in
            if draft == old { draft = updated }
        }
        .onChange(of: draft) {
            guard initialized, draft != config.settings else { return }
            if problems.isEmpty && model.canEditConfiguration {
                save()
            } else {
                saved = false
            }
        }
        .alert("Couldn’t Save", isPresented: Binding(
            get: { saveError != nil }, set: { if !$0 { saveError = nil } })
        ) {
            Button("OK") { saveError = nil }
        } message: {
            Text(saveError ?? "")
        }
    }

    private func save() {
        let enablingSchedule = draft.automaticRuns && !config.settings.automaticRuns
        saved = config.save(settings: draft)
        if saved {
            draft = config.settings
            if enablingSchedule { Task { await ScheduleNotifications.requestPermission() } }
        } else {
            // Shown here rather than in the main window's whitelist alert.
            saveError = config.actionError ?? "Your changes weren’t saved. Reload and try again."
            config.actionError = nil
        }
    }
}

/// Previews the next scheduled run for the settings shown, and explains anything that moves, skips or holds it.
private struct UpcomingRunSection: View {
    let model: AppModel
    let settings: EngineSettings
    let pendingChange: Bool

    var body: some View {
        if let client = model.client {
            Section {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    content(client.scheduleRunPreview(for: settings, pendingChange: pendingChange,
                                                      hasPackageManagers: model.hasPackageManagers,
                                                      runsInBackground: model.backgroundUpdates.isEnabled,
                                                      now: context.date),
                            now: context.date)
                }
            } header: {
                Text("Upcoming Run")
            }
        }
    }

    private func content(_ preview: ScheduleRunPreview, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Label(preview.title(now: now),
                      systemImage: preview.state == .scheduled ? "clock" : "clock.badge.xmark")
                    .font(.headline)
                if let later = preview.laterSummary() {
                    Text(later)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            ForEach(preview.notes(now: now, appName: AppInfo.displayName), id: \.self) { note in
                Label(note, systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .multilineTextAlignment(.leading)
    }
}

/// Button showing the selected zone; opens a searchable list grouped by region.
struct TimeZonePicker: View {
    @Binding var selection: String
    /// Identifiers to keep in the list even if unknown to Foundation's list (e.g. from the config).
    let keep: [String]
    @State private var showing = false

    var body: some View {
        HStack {
            Button {
                showing = true
            } label: {
                HStack {
                    if let zone = TimeZone(identifier: selection) {
                        Text(selection.replacingOccurrences(of: "_", with: " "))
                        Text(TimeZoneCatalog.formatOffset(zone.secondsFromGMT()))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    } else {
                        Label(selection.isEmpty ? "Choose…" : "\(selection) (invalid)", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                    }
                    Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(.secondary)
                }
            }
            .accessibilityLabel("Time zone: \(selection)")
            .popover(isPresented: $showing, arrowEdge: .bottom) {
                TimeZoneList(keep: keep + [selection], selection: $selection) { showing = false }
            }
            Button("Use Current") { selection = TimeZone.current.identifier }
                .help("Use this Mac’s time zone (\(TimeZone.current.identifier))")
        }
    }
}

private struct TimeZoneList: View {
    @Binding var selection: String
    let done: () -> Void
    /// Built once per popover presentation (about 600 zones).
    @State private var catalog: TimeZoneCatalog
    @State private var query = ""

    init(keep: [String], selection: Binding<String>, done: @escaping () -> Void) {
        _selection = selection
        self.done = done
        _catalog = State(initialValue: TimeZoneCatalog(including: keep))
    }
    @FocusState private var searchFocused: Bool

    var body: some View {
        let regions = catalog.filtered(query)
        VStack(spacing: 0) {
            TextField("Search", text: $query, prompt: Text("Search city, region or GMT offset"))
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
                .padding(10)
            Divider()
            ScrollViewReader { proxy in
                List {
                    ForEach(regions) { region in
                        Section(region.name.replacingOccurrences(of: "_", with: " ")) {
                            ForEach(region.zones) { zone in
                                Button {
                                    selection = zone.identifier
                                    done()
                                } label: {
                                    HStack {
                                        Image(systemName: "checkmark")
                                            .opacity(zone.identifier == selection ? 1 : 0)
                                            .foregroundStyle(Color.accentColor)
                                            .accessibilityHidden(true)
                                        Text(zone.city)
                                        Spacer()
                                        Text(zone.offset).foregroundStyle(.secondary).monospacedDigit()
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .id(zone.identifier)
                                .help(zone.identifier)
                                .accessibilityLabel("\(zone.identifier), \(zone.offset)")
                                .accessibilityAddTraits(zone.identifier == selection ? .isSelected : [])
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .overlay {
                    if regions.isEmpty { ContentUnavailableView.search(text: query) }
                }
                .onAppear { proxy.scrollTo(selection, anchor: .center) }
            }
        }
        .frame(width: 360, height: 420)
        .onAppear { searchFocused = true }
    }
}

/// App-level preferences (stored in UserDefaults, never in the engine config).
private struct GeneralSettingsView: View {
    @Bindable var model: AppModel
    @State private var draftStateFolder = ""
    @State private var showingSetup = false
    @State private var loginItemError: String?

    var body: some View {
        Form {
            Section {
                LabeledContent("Guided setup") {
                    Button("Set Up \(AppInfo.displayName)…") {
                        model.config.reload()
                        showingSetup = true
                    }
                    .disabled(!model.isEngineReady || model.activity.isBusy)
                }
            }
            Section {
                Toggle("Start at Login", isOn: Binding(
                    get: { model.loginItem.isRegistered },
                    set: { enabled in
                        do { try model.loginItem.setRegistered(enabled) }
                        catch { loginItemError = error.localizedDescription }
                    }
                ))
                .disabled(!model.loginItem.isAvailable)
                .accessibilityIdentifier("settings.startAtLogin")
                if model.loginItem.needsApproval {
                    LabeledContent("Approval required") {
                        Button("Open Login Items…", action: model.loginItem.openLoginItemsSettings)
                    }
                }
            } header: {
                Text("Startup")
            } footer: {
                Text(model.loginItem.isAvailable
                     ? "Open \(AppInfo.displayName) when you sign in to your Mac."
                     : "Start at Login is available in the packaged \(AppInfo.displayName) app.")
            }
            Section {
                if let updater = model.appUpdater, AppUpdater.hasFeed {
                    Toggle("Automatically check for Evergreen updates", isOn: Binding(
                        get: { updater.automaticallyChecks },
                        set: { enabled in updater.setAutomaticChecks(enabled) }
                    ))
                    .accessibilityIdentifier("settings.evergreenAutomaticChecks")
                    Toggle("Automatically install Evergreen updates", isOn: Binding(
                        get: { updater.canEnableAutomaticInstallation && updater.automaticallyInstalls },
                        set: { enabled in updater.setAutomaticInstallation(enabled) }
                    ))
                    .disabled(!updater.canEnableAutomaticInstallation)
                    .accessibilityIdentifier("settings.evergreenAutomaticInstallation")
                    if !updater.automaticallyChecks {
                        Text("Turn on automatic checks to enable automatic installation.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else if !updater.allowsAutomaticUpdates {
                        Text("Automatic installation is unavailable in this build.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else if updater.automaticallyInstalls {
                        Text("Evergreen installs its own updates while you’re not using it and no update is running, then reopens.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                if let version = model.selfUpdate.readyVersion {
                    LabeledContent("Evergreen \(version) is ready to install") {
                        Button("Install and Reopen", action: model.installEvergreenUpdateNow)
                            .disabled(!model.selfUpdate.canInstallNow)
                            .accessibilityIdentifier("settings.installEvergreenUpdate")
                    }
                } else {
                    Button(AppUpdater.checkTitle, action: model.checkForEvergreenUpdates)
                        .disabled(!model.canCheckForEvergreenUpdates)
                        .accessibilityIdentifier("settings.checkForEvergreenUpdates")
                }
                if let message = model.evergreenUpdateAvailabilityMessage {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Evergreen Updates")
            } footer: {
                Text("Use Schedule to manage automatic updates for other apps.")
            }
            Section {
                Toggle("Show \(AppInfo.displayName) in the menu bar", isOn: $model.showMenuBar)
                    .disabled(model.hideDockIcon)
                Toggle("Hide the Dock icon", isOn: $model.hideDockIcon)
            } header: {
                Text("Menu Bar and Dock")
            } footer: {
                Text("With the Dock icon hidden, open \(AppInfo.displayName) from the menu bar.")
            }
            if model.telemetry.isConfigured {
                @Bindable var telemetry = model.telemetry
                Section {
                    Toggle("Share anonymous usage", isOn: $telemetry.isEnabled)
                        .accessibilityIdentifier("settings.telemetry")
                } header: {
                    Text("Privacy")
                } footer: {
                    Text("PostHog receives a random ID, Evergreen version, launches, panes viewed, setup completion, and update outcomes with approximate counts. Update problems, including scheduled ones, use a separate random ID per event and include the updater, problem type, and a hashed code that can identify known software. Names, paths, and error messages stay on this Mac.")
                }
            }
            Section {
                DisclosureGroup("Advanced") {
                    LabeledContent("Configuration file") {
                        HStack {
                            Text(model.config.store.url.path)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(model.config.store.url.path)
                                .textSelection(.enabled)
                            Button("Show in Finder", action: model.revealConfigInFinder)
                        }
                    }
                    if let diagnostic = model.config.diagnostic {
                        LabeledContent("Last settings error") {
                            Text(diagnostic).textSelection(.enabled)
                        }
                    }
                    if let diagnostic = model.scheduler.error {
                        LabeledContent("Schedule diagnostic") {
                            Text(diagnostic).textSelection(.enabled)
                        }
                    }
                    PathField(title: "Report and run-state folder", prompt: "Default", path: $draftStateFolder)
                    Text("Default: \(HistoryStore.defaultStateDirectory.path)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Text("If you run Evergreen from a scheduled job, use the same folder there so run history stays in sync.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack {
                        if model.activity.isBusy {
                            Text(model.busyReason ?? "Available when the current activity finishes.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Apply Folder") {
                            model.stateDirectoryPath = draftStateFolder
                            Task { await model.bootstrap() }
                        }
                        .disabled(model.activity.isBusy || draftStateFolder == model.stateDirectoryPath)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            draftStateFolder = model.stateDirectoryPath
            model.loginItem.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.loginItem.refresh()
        }
        .sheet(isPresented: $showingSetup) { SetupView(model: model) }
        .alert("Couldn’t Change Start at Login", isPresented: Binding(
            get: { loginItemError != nil }, set: { if !$0 { loginItemError = nil } }
        )) {
            Button("OK") { loginItemError = nil }
        } message: {
            Text(loginItemError ?? "")
        }
    }
}

private struct PathField: View {
    let title: String
    let prompt: String
    @Binding var path: String

    var body: some View {
        LabeledContent(title) {
            HStack {
                TextField(title, text: $path, prompt: Text(prompt))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .help(path.isEmpty ? prompt : path)
                Button("Choose…", action: choose)
                Button {
                    path = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Reset to default")
                .accessibilityLabel("Reset \(title) to default")
                .opacity(path.isEmpty ? 0 : 1)
                .disabled(path.isEmpty)
            }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = true
        panel.showsHiddenFiles = true
        if !path.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)

        }
        if panel.runModal() == .OK, let url = panel.url { path = url.path }
    }
}

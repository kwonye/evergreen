import AppKit
import EvergreenKit
import SwiftUI
import UniformTypeIdentifiers

struct WhitelistView: View {
    let config: ConfigModel
    let inventory: InventoryModel
    let addRequest: Int
    var canEdit: Bool = true
    var busyReason: String? = nil

    @Environment(\.undoManager) private var undoManager
    @State private var selection = Set<String>()
    @State private var sheet: AddSheet?
    @State private var openPanelError: String?

    private var isEditable: Bool { config.canEdit && canEdit }

    enum AddSheet: String, Identifiable {
        case runningApp, manual
        var id: String { rawValue }
    }

    var body: some View {
        content
            .navigationTitle("Whitelist")
            .toolbar {
                ToolbarItemGroup {
                    addMenu
                    if !selection.isEmpty {
                        Button {
                            removeSelected()
                        } label: {
                            Label("Remove", systemImage: "minus")
                        }
                        .help("Remove the selected entries (⌫)")
                        .disabled(!isEditable)
                    }
                }
            }
            .sheet(item: $sheet) { sheet in
                switch sheet {
                case .runningApp:
                    AddRunningAppSheet(config: config, inventory: inventory, undoManager: undoManager, canEdit: isEditable)
                case .manual:
                    AddPatternSheet(config: config, inventory: inventory, undoManager: undoManager, canEdit: isEditable)
                }
            }
            .alert("Couldn’t Add App", isPresented: Binding(
                get: { openPanelError != nil }, set: { if !$0 { openPanelError = nil } })
            ) {
                Button("OK") { openPanelError = nil }
            } message: {
                Text(openPanelError ?? "")
            }
            .onChange(of: addRequest) {
                if isEditable { sheet = .manual }
            }
            .onChange(of: config.entries) {
                selection.formIntersection(config.patterns)
            }
    }

    @ViewBuilder
    private var content: some View {
        if let error = config.loadError {
            ContentUnavailableView {
                Label("Can’t Open Saved Settings", systemImage: "doc.badge.exclamationmark")
            } description: {
                Text("\(error) See General › Advanced in Settings for details.")
            } actions: {
                Button("Reload") { config.reload() }
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    EvergreenHeroBanner(
                        eyebrow: "Protection",
                        title: config.entries.isEmpty
                            ? "Whitelist"
                            : "\(config.entries.count) protected \(config.entries.count == 1 ? "rule" : "rules")",
                        subtitle: "Apps and patterns listed here are never checked, quit, updated, or relaunched."
                    ) {
                        HStack(spacing: 10) {
                            Button {
                                sheet = .manual
                            } label: {
                                Label("Add Pattern…", systemImage: "asterisk")
                            }
                            .buttonStyle(HeroButtonStyle(prominent: false))
                            .disabled(!isEditable)
                            .help(!isEditable ? (busyReason ?? "") : "")

                            Button(action: chooseInstalledApp) {
                                Label("Add App…", systemImage: "plus")
                            }
                            .buttonStyle(HeroButtonStyle(prominent: true))
                            .disabled(!isEditable)
                            .help(!isEditable ? (busyReason ?? "") : "")
                        }
                    }

                    if config.canEdit && !isEditable {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(busyReason ?? "Wait for the current activity to finish before editing the whitelist.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    if config.entries.isEmpty {
                        EvergreenCard {
                            VStack(spacing: 18) {
                                Image(systemName: "checkmark.shield.fill")
                                    .font(.system(size: 34))
                                    .foregroundStyle(EvergreenTheme.accent.opacity(0.85))
                                    .accessibilityHidden(true)
                                VStack(spacing: 5) {
                                    Text("No Whitelisted Apps")
                                        .font(.headline)
                                    Text("Choose apps you want Evergreen to leave untouched during manual and scheduled runs.")
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.center)
                                        .frame(maxWidth: 420)
                                }
                                HStack(spacing: 10) {
                                    Button {
                                        sheet = .runningApp
                                    } label: {
                                        Label("Running App…", systemImage: "macwindow")
                                    }
                                    .buttonStyle(.bordered)
                                    .disabled(inventory.candidatesForWhitelist.isEmpty || !isEditable)

                                    Button(action: chooseInstalledApp) {
                                        Label("Installed App…", systemImage: "folder")
                                    }
                                    .buttonStyle(RowPrimaryButtonStyle())
                                    .disabled(!isEditable)

                                    Button {
                                        sheet = .manual
                                    } label: {
                                        Label("Bundle ID or Pattern…", systemImage: "asterisk")
                                    }
                                    .buttonStyle(.bordered)
                                    .disabled(!isEditable)
                                }
                            }
                            .padding(.vertical, 44)
                            .padding(.horizontal, 24)
                            .frame(maxWidth: .infinity)
                        }
                    } else {
                        EvergreenCard {
                            ForEach(Array(config.entries.enumerated()), id: \.element.id) { index, entry in
                                if index > 0 {
                                    Rectangle()
                                        .fill(EvergreenTheme.rowDivider)
                                        .frame(height: 0.5)
                                        .padding(.leading, 62)
                                }
                                WhitelistRow(
                                    entry: entry,
                                    matches: inventory.matches(for: entry.pattern),
                                    canEdit: isEditable,
                                    remove: { config.remove([entry.pattern], undoManager: undoManager) }
                                )
                                .contextMenu {
                                    Button("Remove from Whitelist") {
                                        config.remove([entry.pattern], undoManager: undoManager)
                                    }
                                    .disabled(!isEditable)
                                    Button("Copy") {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(entry.pattern, forType: .string)
                                    }
                                }
                            }
                        }
                        Text("Tip: Right-click any app in the Apps pane to add or remove it from your whitelist.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                    }
                }
                .padding(24)
                .frame(maxWidth: EvergreenTheme.maxContentWidth)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private var addMenu: some View {
        Menu {
            Button("Running App…") { sheet = .runningApp }
                .disabled(inventory.candidatesForWhitelist.isEmpty)
            Button("Installed App…", action: chooseInstalledApp)
            Divider()
            Button("Bundle ID or Pattern…") { sheet = .manual }
        } label: {
            Label("Add", systemImage: "plus")
        }
        .help("Add to whitelist (⌘N for a bundle ID or pattern)")
        .disabled(!isEditable)
    }

    private func removeSelected() {
        guard isEditable, !selection.isEmpty else { return }
        config.remove(selection, undoManager: undoManager)
        selection.removeAll()
    }

    private func chooseInstalledApp() {
        let panel = NSOpenPanel()
        panel.title = "Choose Apps to Whitelist"
        panel.prompt = "Whitelist"
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.treatsFilePackagesAsDirectories = false
        guard panel.runModal() == .OK else { return }
        var bundleIDs: [String] = []
        var unreadable: [String] = []
        for url in panel.urls {
            if let bundleID = Bundle(url: url)?.bundleIdentifier, !bundleID.isEmpty {
                bundleIDs.append(bundleID)
            } else {
                unreadable.append(url.lastPathComponent)
            }
        }
        if !bundleIDs.isEmpty { config.add(bundleIDs, undoManager: undoManager) }
        if !unreadable.isEmpty {
            openPanelError = "No bundle identifier found in: " + unreadable.joined(separator: ", ")
        }
    }
}

private struct WhitelistRow: View {
    let entry: WhitelistEntry
    let matches: [InventoryApp]
    let canEdit: Bool
    let remove: () -> Void
    @State private var isHovered = false

    private var isPattern: Bool { Whitelist.isGlob(entry.pattern) }
    private var installed: ResolvedApp? { IconStore.shared.app(forBundleID: entry.pattern) }

    private var displayName: String? {
        if isPattern { return nil }
        return matches.first?.name ?? installed?.name
    }

    var body: some View {
        HStack(spacing: 14) {
            if isPattern {
                Image(systemName: "asterisk")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(EvergreenTheme.accent)
                    .frame(width: 34, height: 34)
                    .background(EvergreenTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .accessibilityHidden(true)
            } else {
                ZStack(alignment: .bottomTrailing) {
                    AppIconView(path: matches.first?.path ?? installed?.url.path, size: 34)
                    if !matches.isEmpty {
                        Circle()
                            .fill(EvergreenTheme.accent)
                            .frame(width: 8, height: 8)
                            .overlay(Circle().stroke(EvergreenTheme.canvasBackground, lineWidth: 1.5))
                            .help("Running")
                    }
                }
                .frame(width: 34, height: 34)
            }
            VStack(alignment: .leading, spacing: 2) {
                if let displayName {
                    Text(displayName)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    Text(entry.pattern)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text(entry.pattern)
                        .font(.body.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(matchSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .help(entry.pattern)

            Spacer(minLength: 8)

            if entry.source == .exclude {
                TagBadge(title: "Legacy “exclude”", symbol: "clock", tint: .secondary)
                    .help("Listed under the legacy “exclude” key. Still honoured; removing it edits that key.")
            }
            if isPattern {
                TagBadge(title: "Pattern", symbol: "asterisk", tint: EvergreenTheme.accent)
            } else if installed == nil && matches.isEmpty {
                TagBadge(title: "Not Found", symbol: "questionmark.app", tint: .secondary)
                    .help("No app with this bundle ID is running or registered with Launch Services.")
            }

            if canEdit {
                Button(action: remove) {
                    Image(systemName: "trash")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(isHovered ? 1 : 0.45)
                .help("Remove from Whitelist")
                .accessibilityLabel("Remove \(displayName ?? entry.pattern) from Whitelist")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(isHovered ? EvergreenTheme.rowHover : .clear)
        .onHover { isHovered = $0 }
        .accessibilityElement(children: .combine)
    }

    private var matchSummary: String {
        guard isPattern else { return "Not running" }
        switch matches.count {
        case 0: return "Matches no running apps"
        case 1...3: return "Matches " + matches.map(\.name).joined(separator: ", ")
        default: return "Matches \(matches.prefix(3).map(\.name).joined(separator: ", ")) and \(matches.count - 3) more"
        }
    }
}

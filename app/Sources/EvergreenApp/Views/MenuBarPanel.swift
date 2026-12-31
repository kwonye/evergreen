import AppKit
import EvergreenKit
import SwiftUI

struct MenuBarPanel: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismiss) private var dismiss

    private var pendingAppUpdates: Int {
        model.updates.updateCount(in: .software)
    }

    private var pendingPackageUpdates: Int {
        model.hasPackageManagers ? model.updates.updateCount(in: .packages) : 0
    }

    var body: some View {
        let count = model.updates.allBatchCandidates.count
        let request = UpdateReviewRequest.menuBar(hasPackageManagers: model.hasPackageManagers)
        let reviewDisabled = model.updates.reviewDisabledReason(request, count: count)
        let runStatus = MenuBarRunStatus(isInstalling: model.updates.installingID != nil,
                                         isChecking: model.updates.isChecking,
                                         isRunningSchedule: model.scheduler.isBusy,
                                         missedUpdateCount: model.scheduler.missed?.updateCount,
                                         latestReport: model.history.latest, isReady: model.isEngineReady)
        let reviewMessage = runStatus.reviewMessage
        let totalPending = pendingAppUpdates + pendingPackageUpdates

        VStack(alignment: .leading, spacing: 0) {
            // Pine header
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Image(systemName: "tree.fill")
                        .font(.subheadline.weight(.semibold))
                    Text(AppInfo.displayName)
                        .font(.system(.headline, design: .serif))
                    Spacer()
                    if totalPending > 0 {
                        Text("\(totalPending) available")
                            .font(.caption2.weight(.semibold))
                            .monospacedDigit()
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .foregroundStyle(Color(red: 0.05, green: 0.18, blue: 0.13))
                            .background(.white.opacity(0.92), in: Capsule())
                    }
                }
                Text(model.busyReason ?? (model.scheduler.waitingForNetwork ? "Scheduled updates are waiting for a network connection." : runStatus.message))
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.80))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background {
                ZStack(alignment: .trailing) {
                    EvergreenTheme.heroGradient
                    GrowthRings()
                        .frame(width: 110)
                        .mask(LinearGradient(colors: [.clear, .white], startPoint: .leading, endPoint: .trailing))
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                menuRow(model.updates.reviewState.isPreparing ? "Preparing Review…" : "Update All…", icon: "arrow.down.circle.fill",
                        badge: reviewDisabled == nil && count > 0 ? count : nil, accent: true) {
                    if model.updates.requestReview(request) { showWindow(model.defaultUpdatesSection) }
                }
                .disabled(reviewDisabled != nil)
                .help(reviewDisabled ?? "Check again and review all app and package updates")
                .accessibilityHint(reviewDisabled ?? "Checks again and opens a review across apps and packages.")
                .accessibilityIdentifier("menuBar.updateAll")

                menuRow("Open \(AppInfo.displayName)", icon: "macwindow", badge: totalPending > 0 ? totalPending : nil) {
                    showWindow(model.updates.reviewState.isActive ? nil : model.defaultUpdatesSection)
                }
                .accessibilityIdentifier("menuBar.open")

                if model.hasPackageManagers && pendingPackageUpdates > 0 {
                    menuRow("Package Updates", icon: "shippingbox", badge: pendingPackageUpdates) {
                        showWindow(.packages)
                    }
                }

                if let missed = model.scheduler.missed {
                    menuRow("Run Updates Now", icon: "arrow.triangle.2.circlepath", accent: true) {
                        showWindow(missed.scope == .brew ? .packages : (missed.scope == .both ? model.defaultUpdatesSection : .updates))
                        Task { await model.scheduler.runMissedNow(expectedAt: missed.scheduledAt) }
                    }
                    .disabled(!model.updates.canCheck)
                    .accessibilityIdentifier("menuBar.runMissedUpdates")
                    if !model.updates.canCheck {
                        unavailableReason(model.busyReason ?? "Available when Evergreen is ready and no updates are running.")
                    }
                }

                menuRow("Check for Other App Updates", icon: "arrow.down.app") {
                    showWindow(.updates)
                    Task {
                        await model.startIfNeeded()
                        await model.updates.check()
                    }
                }
                .disabled(!model.updates.canCheck)
                .accessibilityIdentifier("menuBar.checkForUpdates")

                if let version = model.selfUpdate.readyVersion {
                    menuRow("Install Evergreen \(version) and Reopen", icon: "arrow.down.circle", accent: true) {
                        dismiss()
                        model.installEvergreenUpdateNow()
                    }
                    .disabled(!model.selfUpdate.canInstallNow)
                    .accessibilityIdentifier("menuBar.installEvergreenUpdate")
                } else {
                    menuRow(AppUpdater.checkTitle, icon: "arrow.clockwise") {
                        dismiss()
                        NSApp.activate()
                        model.checkForEvergreenUpdates()
                    }
                    .disabled(!model.canCheckForEvergreenUpdates)
                    .accessibilityIdentifier("menuBar.checkForEvergreenUpdates")
                }
                if let message = model.evergreenUpdateAvailabilityMessage {
                    unavailableReason(message)
                }

                menuRow(reviewMessage == nil ? "History" : "Review in History",
                        icon: reviewMessage == nil ? "clock.arrow.circlepath" : "exclamationmark.circle",
                        accent: reviewMessage != nil) {
                    model.history.requestedReview = runStatus.reviewReport
                    showWindow(.history)
                }
                .accessibilityValue(reviewMessage.map { "Last update run: \($0)" } ?? "")
                .accessibilityIdentifier("menuBar.history")
            }
            .padding(6)

            Divider().opacity(0.6)

            VStack(alignment: .leading, spacing: 2) {
                menuRow("Settings…", icon: "gearshape", shortcut: "⌘,") {
                    dismiss()
                    openSettings()
                    NSApp.activate()
                }
                .accessibilityIdentifier("menuBar.settings")

                menuRow("Quit \(AppInfo.displayName)", icon: "power", shortcut: "⌘Q") {
                    NSApp.terminate(nil)
                }
                .disabled(model.isApplying)
                .accessibilityIdentifier("menuBar.quit")
                if model.isApplying {
                    unavailableReason("You can quit after the current update finishes.")
                }
            }
            .padding(6)
        }
        .frame(width: 280)
        .task {
            let wasReady = model.isEngineReady
            await model.startIfNeeded()
            if wasReady { model.refreshOnReturn() }
        }
    }

    private func unavailableReason(_ reason: String) -> some View {
        Text(reason)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10)
            .padding(.bottom, 4)
    }

    private func menuRow(_ title: String, icon: String, badge: Int? = nil, shortcut: String? = nil,
                         accent: Bool = false, perform: @escaping () -> Void) -> some View {
        MenuBarActionRow(title: title, icon: icon, badge: badge, shortcut: shortcut, accent: accent, action: perform)
    }

    private func showWindow(_ section: SidebarSection? = nil) {
        if let section { model.selection = section }
        dismiss()
        openWindow(id: "main")
        NSApp.activate()
    }
}

private struct MenuBarActionRow: View {
    let title: String
    let icon: String
    let badge: Int?
    let shortcut: String?
    let accent: Bool
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: icon)
                    .font(.callout)
                    .foregroundStyle(accent ? EvergreenTheme.accent : .secondary)
                    .frame(width: 18)
                Text(title)
                    .font(.callout)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if let badge {
                    Text("\(badge)")
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .foregroundStyle(EvergreenTheme.accent)
                        .background(EvergreenTheme.accent.opacity(0.14), in: Capsule())
                } else if let shortcut {
                    Text(shortcut)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isHovered && isEnabled ? EvergreenTheme.rowHover : .clear)
            )
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.45)
        .onHover { isHovered = $0 }
    }
}

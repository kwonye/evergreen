import AppKit
import EvergreenKit
import SwiftUI

struct MenuBarPanel: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let runStatus = MenuBarRunStatus(isInstalling: model.updates.installingID != nil,
                                         isChecking: model.updates.isChecking,
                                         isRunningSchedule: model.scheduler.isBusy,
                                         missedUpdateCount: model.scheduler.missed?.updateCount,
                                         latestReport: model.history.latest, isReady: model.isEngineReady)
        let reviewMessage = runStatus.reviewMessage
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Label(AppInfo.displayName, systemImage: "tree.fill")
                    .font(.headline)
                Text(runStatus.message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                action("Open \(AppInfo.displayName)", icon: "macwindow") { showWindow() }
                    .accessibilityIdentifier("menuBar.open")
                if let missed = model.scheduler.missed {
                    action("Run Updates Now", icon: "arrow.triangle.2.circlepath") {
                        showWindow(missed.scope == .brew ? .brew : .updates)
                        Task { await model.scheduler.runMissedNow(expectedAt: missed.scheduledAt) }
                    }
                    .disabled(!model.updates.canCheck)
                    .accessibilityIdentifier("menuBar.runMissedUpdates")
                    if !model.updates.canCheck {
                        unavailableReason("Available when Evergreen is ready and no updates are running.")
                    }
                }
                action("Check for Other App Updates", icon: "arrow.down.app") {
                    showWindow(.updates)
                    Task {
                        await model.startIfNeeded()
                        await model.updates.check()
                    }
                }
                .accessibilityIdentifier("menuBar.checkForUpdates")
                action(AppUpdater.checkTitle, icon: "arrow.clockwise") {
                    dismiss()
                    NSApp.activate()
                    model.checkForEvergreenUpdates()
                }
                .disabled(!model.canCheckForEvergreenUpdates)
                .accessibilityIdentifier("menuBar.checkForEvergreenUpdates")
                if let message = model.evergreenUpdateAvailabilityMessage {
                    unavailableReason(message)
                }
                action(reviewMessage == nil ? "History" : "Review in History",
                       icon: reviewMessage == nil ? "clock.arrow.circlepath" : "exclamationmark.circle") {
                    model.history.requestedReview = runStatus.reviewReport
                    showWindow(.history)
                }
                .accessibilityValue(reviewMessage.map { "Last update run: \($0)" } ?? "")
                .accessibilityIdentifier("menuBar.history")
            }
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                action("Settings…", icon: "gearshape") {
                    dismiss()
                    openSettings()
                    NSApp.activate()
                }
                .accessibilityIdentifier("menuBar.settings")
                action("Quit \(AppInfo.displayName)", icon: "power") { NSApp.terminate(nil) }
                    .disabled(model.isApplying)
                    .accessibilityIdentifier("menuBar.quit")
                if model.isApplying {
                    unavailableReason("You can quit after the current update finishes.")
                }
            }
        }
        .padding(14)
        .frame(width: 260)
        .task {
            let wasReady = model.isEngineReady
            await model.startIfNeeded()
            if wasReady && !model.isApplying { await model.history.refresh() }
        }
    }

    private func unavailableReason(_ reason: String) -> some View {
        Text(reason)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func action(_ title: String, icon: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Label(title, systemImage: icon)
                .labelStyle(.titleAndIcon)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 3)
        }
        .buttonStyle(.bordered)
    }

    private func showWindow(_ section: SidebarSection? = nil) {
        if let section { model.selection = section }
        dismiss()
        openWindow(id: "main")
        NSApp.activate()
    }
}

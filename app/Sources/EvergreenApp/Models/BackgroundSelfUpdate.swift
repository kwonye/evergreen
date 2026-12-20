import AppKit
import EvergreenKit
import Foundation

/// Before the background agent starts a scheduled run, Evergreen updates itself so the run uses the latest version.
/// An open Evergreen does that and reopens, and the agent waits for its check and quits while it installs. When
/// Evergreen is closed, the agent installs the update itself and leaves Evergreen closed. Either way the next agent
/// launch, on the new version, starts the run.
@MainActor
struct BackgroundSelfUpdate {
    enum Decision: Equatable {
        /// Start the scheduled run now.
        case run
        /// Exit. The next agent launch starts the run on the newer version.
        case later
        /// Sparkle installs the update once the agent quits.
        case installing
    }

    let version: String
    /// The version of the Evergreen app on disk, which an update replaces while this agent runs.
    let installedVersion: () -> String?
    let appIsOpen: () -> Bool
    /// The open app has checked for a newer Evergreen before this run.
    let appChecked: () -> Bool
    /// The open app is installing a newer Evergreen.
    let appInstalling: () -> Bool
    let installHere: () async -> Bool
    /// With the default pause, the agent waits up to ten minutes for an open Evergreen, then runs anyway.
    var attempts = 600
    var pause: () async -> Void = { try? await Task.sleep(for: .seconds(1)) }

    func decide() async -> Decision {
        for _ in 0..<attempts {
            guard installedVersion() == version, !appInstalling() else { return .later }
            if appChecked() { return .run }
            if !appIsOpen() { return await installHere() ? .installing : .run }
            await pause()
        }
        return .run
    }
}

extension BackgroundSelfUpdate {
    static let checkTimeout: Duration = .seconds(300)
    private static var keptUntilQuit: [AnyObject] = []

    /// What the background agent does before a scheduled run that's due now.
    static func decision(client: EngineClient) async -> Decision {
        guard AppUpdater.installsAutomatically, let slot = try? await client.scheduledRunDue() else { return .run }
        guard await EngineClient.networkReady() else { return .later }
        let bundleID = Bundle.main.bundleIdentifier ?? AppInfo.bundleIdentifier
        let appIsOpen = {
            NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).contains {
                $0.processIdentifier != getpid() && !$0.isTerminated && $0.activationPolicy != .prohibited
            }
        }
        let infoPlist = Bundle.main.bundleURL.appendingPathComponent("Contents/Info.plist")
        return await BackgroundSelfUpdate(
            version: AppInfo(infoDictionary: Bundle.main.infoDictionary).shortVersion,
            installedVersion: {
                (NSDictionary(contentsOf: infoPlist) as? [String: Any]).map { AppInfo(infoDictionary: $0).shortVersion }
            },
            appIsOpen: appIsOpen,
            appChecked: { client.checkedSelfUpdate(before: slot) },
            appInstalling: { client.isInstallingSelfUpdate() },
            installHere: { await installWhileClosed(client: client, appIsOpen: appIsOpen) }
        ).decide()
    }

    /// Evergreen is closed, so the agent installs the update and doesn't open Evergreen afterward.
    private static func installWhileClosed(client: EngineClient, appIsOpen: () -> Bool) async -> Bool {
        guard let lock = client.holdRunLock() else { return false }
        var install: (() -> Void)?
        let updater = AppUpdater(relaunches: false) { _, handler in install = handler }
        await updater.checkNow(timeout: checkTimeout)
        guard let install, !appIsOpen() else {
            lock.release()
            return false
        }
        // Sparkle replaces the app once the agent quits, which also releases the run lock.
        keptUntilQuit = [updater, lock]
        install()
        return true
    }
}

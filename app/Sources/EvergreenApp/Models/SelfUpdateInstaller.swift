import EvergreenKit
import Foundation
import Observation

/// Installs a downloaded Evergreen update at a quiet moment rather than waiting for Evergreen to quit, which a
/// menu bar app rarely does. Quiet means no update run in this app or in another Evergreen process (the scheduled
/// background agent or the command line), and nobody using Evergreen. Evergreen then reopens on the new version.
@MainActor
@Observable
final class SelfUpdateInstaller {
    /// The downloaded version waiting to be installed.
    private(set) var readyVersion: String?
    private(set) var isInstalling = false
    @ObservationIgnored private var install: (() -> Void)?
    @ObservationIgnored private var hold: RunLockHold?
    @ObservationIgnored private var checkedSlot: Date?
    @ObservationIgnored private var isCheckingBeforeRun = false
    @ObservationIgnored private let isApplying: () -> Bool
    @ObservationIgnored private let isInUse: () -> Bool
    @ObservationIgnored private let holdRunLock: () -> RunLockHold?
    @ObservationIgnored private let willInstall: (_ version: String, _ quietly: Bool) -> Void
    @ObservationIgnored private let retryDelay: Duration

    init(isApplying: @escaping () -> Bool, isInUse: @escaping () -> Bool,
         holdRunLock: @escaping () -> RunLockHold?,
         willInstall: @escaping (_ version: String, _ quietly: Bool) -> Void = { _, _ in },
         retryDelay: Duration = .seconds(120)) {
        self.isApplying = isApplying
        self.isInUse = isInUse
        self.holdRunLock = holdRunLock
        self.willInstall = willInstall
        self.retryDelay = retryDelay
    }

    func ready(version: String, install: @escaping () -> Void) {
        readyVersion = version
        self.install = install
        installIfQuiet()
    }

    /// Called when an update arrives and then periodically, so the update goes in once Evergreen is idle.
    @discardableResult
    func installIfQuiet() -> Bool {
        guard !isInUse() else { return false }
        return start(quietly: true)
    }

    /// The person asked to install now. A run still comes first.
    @discardableResult
    func installNow() -> Bool {
        start(quietly: false)
    }

    var canInstallNow: Bool { install != nil && !isInstalling && !isApplying() }

    /// Before a scheduled run, installs a newer Evergreen first, even while someone is using Evergreen, so the run
    /// uses it: Evergreen reopens and starts the run then. `check` looks for an update and waits for its download;
    /// it's nil when Evergreen doesn't install its own updates automatically. True while the check or the install is
    /// under way, when the run has to wait.
    func updateBeforeRun(scheduledFor slot: Date, check: (() async -> Void)?) async -> Bool {
        if isInstalling || isCheckingBeforeRun { return true }
        guard let check, checkedSlot != slot, !isApplying(), let lock = holdRunLock() else { return false }
        // Holding the run lock keeps the background agent and the command line from starting this run meanwhile.
        checkedSlot = slot
        isCheckingBeforeRun = true
        if install == nil { await check() }
        isCheckingBeforeRun = false
        if start(quietly: true, holding: lock) { return true }
        lock.release()
        return false
    }

    private func start(quietly: Bool, holding held: RunLockHold? = nil) -> Bool {
        guard let install, let readyVersion, !isInstalling, !isApplying(), let lock = held ?? holdRunLock() else {
            return false
        }
        // Holding the run lock keeps the background agent and the command line from starting a run while Sparkle
        // replaces the app. Quitting releases it.
        hold = lock
        isInstalling = true
        willInstall(readyVersion, quietly)
        install()
        // Sparkle quits Evergreen now. If something keeps Evergreen open, let runs start again and retry later;
        // Sparkle accepts the same install handler more than once.
        let delay = retryDelay
        Task { [weak self] in
            try? await Task.sleep(for: delay)
            self?.finishAttempt()
        }
        return true
    }

    private func finishAttempt() {
        hold?.release()
        hold = nil
        isInstalling = false
    }
}

/// Remembers whether Evergreen's window was open when it installed its own update in the background, so the
/// reopened app looks the way it did: Sparkle's relaunch would otherwise open the window over someone's work.
enum SelfUpdateRelaunch {
    static let key = "selfUpdateRelaunch"
    static let lifetime: TimeInterval = 600

    static func record(version: String, windowOpen: Bool, at now: Date = Date(), defaults: UserDefaults = .standard) {
        defaults.set(["version": version, "windowOpen": windowOpen, "at": now.timeIntervalSince1970] as [String: Any],
                     forKey: key)
    }

    /// True once, for the launch that installed `version` within ten minutes of the record, when the window was
    /// closed before the update. A later or unrelated launch opens normally.
    static func keepsWindowClosed(version: String, now: Date = Date(), defaults: UserDefaults = .standard) -> Bool {
        guard let record = defaults.dictionary(forKey: key) else { return false }
        defaults.removeObject(forKey: key)
        guard record["version"] as? String == version, let at = record["at"] as? TimeInterval,
              (0..<lifetime).contains(now.timeIntervalSince1970 - at) else { return false }
        return record["windowOpen"] as? Bool == false
    }
}

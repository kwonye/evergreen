import Combine
import Foundation
import Observation
import Sparkle

@MainActor
@Observable
final class AppUpdater {
    private let controller: SPUStandardUpdaterController?
    @ObservationIgnored private let delegate: ReadyUpdateDelegate
    @ObservationIgnored private var observations = Set<AnyCancellable>()
    private(set) var canCheck = false
    private(set) var automaticallyChecks = false
    private(set) var automaticallyInstalls = false
    private(set) var allowsAutomaticUpdates = false

    static let checkTitle = "Check for Evergreen Updates…"
    static let hasFeed = if let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String {
        !feed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    } else {
        false
    }

    var canEnableAutomaticInstallation: Bool { automaticallyChecks && allowsAutomaticUpdates }

    /// Evergreen downloads and installs its own updates without asking, as it does by default.
    static var installsAutomatically: Bool {
        guard hasFeed else { return false }
        let settings = SPUUpdaterSettings(hostBundle: .main)
        return settings.automaticallyChecksForUpdates && settings.allowsAutomaticUpdates
            && settings.automaticallyDownloadsUpdates
    }

    /// `onReady` receives a downloaded update's version and the handler that installs it and, when `relaunches`,
    /// reopens Evergreen. Sparkle calls it only while automatic installation is on, and still installs the update
    /// on quit.
    init(relaunches: Bool = true, onReady: @escaping (_ version: String, _ install: @escaping () -> Void) -> Void) {
        delegate = ReadyUpdateDelegate(relaunches: relaunches, onReady: onReady)
        guard Self.hasFeed else {
            controller = nil
            return
        }

        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: delegate, userDriverDelegate: nil)
        self.controller = controller
        let updater = controller.updater
        updater.publisher(for: \.canCheckForUpdates).sink { [weak self] in self?.canCheck = $0 }
            .store(in: &observations)
        updater.publisher(for: \.automaticallyChecksForUpdates).sink { [weak self] in self?.automaticallyChecks = $0 }
            .store(in: &observations)
        updater.publisher(for: \.automaticallyDownloadsUpdates).sink { [weak self] in self?.automaticallyInstalls = $0 }
            .store(in: &observations)
        updater.publisher(for: \.allowsAutomaticUpdates).sink { [weak self] in self?.allowsAutomaticUpdates = $0 }
            .store(in: &observations)
        controller.startUpdater()
    }

    func check() {
        controller?.checkForUpdates(nil)
    }

    /// Checks for an update in the background and returns once Sparkle has found none, failed, or downloaded one and
    /// passed it to `onReady`, or after `timeout`. An update check that's already under way counts.
    func checkNow(timeout: Duration) async {
        guard let updater = controller?.updater else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let waiter = delegate.wait(continuation)
            if !updater.sessionInProgress { updater.checkForUpdatesInBackground() }
            Task { [delegate] in
                try? await Task.sleep(for: timeout)
                delegate.resume(waiter)
            }
        }
    }

    func setAutomaticChecks(_ enabled: Bool) {
        controller?.updater.automaticallyChecksForUpdates = enabled
    }

    func setAutomaticInstallation(_ enabled: Bool) {
        guard canEnableAutomaticInstallation else { return }
        controller?.updater.automaticallyDownloadsUpdates = enabled
    }
}

/// Sparkle holds its delegate weakly, so `AppUpdater` keeps this one.
@MainActor
private final class ReadyUpdateDelegate: NSObject, SPUUpdaterDelegate {
    private let relaunches: Bool
    private let onReady: (String, @escaping () -> Void) -> Void
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    init(relaunches: Bool, onReady: @escaping (String, @escaping () -> Void) -> Void) {
        self.relaunches = relaunches
        self.onReady = onReady
    }

    func wait(_ continuation: CheckedContinuation<Void, Never>) -> UUID {
        let id = UUID()
        waiters[id] = continuation
        return id
    }

    func resume(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume()
    }

    private func resumeAll() {
        let waiting = waiters.values
        waiters = [:]
        waiting.forEach { $0.resume() }
    }

    /// Without this, a downloaded update waits until Evergreen quits, which a menu bar app rarely does.
    /// Returning true hands the timing to `SelfUpdateInstaller`. Sparkle still installs on quit if that comes first.
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        onReady(item.displayVersionString, immediateInstallHandler)
        resumeAll()
        return true
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        resumeAll()
    }

    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool {
        relaunches
    }
}

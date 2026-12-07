import Foundation

/// How the app and the background agent take turns while Evergreen updates itself. Both read and write these records
/// in the state directory.
///
/// Before a scheduled run, the app checks for a newer Evergreen and installs it first, then records that it checked,
/// so the agent starts the run after that check, on the latest version.
///
/// While the app installs a newer Evergreen, agents stay closed: the agent runs from the same app bundle, and while one
/// runs, macOS sends the request to reopen Evergreen to it instead of opening the app.
extension EngineClient {
    /// An install that hasn't reopened Evergreen after this long has failed, and agents run again.
    static let selfUpdateInstallLifetime: TimeInterval = 120

    private struct ScheduledCheck: Codable {
        let scheduledAt: Date
    }

    private struct Install: Codable {
        let startedAt: Date
    }

    private nonisolated var selfUpdateCheckURL: URL { stateDirectory.appendingPathComponent("self-update-check.json") }
    private nonisolated var selfUpdateInstallURL: URL { stateDirectory.appendingPathComponent("self-update-install.json") }

    public nonisolated func recordSelfUpdateCheck(before slot: Date) throws {
        try NativeState(directory: stateDirectory).write(JSONEncoder().encode(ScheduledCheck(scheduledAt: slot)),
                                                         to: selfUpdateCheckURL)
    }

    /// True once the app has checked for a newer Evergreen before the run scheduled at `slot`.
    public nonisolated func checkedSelfUpdate(before slot: Date) -> Bool {
        guard let data = try? Data(contentsOf: selfUpdateCheckURL),
              let check = try? JSONDecoder().decode(ScheduledCheck.self, from: data) else { return false }
        return check.scheduledAt == slot
    }

    public nonisolated func recordSelfUpdateInstall(at now: Date = Date()) throws {
        try NativeState(directory: stateDirectory).write(JSONEncoder().encode(Install(startedAt: now)),
                                                         to: selfUpdateInstallURL)
    }

    /// The reopened app clears the record.
    public nonisolated func clearSelfUpdateInstall() {
        try? FileManager.default.removeItem(at: selfUpdateInstallURL)
    }

    public nonisolated func isInstallingSelfUpdate(at now: Date = Date()) -> Bool {
        guard let data = try? Data(contentsOf: selfUpdateInstallURL),
              let install = try? JSONDecoder().decode(Install.self, from: data) else { return false }
        return (0..<Self.selfUpdateInstallLifetime).contains(now.timeIntervalSince(install.startedAt))
    }
}

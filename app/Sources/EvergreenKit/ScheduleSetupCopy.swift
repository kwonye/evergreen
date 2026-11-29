/// Keeps the setup guidance aligned with the actual controls in the Schedule tab.
public enum ScheduleSetupCopy {
    public static func backgroundToggleTitle(appName: String) -> String {
        "Run in background when \(appName) is closed"
    }

    public static let approvalTitle = "Approve in Login Items"

    /// Footer for the Schedule tab's background section. Separates Start at Login (General) from
    /// background updates, and reflects that the menu bar icon is required while the Dock icon is hidden.
    public static func backgroundFooter(appName: String, dockIconHidden: Bool) -> String {
        let base = "When enabled, background updates can run while you’re signed in, even when \(appName) is closed. "
            + "Start at Login in General only opens \(appName) at your next sign-in."
        return base + (dockIconHidden
            ? " The menu bar icon stays on while the Dock icon is hidden."
            : " You can hide the menu bar icon in General.")
    }

    public static func backgroundNote(appName: String, isAvailable: Bool,
                                      isEnabled: Bool, needsApproval: Bool) -> String {
        guard isAvailable else {
            return "Background updates aren’t available here. Keep \(appName) open for scheduled updates."
        }
        if needsApproval {
            return "To allow scheduled updates while you’re signed in with the app closed, choose “\(approvalTitle)” in Settings › Schedule."
        }
        if isEnabled {
            return "Background updates are on. Scheduled updates can run while you’re signed in with the app closed."
        }
        let title = backgroundToggleTitle(appName: appName)
        return "To allow scheduled updates while you’re signed in with the app closed, turn on “\(title)” in Settings › Schedule."
    }
}

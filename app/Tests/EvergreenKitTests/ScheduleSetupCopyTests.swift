import Testing
@testable import EvergreenKit

@Suite struct ScheduleSetupCopyTests {
    @Test func offStatePointsToTheScheduleTabAndMatchingControl() {
        let note = ScheduleSetupCopy.backgroundNote(appName: "Evergreen Dev", isAvailable: true,
                                                   isEnabled: false, needsApproval: false)
        #expect(note.contains("Settings › Schedule"))
        #expect(note.contains(ScheduleSetupCopy.backgroundToggleTitle(appName: "Evergreen Dev")))
        #expect(note.contains("signed in"))
    }

    @Test func pendingApprovalNeverClaimsTheServiceCanAlreadyRun() {
        let note = ScheduleSetupCopy.backgroundNote(appName: "Evergreen", isAvailable: true,
                                                   isEnabled: false, needsApproval: true)
        #expect(note.contains(ScheduleSetupCopy.approvalTitle))
        #expect(note.contains("Settings › Schedule"))
        #expect(!note.contains("updates are on"))
    }

    @Test func activeAndUnavailableStatesGiveDifferentGuidance() {
        let active = ScheduleSetupCopy.backgroundNote(appName: "Evergreen", isAvailable: true,
                                                     isEnabled: true, needsApproval: false)
        #expect(active.contains("Background updates are on"))
        #expect(active.contains("signed in with the app closed"))
        let unavailable = ScheduleSetupCopy.backgroundNote(appName: "Evergreen Dev", isAvailable: false,
                                                          isEnabled: false, needsApproval: false)
        #expect(unavailable.contains("Keep Evergreen Dev open"))
        #expect(!unavailable.contains("Settings"))
    }

    @Test func footerKeepsStartAtLoginSeparateFromBackgroundUpdatesInBothDockModes() {
        let shown = ScheduleSetupCopy.backgroundFooter(appName: "Evergreen Dev", dockIconHidden: false)
        let hidden = ScheduleSetupCopy.backgroundFooter(appName: "Evergreen Dev", dockIconHidden: true)
        for footer in [shown, hidden] {
            #expect(footer.contains("When enabled, background updates can run while you’re signed in, even when Evergreen Dev is closed"))
            #expect(!footer.contains("Background updates run"))
            #expect(footer.contains("Start at Login in General only opens Evergreen Dev at your next sign-in"))
        }
        #expect(shown.contains("You can hide the menu bar icon"))
        #expect(!shown.contains("stays on"))
        #expect(hidden.contains("The menu bar icon stays on while the Dock icon is hidden"))
        #expect(!hidden.contains("can hide"))
    }
}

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
}

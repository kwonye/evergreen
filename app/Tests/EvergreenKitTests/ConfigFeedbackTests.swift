import Foundation
import Testing
@testable import EvergreenKit

@Suite struct ConfigFeedbackTests {
    @Test func malformedSettingsKeepRawDetailsOutOfRecoveryCopy() {
        let raw = "Fatal JSON parser detail at /Users/example/settings.json"
        let error = ConfigError.invalidJSON(raw)
        let feedback = ConfigFeedback.loadFailure(error)
        #expect(feedback.message.contains("hasn’t changed them"))
        #expect(feedback.message.contains("reload"))
        #expect(!feedback.message.contains(raw))
        #expect(feedback.diagnostic.contains(raw))
    }

    @Test func badFieldNameIsAvailableOnlyAsDiagnostic() {
        let error = ConfigError.unexpectedType(key: "automatic_runs", expected: "a boolean")
        let feedback = ConfigFeedback.saveFailure(error)
        #expect(feedback.message.contains("weren’t saved"))
        #expect(!feedback.message.contains("automatic_runs"))
        #expect(feedback.diagnostic.contains("automatic_runs"))
    }

    @Test func filesystemErrorsGiveActionableRecoveryWithoutExposingThePath() {
        let error = CocoaError(.fileWriteOutOfSpace, userInfo: [
            NSFilePathErrorKey: "/Users/example/settings.json"
        ])
        let feedback = ConfigFeedback.saveFailure(error)
        #expect(feedback.message.contains("Free up some space"))
        #expect(!feedback.message.contains("/Users/example"))
        #expect(feedback.diagnostic == error.localizedDescription)
    }
}

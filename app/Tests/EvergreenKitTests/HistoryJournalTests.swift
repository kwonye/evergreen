import Foundation
import Testing
@testable import EvergreenKit

@Suite struct HistoryJournalTests {
    private func report(_ status: String) throws -> RunReport {
        let json = #"{"results":[{"status":"\#(status)"}]}"#
        return try JSONDecoder().decode(RunReport.self, from: Data(json.utf8))
    }

    private func archived(_ name: String, _ report: RunReport?, error: String? = nil) -> StoredRun {
        StoredRun(url: URL(fileURLWithPath: "/runs/\(name).json"), report: report, error: error)
    }

    @Test func needsReviewKeepsAnAttentionRunAndUnreadableArchiveInOrder() throws {
        let current = try report("current")
        let deferred = try report("deferred")
        let skipped = try report("skipped")
        let previous = [
            archived("latest", current), archived("deferred", deferred),
            archived("unreadable", nil, error: "Invalid report"), archived("skipped", skipped),
        ]
        let journal = HistoryJournal(latest: current, runs: previous)
        #expect(journal.latest == current)
        #expect(journal.earlier == Array(previous.dropFirst()))

        let flagged = HistoryJournal(latest: current, runs: previous, filter: .needsReview)
        #expect(flagged.latest == nil)
        #expect(flagged.earlier == [previous[1], previous[2]])
    }

    @Test func attentionWorthyLatestDoesNotAlsoAppearInArchive() throws {
        let latest = try report("blocked")
        let previous = archived("previous", try report("uncertain"))
        let journal = HistoryJournal(latest: latest, runs: [archived("latest", latest), previous],
                                     filter: .needsReview)
        #expect(journal.latest == latest)
        #expect(journal.earlier == [previous])
    }

    @Test func neverRunIsNotFeaturedAndNoMatchesCanBeEmpty() throws {
        let neverRun = try JSONDecoder().decode(RunReport.self, from: Data(#"{"status":"never_run"}"#.utf8))
        let previous = archived("previous", try report("updated"))
        #expect(HistoryJournal(latest: neverRun, runs: []).isEmpty)
        #expect(!HistoryJournal(latest: neverRun, runs: [previous]).isEmpty)
        #expect(HistoryJournal(latest: neverRun, runs: [previous], filter: .needsReview).isEmpty)
    }
}

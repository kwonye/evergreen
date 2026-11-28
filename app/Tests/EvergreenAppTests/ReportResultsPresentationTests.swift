import EvergreenKit
import Foundation
import Testing
@testable import EvergreenApp

@Suite struct ReportResultsPresentationTests {
    @Test func datedAppliedReportWithoutResultsShowsEmptyState() throws {
        let report = try decode(
            #"{"started_at":"2026-11-28T17:00:00Z","apply":true,"timezone":"America/Los_Angeles","results":[]}"#
        )
        #expect(ReportResultsPresentation(report: report, showProtected: false) == .noAppResults)
    }

    @Test func reportWithOnlyMalformedResultShowsEmptyState() throws {
        let report = try decode(#"{"started_at":"2026-11-28T17:00:00Z","apply":true,"results":["invalid"]}"#)
        #expect(report.results.isEmpty)
        #expect(ReportResultsPresentation(report: report, showProtected: false) == .noAppResults)
    }

    @Test func emptyPreviewKeepsResultsTable() throws {
        let report = try decode(#"{"started_at":"2026-11-28T17:00:00Z","apply":false,"results":[]}"#)
        #expect(ReportResultsPresentation(report: report, showProtected: false) == .table([]))
    }

    @Test func protectedResultsAppearWhenShown() throws {
        let report = try decode(
            #"{"started_at":"2026-11-28T17:00:00Z","apply":true,"results":[{"status":"skipped","protected":true}]}"#
        )
        #expect(ReportResultsPresentation(report: report, showProtected: false) == .protectedOnly)
        #expect(ReportResultsPresentation(report: report, showProtected: true) == .table(report.results))
    }

    private func decode(_ json: String) throws -> RunReport {
        try JSONDecoder().decode(RunReport.self, from: Data(json.utf8))
    }
}

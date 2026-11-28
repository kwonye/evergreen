import Foundation
import Testing
@testable import EvergreenKit

@Suite struct MenuBarRunStatusTests {
    private func report(_ json: String) throws -> RunReport {
        try JSONDecoder().decode(RunReport.self, from: Data(json.utf8))
    }

    private func status(_ report: RunReport?, installing: Bool = false, checking: Bool = false,
                        runningSchedule: Bool = false, missed: Int? = nil, ready: Bool = true) -> MenuBarRunStatus {
        MenuBarRunStatus(isInstalling: installing, isChecking: checking, isRunningSchedule: runningSchedule,
                         missedUpdateCount: missed, latestReport: report, isReady: ready)
    }

    @Test func countsOnlyTypedAttentionResultsWithoutCallingTheRunScheduled() throws {
        let applied = try report("""
        {"apply":true,"started_at":"2026-11-27T17:00:00Z","results":[
          {"name":"Editor","status":"blocked"},
          {"name":"Example package","status":"unsupported"},
          {"name":"Chat","status":"updated_and_relaunched"},
          {"name":"Odd","status":"unknown_status"}]}
        """)
        let result = status(applied)
        #expect(result.reviewMessage == "2 results need review")
        #expect(result.message.hasPrefix("Last update run "))
        #expect(result.message.hasSuffix("2 results need review"))
        #expect(!result.message.localizedCaseInsensitiveContains("scheduled"))
    }

    @Test func reviewShortcutReplacesOlderSelectionOnlyWithMatchingLatest() throws {
        let latest = try report("""
        {"apply":true,"started_at":"2026-11-27T17:00:00Z","results":[
          {"name":"Editor","status":"failed"},{"name":"Mail","status":"current"}]}
        """)
        let requested = try #require(status(latest).reviewReport)
        var selection: HistorySelection? = .stored(URL(fileURLWithPath: "/fixture/older.json"))
        selection = HistorySelection.reviewDestination(for: requested, latest: latest)
        guard case .review(let selected) = selection else {
            Issue.record("Expected the menu report to replace the archive selection")
            return
        }
        let results = RunResultReview(results: selected.results)
        #expect(results.visibleResults(.needsReview).map(\.name) == ["Editor"])
        #expect(results.visibleResults(.all).map(\.name) == ["Editor", "Mail"])
        let other = try report(#"{"apply":false,"started_at":"2026-11-27T17:00:00Z"}"#)
        #expect(HistorySelection.reviewDestination(for: requested, latest: other) == nil)
        #expect(HistorySelection.reviewDestination(for: requested, latest: nil) == nil)
    }

    @Test func currentActivityAndMissedScheduleTakePrecedenceOverPastReport() throws {
        let applied = try report(#"{"apply":true,"started_at":"2026-11-27T17:00:00Z","results":[{"status":"deferred"}]}"#)
        #expect(status(applied, installing: true, checking: true, runningSchedule: true, missed: 4).message == "Installing update…")
        #expect(status(applied, checking: true, runningSchedule: true, missed: 4).message == "Checking for updates…")
        #expect(status(applied, runningSchedule: true, missed: 4).message == "Running scheduled updates…")
        let missed = status(applied, missed: 4)
        #expect(missed.message == "Scheduled update missed · 4 ready")
        #expect(missed.reviewMessage == "1 result needs review")
    }

    @Test(arguments: [
        #"{"status":"never_run"}"#,
        #"{"status":"not_due","apply":true,"started_at":"2026-11-27T17:00:00Z","results":[{"status":"failed"}]}"#,
        #"{"apply":true,"started_at":"unknown date","results":[{"status":"failed"}]}"#,
        #"{"apply":false,"started_at":"2026-11-27T17:00:00Z","results":[{"status":"failed"}]}"#,
    ])
    func reportsWithoutAnActualDatedUpdateDoNotTriggerReview(_ json: String) throws {
        let result = status(try report(json))
        #expect(result.reviewReport == nil)
        #expect(result.reviewMessage == nil)
        #expect(result.message == "Ready")
    }

    @Test func completedHealthyReportShowsOnlyTheUpdateDate() throws {
        let applied = try report(#"{"apply":true,"started_at":"2026-11-27T17:00:00Z","results":[{"status":"current"}]}"#)
        #expect(status(applied).reviewMessage == nil)
        #expect(status(applied).message.hasPrefix("Last update run "))
        #expect(status(nil, ready: false).message == "Starting…")
    }
}

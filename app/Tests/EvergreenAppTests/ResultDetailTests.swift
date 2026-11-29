import EvergreenKit
import Foundation
import Testing
@testable import EvergreenApp

@MainActor @Suite struct ResultDetailTests {
    private let mixed = """
    [{"name":"Editor","bundle_id":"com.example.editor","status":"updated"},
     {"name":"Mail","bundle_id":"com.example.mail","status":"failed","detail":"Installer exited 1"},
     {"name":"Chat","bundle_id":"com.example.chat","status":"deferred"}]
    """

    private func results(_ json: String) throws -> [RunResult] {
        try JSONDecoder().decode(RunReport.self, from: Data("{\"results\":\(json)}".utf8)).results
    }

    private func row(_ name: String, in rows: [RunResult]) throws -> RunResult {
        try #require(rows.first { $0.historyDisplayName == name })
    }

    @Test func failedRowCopiesExactlyItsExplanation() throws {
        let rows = try results(mixed)
        let mail = try row("Mail", in: rows)
        let detail = try #require(ResultDetail(selection: mail.id, rows: rows, labels: [:]))
        var copied: [String] = []
        ResultDetailPane(detail: detail) { copied.append($0) }.copyDetail()
        #expect(copied == ["Installer exited 1"])
        #expect(detail.text == ResultDetail.text(for: mail))
    }

    @Test func verificationFollowsDetailInDisplayedAndCopiedText() throws {
        let rows = try results(
            #"[{"name":"Mail","bundle_id":"com.example.mail","status":"failed","detail":"Installer exited 1","verification":"Signature mismatch"}]"#
        )
        let detail = try #require(ResultDetail(selection: rows[0].id, rows: rows, labels: [:]))
        let expected = "Installer exited 1\nVerification: Signature mismatch"
        #expect(detail.text == expected)
        var copied: [String] = []
        ResultDetailPane(detail: detail) { copied.append($0) }.copyDetail()
        #expect(copied == [expected])
    }

    @Test func changingSelectionRetargetsAndEmptyRowRemovesThePane() throws {
        let rows = try results(mixed)
        let mail = try row("Mail", in: rows)
        let chat = try row("Chat", in: rows)
        #expect(ResultDetail(selection: mail.id, rows: rows, labels: [:]) != nil)
        #expect(ResultDetail(selection: chat.id, rows: rows, labels: [:]) == nil)
        #expect(ResultDetail(selection: nil, rows: rows, labels: [:]) == nil)
        // A selection filtered out of the visible rows has no pane either.
        #expect(ResultDetail(selection: mail.id, rows: [chat], labels: [:]) == nil)
    }

    @Test func differentRowsCopyTheirOwnText() throws {
        let rows = try results(
            #"[{"name":"A","bundle_id":"a","status":"failed","detail":"first"},{"name":"B","bundle_id":"b","status":"failed","detail":"second"}]"#
        )
        var copied: [String] = []
        for r in rows {
            let detail = try #require(ResultDetail(selection: r.id, rows: rows, labels: [:]))
            ResultDetailPane(detail: detail) { copied.append($0) }.copyDetail()
        }
        #expect(copied == ["first", "second"])
    }

    @Test func headingKeepsSameNamedAppsDistinguishable() throws {
        let rows = try results(
            #"[{"name":"Editor","bundle_id":"e","path":"/Applications/Editor.app","status":"blocked","detail":"x"},{"name":"Editor","bundle_id":"e","path":"/Users/u/Dev/Editor.app","status":"blocked","detail":"y"}]"#
        )
        let labels = RunResultReview(results: rows).labels
        let detail = try #require(ResultDetail(selection: rows[1].id, rows: rows, labels: labels))
        #expect(detail.heading.hasPrefix("Editor, "))
        #expect(detail.heading != ResultDetail(selection: rows[0].id, rows: rows, labels: labels)?.heading)
    }
}

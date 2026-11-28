import Foundation
import Testing
@testable import EvergreenKit

@Suite struct RunResultLabelsTests {
    private func results(_ json: String) throws -> [RunResult] {
        try JSONDecoder().decode(RunReport.self, from: Data("{\"results\":\(json)}".utf8)).results
    }

    @Test func keepsOrdinaryRowsNameOnlyAndFallsBackToAppFile() throws {
        let rows = try results("""
        [{"name":"Editor","bundle_id":"com.example.editor","path":"/Applications/Editor.app"},
         {"bundle_id":"com.example.preview","path":"/Applications/Example Preview.app"},
         {"bundle_id":"com.example.unknown"},
         {"bundle_id":"com.example.broken","path":"relative/file.app"}]
        """)
        #expect(rows.map(\.historyDisplayName) == ["Editor", "Example Preview", "Unnamed app", "Unnamed app"])
        let labels = RunResultLabels.distinguishers(for: rows)
        #expect(rows.map { labels[$0.id] } == [nil, nil, "Result 1", "Result 2"])
    }

    @Test func duplicateNamesUseOnlyTheRelevantFolderName() throws {
        let rows = try results("""
        [{"name":"Editor","bundle_id":"com.example.editor","path":"/Applications/Editor.app"},
         {"name":"EDITOR","bundle_id":"com.example.editor","path":"/Users/example/Development/Editor.app"}]
        """)
        let labels = RunResultLabels.distinguishers(for: rows)
        #expect(rows.map { labels[$0.id] } == ["In Applications", "In Development"])
        #expect(labels.values.allSatisfy { !$0.contains("/") && !$0.contains("com.example") })
    }

    @Test func matchingFoldersUseDistinctFileNamesThenReportOrder() throws {
        let rows = try results("""
        [{"name":"Editor","bundle_id":"com.example.editor","path":"/Applications/Editor.app"},
         {"name":"Editor","bundle_id":"com.example.beta","path":"/Applications/Editor Beta.app"},
         {"name":"Editor","bundle_id":"com.example.editor","path":"/Applications/Editor.app"}]
        """)
        let labels = RunResultLabels.distinguishers(for: rows)
        #expect(rows.map { labels[$0.id] } == ["Result 1", "Installed as Editor Beta", "Result 3"])
        #expect(Set(labels.values).count == rows.count)
    }
}

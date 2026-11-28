import Foundation
import Testing
@testable import EvergreenKit

@Suite struct RunResultReviewTests {
    private func review(_ json: String) throws -> RunResultReview {
        let report = try JSONDecoder().decode(RunReport.self, from: Data("{\"results\":\(json)}".utf8))
        return RunResultReview(results: report.results)
    }

    @Test func mixedResultsKeepOnlyAttentionStatusesInReportOrder() throws {
        let model = try review("""
        [{"name":"Editor","bundle_id":"com.example.editor","status":"updated"},
         {"name":"Mail","bundle_id":"com.example.mail","status":"failed","detail":"Installer exited 1"},
         {"name":"Notes","bundle_id":"com.example.notes","status":"current"},
         {"name":"Chat","bundle_id":"com.example.chat","status":"deferred"},
         {"name":"Paint","bundle_id":"com.example.paint","status":"updated_and_relaunched"},
         {"name":"Viewer","bundle_id":"com.example.viewer","status":"restart_only_unverified"},
         {"name":"Helper","bundle_id":"com.example.helper","status":"excluded","detail":"Protected host/system app"},
         {"name":"Maps","bundle_id":"com.example.maps","status":"skipped"},
         {"name":"Odd","bundle_id":"com.example.odd","status":"brand_new_status"}]
        """)
        let flagged = model.visibleResults(.needsReview)
        #expect(model.canFilter)
        #expect(model.visibleResults(.all) == model.results)
        #expect(flagged.map(\.historyDisplayName) == ["Mail", "Chat", "Viewer"])
        #expect(flagged.first?.detail == "Installer exited 1")
    }

    @Test func sameNamedAppsKeepTheirFullRunLabelsWhenFiltered() throws {
        let model = try review("""
        [{"name":"Editor","bundle_id":"com.example.editor","path":"/Applications/Editor.app","status":"updated"},
         {"name":"Editor","bundle_id":"com.example.editor","path":"/Users/example/Development/Editor.app",
          "status":"blocked"}]
        """)
        let row = try #require(model.visibleResults(.needsReview).first)
        #expect(model.visibleResults(.needsReview).count == 1)
        #expect(model.labels[row.id] == "In Development")
    }

    @Test(arguments: [
        "[]",
        #"[{"name":"Editor","status":"current"},{"name":"Mail","status":"updated"}]"#,
        #"[{"name":"Editor","status":"blocked"},{"name":"Mail","status":"unsupported"}]"#,
    ])
    func filterIsUnavailableWhenItCannotNarrowTheTable(_ json: String) throws {
        let model = try review(json)
        #expect(!model.canFilter)
        #expect(model.visibleResults(.all) == model.results)
        #expect(model.visibleResults(.needsReview) == model.results)
    }
}

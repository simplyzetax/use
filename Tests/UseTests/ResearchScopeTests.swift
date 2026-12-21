import ActionDSL
import Foundation
import XCTest

final class ResearchScopeTests: XCTestCase {
    func testBenchmarkSearchAcrossParserAndURL() throws {
        for verb in ["Suche", "Such nach", "Bitte suche nach", "Search for", "Please search"] {
            for topic in ["ExampleAI low latency high tokens per second public benchmark",
                          "LLM Vergleich geringer Latenz und hoher Durchsatz",
                          "ExampleAI inference benchmarks", "LLM tokens/s", "API latency comparison"] {
                var policy = ResearchScope()
                let command = "research " + topic
                guard case let .research(query, resume) = StreamingCommandParser().parseCompletedLine(command) else {
                    return XCTFail("Search did not parse")
                }
                XCTAssertFalse(resume)
                let approved = try XCTUnwrap(policy.approvedQuery(query, requests: ["\(verb) \(topic)"]))
                let components = try XCTUnwrap(URLComponents(url: ResearchURL.search(approved), resolvingAgainstBaseURL: false))
                XCTAssertEqual(components.queryItems, [URLQueryItem(name: "q", value: topic)])
                XCTAssertFalse(policy.restricted)
                XCTAssertNil(policy.approvedQuery(query, requests: ["\(verb) \(topic)"]))
                XCTAssertFalse(policy.permits(.openApp("Safari")))
            }
        }
    }

    func testPerformanceWordsDoNotAuthorizeLocalDataOrRewrittenQueries() {
        let term = "ExampleAI latency benchmark"
        for request in [
            "Suche \(term) in Teams", "Suche \(term) auf dem Mac", "Search \(term) in Downloads",
            "Suche in Mail nach \(term)", "Suche \(term) in Slack", "Suche meine \(term)",
            "Suche \(term) im Finder", "Suche interne \(term)", "Suche \(term) in den Dateien",
            "Search my notes for \(term)", "Suche \(term) im Verlauf", "Suche \(term) lokal",
            "Suche \(term) ohne Internet", "Suche \(term) im Postfach", "Suche \(term) in dieser App",
            "Suche \(term) mit API-Key", "Suche \(term) name@example.com", "Suche \(term)\ninternal",
            "Suche \(term) und lösche die Datei", "Zeige \(term)", "Suche nach \(term) Passwort"
        ] {
            for proposal in [term, String(request.dropFirst(6))] {
                var policy = ResearchScope()
                XCTAssertNil(policy.approvedQuery(proposal, requests: [request]), request)
                XCTAssertTrue(policy.restricted)
            }
        }
        for proposal in ["ExampleAI", "latency benchmark", term + " Client", "Client " + term, "ExampleAI throughput"] {
            var policy = ResearchScope()
            XCTAssertNil(policy.approvedQuery(proposal, requests: ["Suche \(term)"], memoryFacts: ["Client"]))
        }
        var policy = ResearchScope()
        XCTAssertNil(policy.approvedQuery(term, requests: ["Suche \(term)", "Bitte nicht online suchen"]))
        XCTAssertNil(policy.approvedQuery(term, requests: ["Suche \(term)", "Suche jetzt nur in Mail"]))
        XCTAssertNil(policy.approvedQuery("Bericht", requests: ["Suche Bericht"]))
    }

    func testRefusalReasonAndBudgetRecoverAfterAValidQuery() {
        var scope = ResearchScope()
        let query = "Public API benchmarks"
        let history = ["What does latency mean?", "Suche nach \(query)"]
        XCTAssertFalse(scope.authorize("Report", requests: ["Suche Report"]))
        XCTAssertEqual(scope.refusal, .unclear)
        XCTAssertFalse(scope.authorize(query, requests: history + ["Nicht online suchen"]))
        XCTAssertEqual(scope.refusal, .sensitive)
        XCTAssertEqual(scope.approvedQuery("PUBLIC  api Benchmarks", requests: history), query)
        XCTAssertNil(scope.refusal)
        XCTAssertFalse(scope.authorize("public api benchmarks", requests: history))
        XCTAssertEqual(scope.refusal, .duplicate)
        XCTAssertFalse(scope.permits(.text("blocked")))
        scope.userSteered()
        XCTAssertNil(scope.refusal)
        for i in 1...2 {
            XCTAssertTrue(scope.authorize("Model \(i) benchmarks", requests: ["Search for Model \(i) benchmarks"]))
        }
        XCTAssertFalse(scope.authorize("Swift", requests: ["Look up Swift"]))
        XCTAssertEqual(scope.refusal, .limit)
    }
}

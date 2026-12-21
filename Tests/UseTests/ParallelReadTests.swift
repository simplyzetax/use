import ActionDSL
import CaptureCore
@testable import CerebrasEngine
import Foundation
import XCTest

private final class BatchFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        func chunk(_ index: Int, _ id: String, _ name: String, _ args: String) {
            let call: [String:Any] = ["index": index, "id": id, "function": ["name": name, "arguments": args]]
            let object = ["choices": [["delta": ["tool_calls": [call]]]]]
            let data = try! JSONSerialization.data(withJSONObject: object)
            client?.urlProtocol(self, didLoad: Data("data: ".utf8) + data + Data("\n\n".utf8))
        }
        let desktop = #"{"commands":["click 10,20","press tab"]}"#
        switch url.host {
        case "mixed.example":
            chunk(0, "a", "desktop_actions", desktop)
            chunk(1, "b", "ocr", "{}")
        case "desktop.example":
            chunk(0, "a", "desktop_actions", desktop)
        case "duplicate.example":
            chunk(0, "dup", "inspect_ui", "{}")
            chunk(1, "dup", "ocr", "{}")
        case "corrupt.example", "length.example", "wrongtype.example":
            chunk(0, "a", "desktop_actions", desktop)
            let invalid = switch url.host {
            case "corrupt.example": "{"
            case "length.example": #"{"choices":[{"finish_reason":"length"}]}"#
            default: #"{"choices":[{"delta":{"tool_calls":"bad"}}]}"#
            }
            client?.urlProtocol(self, didLoad: Data("data: \(invalid)\n\n".utf8))
        case "truncated.example":
            chunk(0, "a", "desktop_actions", desktop)
            client?.urlProtocolDidFinishLoading(self)
            return
        case "extra.example":
            for i in 0...ParallelReads.limit { chunk(i, "id\(i)", "ocr", "{}") }
        default:
            chunk(1, "second", "read_", #"{"path":"pre"#)
            chunk(0, "first", "o", "{")
            chunk(1, "second", "memory", #"ferences.md"}"#)
            chunk(0, "first", "cr", "}")
        }
        client?.urlProtocol(self, didLoad: Data("data: [DONE]\n\n".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private actor Overlap {
    private var running = 0
    private(set) var maximum = 0
    func perform(_ operation: ReadCall.Operation) async throws -> String {
        running += 1
        maximum = max(maximum, running)
        defer { running -= 1 }
        try await Task.sleep(for: .milliseconds(operation == .ocr ? 80 : 15))
        if operation == .inspect { throw URLError(.timedOut) }
        return operation == .ocr ? "pixel fixture" : "note fixture"
    }
}

final class ParallelReadTests: XCTestCase {
    private let tools = Set(ReadTool.allCases)
    private func engine(_ scenario: String = "valid") -> CerebrasEngine {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BatchFixture.self]
        return CerebrasEngine(configuration: .init(provider: .openRouter,
            endpointURL: URL(string:"https://\(scenario).example/v1/chat/completions"), apiKey:"test-only",
            model:"deepseek/deepseek-v4.1-flash-1214:nitro"), session: URLSession(configuration: config))
    }
    private func run(_ engine: CerebrasEngine, onChunk: @escaping @Sendable (String) -> Void = { _ in
        XCTFail("Read batch leaked into the desktop parser")
    }) async throws -> TurnStreamResult {
        let rect = CGRect(x: 0, y: 0, width: 40, height: 40)
        let region = DisplayRegion(displayID: 1, desktopBounds: rect, pictureRect: rect, isPrimaryView: true, isMouseDisplay: true)
        let frame = CapturedFrame(jpegData: Data([1,2]), pictureSize: rect.size,
            transform: .init(pictureSize: rect.size, regions: [region], primaryRegion: region),
            capturedAt: Date(), monotonicSeconds: 1, captureMs: 2, encodeMs: 1, tileDiffScore: 0,
            cursorPicturePoint: nil, displaySummary: "synthetic")
        return try await engine.streamNextTurn(observationText: "test", frame: frame, reasoningEffort: .low,
                                                readTools: tools, onTokenChunk: onChunk)
    }

    func testNativeCapabilitiesAndScope() throws {
        let model = engine()
        func body(_ allowed: Set<ReadTool>) throws -> [String:Any] {
            let messages = [["role": "system", "content": SystemPromptBuilder.desktopInstruction]]
            let request = try model.buildRequest(messages: messages, cacheKey: "test", reasoningEffort: .low,
                                                 includeDesktopTool: true, readTools: allowed)
            return try XCTUnwrap(try JSONSerialization.jsonObject(with: request.httpBody!) as? [String:Any])
        }
        let enabled = try body(tools)
        XCTAssertEqual(enabled["parallel_tool_calls"] as? Bool, true)
        XCTAssertEqual((enabled["tools"] as? [Any])?.count, 6)
        XCTAssertTrue((enabled["messages"] as? [[String:String]])?.first?["content"]?.contains("independent read tools") == true)
        let page = ReadTool.available(pageOnly: true, secure: false, gameplay: false, restricted: false)
        XCTAssertEqual(page, [.inspect, .ocr])
        XCTAssertEqual((try body(page)["tools"] as? [Any])?.count, 3)
        XCTAssertTrue(ReadTool.available(pageOnly: false, secure: true, gameplay: false, restricted: false).isEmpty)
        XCTAssertTrue(ReadTool.available(pageOnly: false, secure: false, gameplay: true, restricted: false).isEmpty)
        XCTAssertEqual(ReadTool.available(pageOnly: false, secure: false, gameplay: false, restricted: true), [.search, .page])
        XCTAssertNil(try body([])["parallel_tool_calls"])
        model.configuration.profile = ModelProfile(tools: true, choice: true, efforts: [], mandatory: false)
        XCTAssertNil(try body(tools)["parallel_tool_calls"])
        XCTAssertEqual((try body(tools)["tools"] as? [Any])?.count, 1)
        model.configuration.desktopProtocol = .text
        XCTAssertNil(try body(tools)["tools"])
        for provider in [ProviderPreset.codex, .claude, .custom, .cerebras] {
            XCTAssertFalse(EngineConfiguration(provider: provider).supportsParallelReads)
        }
    }

    func testOnlyTheCurrentRequestCanEnableSavedNotes() {
        let calls = ["preferences.md","memory.md"].map {
            ReadCall.parse(id:$0, name:"read_memory", arguments:"{\"path\":\"\($0)\"}", allowed:tools)
        }
        let request = "Nutze meine gespeicherten Vorlieben"
        for text in [request, "Use my preferences", "Read memory.md", "Open Settings", "Ohne meine Vorlieben", "Never read memory.md"] {
            let enabled = [request, "Use my preferences", "Read memory.md"].contains(text)
            let offered = ReadTool.available(pageOnly:false, secure:false, gameplay:false, restricted:false, request:text)
            XCTAssertEqual(offered.contains(.memory), enabled)
            var scope = ResearchScope()
            let plan = ParallelReads.authorize(calls, scope:&scope, requests:[request, text])
            XCTAssertEqual(plan.first?.operation == .memory("preferences.md"), enabled && text != "Read memory.md")
            XCTAssertEqual(plan.last?.operation == .memory("memory.md"), text == "Read memory.md")
        }
    }

    func testFullBatchHasFiveIndependentResults() async throws {
        let calls = [("inspect_ui","{}"), ("ocr","{}"), ("read_memory",#"{"path":"preferences.md"}"#),
                     ("web_search",#"{"query":"Alpha"}"#), ("read_page",#"{"url":"https://example.org/"}"#)]
            .enumerated().map { index, pair in
                ReadCall.parse(id:"id\(index)", name:pair.0, arguments:pair.1, allowed:tools)
            }
        var scope = ResearchScope()
        let plan = ParallelReads.authorize(calls, scope:&scope,
            requests:["Research Alpha https://example.org/ and read my preferences"])
        let results = try await ParallelReads.run(plan) { String(describing:$0) }
        XCTAssertEqual(results.map(\.status), Array(repeating:.success, count:5))
        XCTAssertEqual(results.map(\.call.id), calls.map(\.id))
        XCTAssertEqual(Set(results.map(\.text)).count, 5)
    }

    func testInterleavedReadsActuallyOverlapAndReportOnlyOwnData() async throws {
        let model = engine()
        let plan = try await run(model)
        XCTAssertEqual(plan.readCalls.map(\.operation), [.ocr, .memory("preferences.md")])
        let overlap = Overlap()
        let results = try await ParallelReads.run(plan.readCalls, perform: overlap.perform)
        let peak = await overlap.maximum
        XCTAssertEqual(peak, 2)
        XCTAssertEqual(results.map(\.text), ["pixel fixture", "note fixture"])
        model.completeToolTurn(events: [], note: "do not copy", reads: results.reversed())
        let messages = model.transcriptForTesting().suffix(2)
        XCTAssertEqual(messages.compactMap { $0["tool_call_id"] as? String }, ["first", "second"])
        let contents = messages.compactMap { $0["content"] as? String }
        XCTAssertEqual(contents.count, 2)
        XCTAssertTrue(contents.first?.contains("pixel fixture") == true)
        XCTAssertFalse(contents.first?.contains("note fixture") == true)
        XCTAssertTrue(contents.last?.contains("note fixture") == true)
        XCTAssertFalse(contents.last?.contains("pixel fixture") == true)
        XCTAssertFalse(contents.joined().contains("do not copy"))
    }

    func testMixedOrIncompleteTurnNeverPrefetchesOrClicks() async throws {
        let plan = try await run(engine("mixed"))
        let results = try await ParallelReads.run(plan.readCalls) { _ in XCTFail("Executed mixed turn"); return "" }
        XCTAssertEqual(results.map(\.status), [.blocked, .blocked])
        for variant in ["duplicate", "extra", "truncated", "corrupt", "length", "wrongtype"] {
            do {
                _ = try await run(engine(variant))
                XCTFail(variant)
            } catch EngineError.malformedStream {}
        }
        let desktop = try await run(engine("desktop")) { _ in }
        XCTAssertEqual(desktop.rawAssistantText, "click 10,20\npress tab")
        XCTAssertTrue(desktop.readCalls.isEmpty)
    }

    func testIsolationTimeoutCancellationAndDuplicateReads() async throws {
        var scope = ResearchScope()
        let calls = ["ocr", "inspect_ui", "ocr"].enumerated().map {
            ReadCall.parse(id: String($0.offset), name: $0.element, arguments: "{}", allowed: tools)
        }
        let approved = ParallelReads.authorize(calls, scope: &scope, requests: [])
        let overlap = Overlap()
        let results = try await ParallelReads.run(approved, perform: overlap.perform)
        XCTAssertEqual(results.map(\.status), [.success, .failed, .blocked])
        let task = Task {
            try await ParallelReads.run(approved) { _ in
                try await Task.sleep(for: .seconds(20))
                return "late"
            }
        }
        try await Task.sleep(for: .milliseconds(10))
        task.cancel()
        do { _ = try await task.value; XCTFail("late results") } catch is CancellationError {}
    }

    func testContextRolloverRetainsBoundedObservations() async throws {
        let model = engine()
        model.configuration.maxTurnsPerWindow = 1
        let plan = try await run(model)
        let results = try await ParallelReads.run(plan.readCalls) { _ in String(repeating: "A", count: 10000) }
        XCTAssertEqual(results.map(\.text.count), [3500,3500])
        model.completeToolTurn(events: [], note: nil, reads: results)
        XCTAssertTrue(model.rolloverIfNeeded(userGoal: "fixture", recentSummary: "",
            pictureSize: CGSize(width: 40, height: 40), cursorSpeed: .fast, memoryPreamble: ""))
        let tail = model.transcriptForTesting().suffix(3)
        XCTAssertEqual(tail.compactMap { $0["role"] as? String }, ["assistant","tool","tool"])
        XCTAssertEqual(tail.compactMap { $0["tool_call_id"] as? String }, ["first","second"])
    }

    func testDeniedRemoteReadLocksDesktopEvenWhenASiblingSucceeds() {
        let valid = ReadCall.parse(id:"1", name:"web_search", arguments:#"{"query":"Alpha"}"#, allowed: tools)
        for args in [#"{"query":"BETA"}"#, #"{"query":"private words"}"#, #"{"query":"https://localhost"}"#] {
            var scope = ResearchScope()
            let denied = ReadCall.parse(id:"0", name:"web_search", arguments:args, allowed: tools)
            let plan = ParallelReads.authorize([denied,valid], scope:&scope, requests:["Research Alpha Beta"])
            guard case .blocked = plan.first?.operation else { return XCTFail(args) }
            XCTAssertEqual(plan.last?.operation, .search("Alpha"))
            XCTAssertTrue(scope.restricted)
        }
    }

    func testWebBudgetAndDenyByDefault() {
        var scope = ResearchScope()
        let queries = ["Alpha", "Beta", "Gamma", "Delta"]
        let calls = queries.map {
            ReadCall.parse(id: $0, name:"web_search", arguments:"{\"query\":\"\($0)\"}", allowed:tools)
        }
        let approved = ParallelReads.authorize(calls, scope: &scope, requests: ["Research Alpha Beta Gamma Delta"])
        XCTAssertEqual(approved.prefix(3).map(\.operation), queries.prefix(3).map { .search($0) })
        guard case .blocked = approved.last?.operation else { return XCTFail("Budget bypassed") }
        XCTAssertTrue(scope.restricted)
        for (name, args) in [("read_memory", #"{"path":"../private"}"#), ("ocr", #"{"window":"other"}"#),
                             ("read_page", #"{"url":"https://localhost"}"#), ("shell","{}"),
                             ("read_page", #"{"url":"https://example.org/?q=private"}"#)] {
            if case .blocked = ReadCall.parse(id:"r", name:name, arguments:args, allowed:tools).operation { continue }
            XCTFail(name)
        }
        var fresh = ResearchScope()
        let page = ReadCall.parse(id:"url", name:"read_page", arguments:#"{"url":"https://example.org/test"}"#, allowed:tools)
        let request = "Read https://example.org/test"
        let stale = ParallelReads.authorize([page], scope: &fresh, requests: [request, "Only the desktop"])
        guard case .blocked = stale.first?.operation else { return XCTFail("Reused past permission") }
        let ok = ParallelReads.authorize([page], scope: &fresh, requests: [request])
        XCTAssertEqual(ok.first?.operation, page.operation)
    }
}

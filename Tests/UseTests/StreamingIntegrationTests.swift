import ActionDSL
import CaptureCore
@testable import CerebrasEngine
import Foundation
import MemoryStore
import XCTest

private final class StreamFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type":"text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let fragments = [#"{"commands":["open_app Notes","#, #""await app Notes"]}"#]
        for (index, fragment) in fragments.enumerated() {
            let function = ["name":index == 0 ? "desktop_actions" : "", "arguments":fragment]
            let call: [String: Any] = ["index":0, "id":"call-1", "function":function]
            let body = ["choices":[["delta":["tool_calls":[call]]]]]
            let data = try! JSONSerialization.data(withJSONObject: body)
            client?.urlProtocol(self, didLoad: Data("data: ".utf8) + data + Data("\n\n".utf8))
        }
        client?.urlProtocol(self, didLoad: Data("data: [DONE]\n\n".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class Chunks: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func append(_ value: String) { lock.withLock { values.append(value) } }
    var collected: [String] { lock.withLock { values } }
}

final class StreamingIntegrationTests: XCTestCase {
    @MainActor
    func testNativeStreamIsNotReplayedAndToolHistoryUsesActualOutcomes() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StreamFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let engine = CerebrasEngine(configuration: .init(apiKey: "test-only", model: "inkling-2-small"), session: session)
        let rect = CGRect(x: 0, y: 0, width: 10, height: 10)
        let region = DisplayRegion(displayID: 1, desktopBounds: rect, pictureRect: rect, isPrimaryView: true, isMouseDisplay: true)
        let frame = CapturedFrame(jpegData: Data([1,2]), pictureSize: rect.size,
            transform: .init(pictureSize: rect.size, regions: [region], primaryRegion: region),
            capturedAt: Date(), monotonicSeconds: 1, captureMs: 2, encodeMs: 1,
            tileDiffScore: 0, cursorPicturePoint: nil, displaySummary: "fixture")
        let chunks = Chunks()
        for i in 1...2 {
            _ = try await engine.streamNextTurn(observationText: "test \(i)", frame: frame, reasoningEffort: .low,
                                                onTokenChunk: { chunks.append($0) })
            let before = engine.transcriptForTesting()
            XCTAssertEqual(before.last?["role"] as? String, "user")
            let content = try XCTUnwrap(before.last?["content"] as? [[String:Any]])
            XCTAssertEqual(content.count, i == 1 ? 2 : 1)
            engine.completeToolTurn(events: [.init(timestampOffsetMs: 10, commandID: "1", phase: "failed",
                                                    description: "Open Notes", detail: "timeout")], note: nil)
            let after = engine.transcriptForTesting()
            XCTAssertEqual(after.last?["tool_call_id"] as? String, "call-1")
            let report = try XCTUnwrap(after.last?["content"] as? String)
            XCTAssertTrue(report.contains("failed: Open Notes timeout"))
            XCTAssertFalse(report.contains("Executed commands."))
        }
        XCTAssertEqual(chunks.collected, ["open_app Notes\n","await app Notes\n","open_app Notes\n","await app Notes\n"])
    }

    @MainActor
    func testOpenRouterPinsReasoningOrCachingUpstreamProvider() async throws {
        final class RoutingFixture: URLProtocol, @unchecked Sendable {
            static let lock = NSLock()
            nonisolated(unsafe) static var requestProviders: [[String: Any]] = []
            nonisolated(unsafe) static var responses: [(provider: String, reasoning: String?, cachedTokens: Int)] = []

            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                var bodyData = request.httpBody
                if bodyData == nil, let stream = request.httpBodyStream {
                    stream.open()
                    var collected = Data()
                    var buf = [UInt8](repeating: 0, count: 4096)
                    while stream.hasBytesAvailable {
                        let read = stream.read(&buf, maxLength: buf.count)
                        if read <= 0 { break }
                        collected.append(buf, count: read)
                    }
                    stream.close()
                    bodyData = collected
                }
                let next = Self.lock.withLock { () -> (provider: String, reasoning: String?, cachedTokens: Int) in
                    if let bodyData,
                       let obj = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any],
                       let provider = obj["provider"] as? [String: Any]
                    {
                        Self.requestProviders.append(provider)
                    }
                    return Self.responses.removeFirst()
                }
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                               headerFields: ["Content-Type": "text/event-stream"])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                if let reasoning = next.reasoning {
                    let rBody: [String: Any] = ["provider": next.provider, "choices": [["delta": ["reasoning": reasoning]]]]
                    client?.urlProtocol(self, didLoad: Data("data: ".utf8) + (try! JSONSerialization.data(withJSONObject: rBody)) + Data("\n\n".utf8))
                }
                let call: [String: Any] = ["index": 0, "id": "call-1", "function": ["name": "desktop_actions", "arguments": #"{"commands":["press r"]}"#]]
                let cBody: [String: Any] = [
                    "provider": next.provider,
                    "choices": [["delta": ["tool_calls": [call]]]],
                    "usage": ["prompt_tokens": 1000, "completion_tokens": 20, "prompt_tokens_details": ["cached_tokens": next.cachedTokens]],
                ]
                client?.urlProtocol(self, didLoad: Data("data: ".utf8) + (try! JSONSerialization.data(withJSONObject: cBody)) + Data("\n\n".utf8))
                client?.urlProtocol(self, didLoad: Data("data: [DONE]\n\n".utf8))
                client?.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }

        RoutingFixture.lock.withLock {
            RoutingFixture.requestProviders = []
            RoutingFixture.responses = [
                (provider: "Together", reasoning: nil, cachedTokens: 0),
                (provider: "Cerebras", reasoning: "Hold Q then add O", cachedTokens: 600),
                (provider: "Cerebras", reasoning: "Running overlap", cachedTokens: 800),
            ]
        }

        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.protocolClasses = [RoutingFixture.self]
        let session = URLSession(configuration: sessionCfg)
        defer { session.invalidateAndCancel() }

        let config = EngineConfiguration(
            provider: .openRouter,
            apiKey: "test-only",
            model: "thinkingmachines/inkling-2-small:nitro",
            openRouterRouting: .autoLatency
        )
        let engine = CerebrasEngine(configuration: config, session: session)
        let rect = CGRect(x: 0, y: 0, width: 10, height: 10)
        let region = DisplayRegion(displayID: 1, desktopBounds: rect, pictureRect: rect, isPrimaryView: true, isMouseDisplay: true)
        let frame = CapturedFrame(jpegData: Data([1, 2]), pictureSize: rect.size,
                                  transform: .init(pictureSize: rect.size, regions: [region], primaryRegion: region),
                                  capturedAt: Date(), monotonicSeconds: 1, captureMs: 1, encodeMs: 1,
                                  tileDiffScore: 0, cursorPicturePoint: nil, displaySummary: "fixture")

        for i in 1...3 {
            _ = try await engine.streamNextTurn(observationText: "turn \(i)", frame: frame, reasoningEffort: .medium, onTokenChunk: { _ in })
            engine.completeToolTurn(events: [], note: nil)
        }

        let providers = RoutingFixture.lock.withLock { RoutingFixture.requestProviders }
        XCTAssertEqual(providers.count, 3)
        // Turn 1: unpinned
        XCTAssertNil(providers[0]["order"])
        XCTAssertEqual(providers[0]["sort"] as? String, "latency")
        // Turn 2: Together had 0 cache & 0 reasoning, so still unpinned
        XCTAssertNil(providers[1]["order"])
        // Turn 3: Cerebras returned reasoning + cache hits, so pinned via `order` (without `sort` overriding it, allowing fallback)
        XCTAssertEqual(providers[2]["order"] as? [String], ["Cerebras"])
        XCTAssertNil(providers[2]["sort"])
    }

    @MainActor
    func testCompleteToolTurnPreservesSubstantiveReasoningNotesAndIgnoresSlowUpstreams() async throws {
        final class SlowThenFastFixture: URLProtocol, @unchecked Sendable {
            static let lock = NSLock()
            nonisolated(unsafe) static var requestProviders: [[String: Any]] = []
            nonisolated(unsafe) static var callCount = 0

            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                var bodyData = request.httpBody
                if bodyData == nil, let stream = request.httpBodyStream {
                    stream.open()
                    var collected = Data()
                    var buf = [UInt8](repeating: 0, count: 4096)
                    while stream.hasBytesAvailable {
                        let read = stream.read(&buf, maxLength: buf.count)
                        if read <= 0 { break }
                        collected.append(buf, count: read)
                    }
                    stream.close()
                    bodyData = collected
                }
                let turn = Self.lock.withLock { () -> Int in
                    Self.callCount += 1
                    if let bodyData,
                       let obj = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any],
                       let provider = obj["provider"] as? [String: Any]
                    {
                        Self.requestProviders.append(provider)
                    }
                    return Self.callCount
                }
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                               headerFields: ["Content-Type": "text/event-stream"])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                if turn == 1 {
                    let note = "Read instructions from T3 Code: Create Entra app 'notara Terminvergabe', redirect URI https://kanzlei.notara.de/api/termin/microsoft/rueckweg, Calendars.ReadWrite, groupMembershipClaims DirectoryRole."
                    let rBody: [String: Any] = ["provider": "PrimeIntellect", "choices": [["delta": ["reasoning": note]]]]
                    client?.urlProtocol(self, didLoad: Data("data: ".utf8) + (try! JSONSerialization.data(withJSONObject: rBody)) + Data("\n\n".utf8))
                    // Simulate slow decode (~45 tokens in ~1.0s => ~45 tok/s < 150 tok/s)
                    Thread.sleep(forTimeInterval: 0.95)
                    let call: [String: Any] = ["index": 0, "id": "call-1", "function": ["name": "desktop_actions", "arguments": #"{"commands":["open_app Search"]}"#]]
                    let cBody: [String: Any] = [
                        "provider": "PrimeIntellect",
                        "choices": [["delta": ["tool_calls": [call]]]],
                        "usage": ["prompt_tokens": 5000, "completion_tokens": 45, "prompt_tokens_details": ["cached_tokens": 0]],
                    ]
                    client?.urlProtocol(self, didLoad: Data("data: ".utf8) + (try! JSONSerialization.data(withJSONObject: cBody)) + Data("\n\n".utf8))
                } else {
                    let call: [String: Any] = ["index": 0, "id": "call-2", "function": ["name": "desktop_actions", "arguments": #"{"commands":["press return"]}"#]]
                    let cBody: [String: Any] = [
                        "provider": "Cerebras",
                        "choices": [["delta": ["tool_calls": [call]]]],
                        "usage": ["prompt_tokens": 5200, "completion_tokens": 20, "prompt_tokens_details": ["cached_tokens": 4000]],
                    ]
                    client?.urlProtocol(self, didLoad: Data("data: ".utf8) + (try! JSONSerialization.data(withJSONObject: cBody)) + Data("\n\n".utf8))
                }
                client?.urlProtocol(self, didLoad: Data("data: [DONE]\n\n".utf8))
                client?.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }

        SlowThenFastFixture.lock.withLock {
            SlowThenFastFixture.requestProviders = []
            SlowThenFastFixture.callCount = 0
        }

        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.protocolClasses = [SlowThenFastFixture.self]
        let session = URLSession(configuration: sessionCfg)
        defer { session.invalidateAndCancel() }

        let config = EngineConfiguration(
            provider: .openRouter,
            apiKey: "test-only",
            model: "thinkingmachines/inkling-2-small:nitro",
            openRouterRouting: .autoLatency
        )
        let engine = CerebrasEngine(configuration: config, session: session)
        let rect = CGRect(x: 0, y: 0, width: 10, height: 10)
        let region = DisplayRegion(displayID: 1, desktopBounds: rect, pictureRect: rect, isPrimaryView: true, isMouseDisplay: true)
        let frame = CapturedFrame(jpegData: Data([1, 2]), pictureSize: rect.size,
                                  transform: .init(pictureSize: rect.size, regions: [region], primaryRegion: region),
                                  capturedAt: Date(), monotonicSeconds: 1, captureMs: 1, encodeMs: 1,
                                  tileDiffScore: 0, cursorPicturePoint: nil, displaySummary: "fixture")

        _ = try await engine.streamNextTurn(observationText: "turn 1", frame: frame, reasoningEffort: .low, onTokenChunk: { _ in })
        engine.completeToolTurn(events: [.init(timestampOffsetMs: 10, commandID: "1", phase: "executed", description: "Open Search", detail: "ok")], note: nil)

        // Verify substantive reasoning notes from turn 1 survived in the tool message for turn 2!
        let toolContent = try XCTUnwrap(engine.transcriptForTesting().last?["content"] as? String)
        XCTAssertTrue(toolContent.contains("notara Terminvergabe"))
        XCTAssertTrue(toolContent.contains("groupMembershipClaims DirectoryRole"))

        // Turn 2 should ignore slow PrimeIntellect instead of pinning it!
        _ = try await engine.streamNextTurn(observationText: "turn 2", frame: frame, reasoningEffort: .low, onTokenChunk: { _ in })
        engine.completeToolTurn(events: [], note: nil)

        let providers = SlowThenFastFixture.lock.withLock { SlowThenFastFixture.requestProviders }
        XCTAssertEqual(providers.count, 2)
        XCTAssertNil(providers[1]["order"])
        XCTAssertEqual(providers[1]["ignore"] as? [String], ["PrimeIntellect"])
    }
}

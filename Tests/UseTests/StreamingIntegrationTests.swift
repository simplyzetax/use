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
}

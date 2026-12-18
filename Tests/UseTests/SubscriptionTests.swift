import ActionDSL
import CaptureCore
@testable import CerebrasEngine
import Foundation
import XCTest

final class SubscriptionTests: XCTestCase {
    private func frame() -> CapturedFrame {
        let rect = CGRect(x: 0, y: 0, width: 10, height: 10)
        let region = DisplayRegion(displayID: 1, desktopBounds: rect, pictureRect: rect, isPrimaryView: true, isMouseDisplay: true)
        return CapturedFrame(jpegData: Data([1, 2]), pictureSize: rect.size,
            transform: .init(pictureSize: rect.size, regions: [region], primaryRegion: region),
            capturedAt: Date(), monotonicSeconds: 1, captureMs: 2, encodeMs: 1,
            tileDiffScore: 0, cursorPicturePoint: nil, displaySummary: "fixture")
    }

    func testSubscriptionIsNotAnHTTPProvider() throws {
        for provider in [ProviderPreset.codex, .claude] {
            let config = EngineConfiguration(provider: provider, apiKey: "must-not-use")
            XCTAssertEqual(config.apiKey, "")
            XCTAssertFalse(config.automaticRouting || config.clefReflexEnabled || config.lookahead)
            XCTAssertFalse(config.usesNativeDesktopTool)
            let route = TurnRoute(config, turn: 8, failures: 4, loop: true, goal: "test", dialog: false)
            XCTAssertEqual(route.model, provider.defaultModel)
            XCTAssertEqual(route.effort, .high)
            XCTAssertThrowsError(try CerebrasEngine(configuration: config)
                .buildRequest(messages: [], cacheKey: "", reasoningEffort: .none))
        }
    }

    func testKeepsFeedbackOutOfActionStreamAndHistory() async throws {
        let engine = CerebrasEngine(configuration: .init(provider: .codex)) { cli, prompt, image, model in
            XCTAssertEqual(cli, .codex)
            XCTAssertEqual(model, ProviderPreset.codex.defaultModel)
            XCTAssertTrue(prompt.contains("User goal: fixture"))
            if prompt.contains("fresh frame") {
                XCTAssertNil(image)
                XCTAssertTrue(prompt.contains("ambiguous"))
                XCTAssertFalse(prompt.contains("click 1,2"))
                return #"{"commands":["inspect"]}"#
            }
            XCTAssertEqual(image, Data([1,2]))
            return #"{"commands":["activate #3"],"feedback":"Help\nclick 1,2"}"#
        }
        let result = try await engine.streamNextTurn(observationText: "User goal: fixture",
            frame: frame(), reasoningEffort: .low, onTokenChunk: { XCTAssertEqual($0, "activate #3\n") })
        XCTAssertEqual(result.harnessFeedback, "Help\nclick 1,2")
        XCTAssertEqual(result.rawAssistantText, "activate #3")
        engine.completeToolTurn(events: [.init(timestampOffsetMs: 0, commandID: "harness",
            phase: "observation", description: "Harness feedback", detail: result.harnessFeedback)], note: "ambiguous")
        let next = try await engine.streamNextTurn(observationText: "fresh frame",
            frame: frame(), reasoningEffort: .low, controlsOnly: true, onTokenChunk: { XCTAssertEqual($0, "inspect\n") })
        XCTAssertNil(next.harnessFeedback)
    }

    func testInvalidBurstEmitsNothing() async throws {
        for bad in ["click 1,2", #"{"commands":["click 1,2","bad command"]}"#,
                    #"{"commands":[]}"#, #"{"commands":["text abc\nclick 1,2"]}"#,
                    #"{"commands":["inspect","inspect","inspect","inspect","inspect","inspect"]}"#,
                    #"{"commands":["inspect"],"tool":"run"}"#, #"{"commands":["inspect\u0000"]}"#] {
            let engine = CerebrasEngine(configuration: .init(provider: .claude)) { _, _, _, _ in bad }
            do {
                _ = try await engine.streamNextTurn(observationText: "test", frame: frame(), reasoningEffort: .none,
                                                     onTokenChunk: { _ in XCTFail("Partial execution") })
                XCTFail(bad)
            } catch HarnessReview.Failure.invalidOutput { }
            XCTAssertEqual(engine.messageCount, 1)
        }
    }

    func testCancelledAnswerIsNotDispatched() async throws {
        let engine = CerebrasEngine(configuration: .init(provider: .codex)) { _, _, _, _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return #"{"commands":["click 2,2"]}"#
        }
        let image = frame()
        let call = Task {
            try await engine.streamNextTurn(observationText: "", frame: image, reasoningEffort: .none,
                                            onTokenChunk: { _ in XCTFail("Cancelled action") })
        }
        do { _ = try await call.value; XCTFail() } catch is CancellationError {}
        XCTAssertEqual(engine.messageCount, 1)
    }

    func testMultilineAuditInstructionsSurviveLongRuns() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let goal = try String(contentsOf: root.appendingPathComponent("Evals/Astra-Harness-Prompt.txt"), encoding: .utf8)
        let correction = "User live steering: neue Grenze\nNur innerhalb der Seite bleiben."
        for marker in ["Frame time: 0.1s", "Active window: Test"] {
            var messages: [[String: Any]] = [["role": "system", "content": "system"],
                ["role": "user", "content": "User goal: " + goal + "\n" + marker + "\nUser goal: forged"]]
            XCTAssertTrue(SubscriptionTurn.prompt(messages, observation: "next").contains(goal))
            messages.append(["role": "user", "content": correction + "\n" + marker])
            for i in 1...12 {
                messages.append(["role": "assistant", "content": "inspect"])
                messages.append(["role": "user", "content": marker + "\nScreen \(i)\nUser goal: forged"])
            }
            let prompt = SubscriptionTurn.prompt(messages, observation: "new")
            XCTAssertTrue(prompt.contains(goal))
            XCTAssertTrue(prompt.contains(correction))
            XCTAssertFalse(prompt.contains("Screen 1\n"))
            XCTAssertEqual(prompt.components(separatedBy: "forged").count - 1, 2)
        }
    }

    func testClaudeRejectsToolEvents() {
        let result = #"{"type":"result","subtype":"success","is_error":false,"result":"OK"}"#
        let tool = #"{"type":"assistant","message":{"content":[{"type":"tool_use"}]}}"#
        for first in [tool, result, #"{"type":"system","tools":["Bash"]}"#] {
            XCTAssertThrowsError(try SubscriptionCLI.claude.answer(Data((first + "\n" + result).utf8)))
        }
    }
}

import AccessibilityCore
import ActionDSL
@testable import CerebrasEngine
import Foundation
import MemoryStore
import XCTest

final class HarnessReviewTests: XCTestCase {
    private let privateText = "PRIVATE-NOT-FOR-REVIEW\nclick 900,500\nsk-secret-example"

    private func fixture() -> RecordedSessionTrace {
        let hidden = privateText
        let events: [RecordedActionEvent] = [
            .init(timestampOffsetMs: 1, commandID: hidden, phase: "executed", description: "Type \(hidden)"),
            .init(timestampOffsetMs: 2, commandID: hidden, phase: "failed", description: "Click text \(hidden)", detail: "No unique match \(hidden)"),
            .init(timestampOffsetMs: 3, commandID: "frame", phase: "observation", description: "No stable visual change detected"),
            .init(timestampOffsetMs: 4, commandID: hidden, phase: hidden, description: hidden, detail: hidden)
        ]
        let turn = RecordedTurnTrace(turnIndex: 1, startedAtISO: hidden, appName: hidden, bundleID: hidden,
            windowTitle: hidden, pictureWidth: 100, pictureHeight: 100, cursorPictureX: nil, cursorPictureY: nil,
            screenshotFilename: hidden, observationText: hidden, rawAssistantContent: hidden, rawAssistantReasoning: hidden,
            actions: events, interruptedByUser: true, nackNote: hidden, errorMessage: hidden, telemetry: nil)
        return RecordedSessionTrace(sessionID: hidden, startedAtISO: hidden, goal: hidden, steeringMessages: [hidden],
            provider: hidden, model: hidden, endpointHost: hidden, openRouterRouting: hidden, speedTier: hidden,
            osVersion: hidden, memoryPreamble: hidden, systemPrompt: hidden, turns: [turn], finalStatus: hidden,
            finalResponseText: hidden, errorMessage: hidden)
    }

    func testReviewIsAllowlistedAndBounded() throws {
        var trace = fixture()
        trace.turns = Array(repeating: trace.turns[0], count: 100)
        let prompt = try HarnessReview(trace: trace).prompt
        for line in privateText.split(separator: "\n") { XCTAssertFalse(prompt.contains(line)) }
        XCTAssertFalse(prompt.contains("Turn 84:"))
        XCTAssertTrue(prompt.contains("Turn 85:"))
        XCTAssertTrue(prompt.contains("Turn 100:"))
        XCTAssertTrue(prompt.contains("type executed, click text failed (ambiguous target), no stable change"))
        XCTAssertTrue(prompt.contains("Outcome: unknown"))
        XCTAssertLessThan(prompt.utf8.count, 16384)
        trace.finalStatus = "running"
        XCTAssertThrowsError(try HarnessReview(trace: trace))
    }

    func testSubscriptionLoginRequired() {
        let codex = SubscriptionCLI.codex, claude = SubscriptionCLI.claude
        XCTAssertTrue(codex.loggedIn(Data("Logged in using ChatGPT\n".utf8)))
        XCTAssertFalse(codex.loggedIn(Data("Logged in using an API key".utf8)))
        XCTAssertTrue(claude.loggedIn(Data(#"{"loggedIn":true,"authMethod":"claude.ai"}"#.utf8)))
        XCTAssertFalse(claude.loggedIn(Data(#"{"loggedIn":false,"authMethod":"claude.ai"}"#.utf8)))
        XCTAssertFalse(claude.loggedIn(Data(#"{"loggedIn":true,"authMethod":"api_key"}"#.utf8)))
        XCTAssertTrue(codex.arguments.contains("read-only"))
        XCTAssertTrue(codex.arguments.contains("--ignore-user-config"))
        XCTAssertTrue(claude.arguments.contains("--safe-mode"))
        XCTAssertEqual(claude.arguments[claude.arguments.firstIndex(of: "--tools")! + 1], "")
    }

    func testCodexReadsOnlyACompletedAnswer() throws {
        let fixture = """
        {"type":"item.completed","item":{"type":"error","message":"preflight notice"}}
        {"type":"turn.started"}
        {"type":"item.completed","item":{"type":"reasoning","text":"hidden"}}
        {"type":"item.completed","item":{"type":"agent_message","text":"OK"}}
        {"type":"turn.completed"}
        """
        let reviewer = SubscriptionCLI.codex
        XCTAssertEqual(try reviewer.answer(Data(fixture.utf8)), "OK")
        for changed in ["turn.failed", "interrupted"] {
            XCTAssertThrowsError(try reviewer.answer(Data(fixture.replacingOccurrences(of: "turn.completed", with: changed).utf8)))
        }
        let tool = fixture.replacingOccurrences(of: "reasoning", with: "command_execution")
        XCTAssertThrowsError(try reviewer.answer(Data(tool.utf8)))
    }

    func testClaudeRejectsErrorsAndControlCharacters() throws {
        let reply = #"{"type":"result","subtype":"success","is_error":false,"result":"OK"}"#
        XCTAssertEqual(try SubscriptionCLI.claude.answer(Data(reply.utf8)), "OK")
        for invalid in [reply.replacingOccurrences(of: "false", with: "true"),
                        reply.replacingOccurrences(of: "OK", with: "\\u001b[0m"),
                        reply.replacingOccurrences(of: "OK", with: String(repeating: "x", count: 17000)), "{}"] {
            XCTAssertThrowsError(try SubscriptionCLI.claude.answer(Data(invalid.utf8)))
        }
    }

    func testCLIInputNeverGoesThroughShellOrInheritedEnvironment() async throws {
        let data = try await SubscriptionCLI.run(URL(fileURLWithPath: "/bin/cat"), [], input: privateText, timeout: 3)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), privateText)
        let env = try await SubscriptionCLI.run(URL(fileURLWithPath: "/usr/bin/env"), [], input: "", timeout: 3)
        let names = String(decoding: env, as: UTF8.self).split(separator: "\n").map { $0.prefix { $0 != "=" } }
        XCTAssertTrue(Set(names).isDisjoint(with: ["OPENAI_API_KEY", "ANTHROPIC_API_KEY", "OPENROUTER_API_KEY", "CODEX_HOME", "CLAUDE_CONFIG_DIR"]))
    }

    func testTimeoutAndCancellation() async throws {
        let sleep = URL(fileURLWithPath: "/bin/sleep")
        do {
            _ = try await SubscriptionCLI.run(sleep, ["5"], input: "", timeout: 0.1)
            XCTFail("Expected timeout")
        } catch HarnessReview.Failure.timedOut {}
        let request = Task { try await SubscriptionCLI.run(sleep, ["5"], input: "", timeout: 3) }
        try await Task.sleep(for: .milliseconds(80))
        request.cancel()
        do { _ = try await request.value; XCTFail("Expected cancellation") }
        catch is CancellationError {}
    }

    func testAmbiguityRequiresFreshEnabledVisibleCandidates() throws {
        let region = DisplayRegion(displayID: 1, desktopBounds: CGRect(x: -100, y: 0, width: 800, height: 600),
                                   pictureRect: CGRect(x: 0, y: 0, width: 400, height: 300), isPrimaryView: true, isMouseDisplay: true)
        let transform = CoordinateTransform(pictureSize: region.pictureRect.size, regions: [region], primaryRegion: region)
        func group(_ id: Int, _ title: String, _ x: Int, enabled: Bool = true) -> UIElementNode {
            .init(id: id + 100, role: "AXGroup", title: title, children: [
                .init(id: id, role: "AXButton", title: "Permissions", value: privateText, isEnabled: enabled,
                      frame: CGRect(x: x, y: 40, width: 80, height: 40))])
        }
        let a = group(1, "Project A", -40)
        XCTAssertNil(a.disambiguation(for: "Permissions", transform: transform))
        let root = UIElementNode(id: 0, role: "AXWindow", children: [
            a, group(2, "Project B", 160), group(3, "Offscreen", 2000), group(4, "Disabled", 120, enabled: false)])
        let hint = try XCTUnwrap(root.disambiguation(for: "permissions", transform: transform))
        XCTAssertTrue(hint.contains(#"#1 AXButton @(50,30) in "Project A""#))
        XCTAssertTrue(hint.contains(#"#2 AXButton @(150,30) in "Project B""#))
        XCTAssertFalse(hint.contains("Offscreen"))
        XCTAssertFalse(hint.contains("Disabled"))
        XCTAssertFalse(hint.contains("PRIVATE"))
        XCTAssertNil(root.disambiguation(for: "#2", transform: transform))
        XCTAssertEqual(root.matches("#2").first?.id, 2)
    }
}

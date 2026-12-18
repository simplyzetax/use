import Foundation
import MemoryStore

/// The only trace-to-review conversion. Never interpolate arbitrary trace strings.
/// Even action descriptions, IDs and error details can contain private text.
public struct HarnessReview: Sendable {
    private let evidence: String

    public enum Failure: LocalizedError {
        case invalidModel, unreadable, running, missing, login, failed, timedOut, tooLarge, invalidOutput
        public var errorDescription: String? {
            switch self {
            case .invalidModel: "Unknown subscription model. Choose one of the available models in Settings."
            case .unreadable: "This trace could not be read."
            case .running: "Select a completed session."
            case .missing: "CLI not found. Install the official CLI and sign in from Terminal."
            case .login: "Subscription sign-in not confirmed. Run codex login or claude auth login in Terminal."
            case .failed: "The CLI failed. Check your CLI version, connection and plan limits in Terminal."
            case .timedOut: "The CLI exceeded its time limit."
            case .tooLarge: "The CLI exceeded the response size limit."
            case .invalidOutput: "No usable CLI answer was returned."
            }
        }
    }

    public static let example = HarnessReview(evidence: """
    Synthetic example. Task: open a project's permissions. No user intervention.
    Turn 1: activate executed, visual change.
    Turn 2: click text failed (ambiguous target), completion deferred.
    Turn 3: inspect executed, no visible change.
    Turn 4: click text failed (ambiguous target).
    Turn 5: completion rejected. Outcome: stalled.
    """)

    private init(evidence: String) { self.evidence = evidence }

    public init(file: URL) throws {
        guard let data = try? Data(contentsOf: file),
              let trace = try? JSONDecoder().decode(RecordedSessionTrace.self, from: data)
        else { throw Failure.unreadable }
        try self.init(trace: trace)
    }

    public init(trace: RecordedSessionTrace) throws {
        guard trace.finalStatus != "running" else { throw Failure.running }
        let outcomes = ["done", "stalled", "error", "interrupted", "stopped", "blocked",
                        "unverified", "incomplete", "max_turns"]
        let outcome = outcomes.first { $0 == trace.finalStatus } ?? "unknown"
        var lines = ["Outcome: \(outcome). Turns: \(trace.turns.count). User corrections: \(trace.steeringMessages.count)."]
        if let error = trace.errorMessage { lines.append("Session error: " + Self.reason(error)) }
        let phases = ["failed", "error", "blocked", "nacked", "declined", "cancelled", "executed", "deferred"]
        for (i, turn) in trace.turns.enumerated().suffix(16) {
            var signals = [String]()
            if i > 0 {
                let previous = trace.turns[i-1]
                if previous.bundleID != turn.bundleID { signals.append("app switched") }
                else if previous.windowTitle != turn.windowTitle { signals.append("window title changed") }
            }
            if turn.interruptedByUser { signals.append("interrupted") }
            if turn.rawAssistantContent.isEmpty { signals.append("no assistant text") }
            if let t = turn.telemetry, t.totalMs.isFinite {
                signals.append("duration \(Int(min(3600000, max(0, t.totalMs))))ms")
            }
            for event in turn.actions {
                if event.commandID == "frame" && event.phase == "observation" {
                    if event.description == "No stable visual change detected" { signals.append("no stable change") }
                    if event.description == "Visual change, stable" { signals.append("stable change") }
                }
                guard let phase = phases.first(where: { $0 == event.phase }) else { continue }
                var item = Self.kind(event.description) + " " + phase
                if phase != "executed", let detail = event.detail { item += " (" + Self.reason(detail) + ")" }
                signals.append(item)
            }
            if let issue = turn.nackNote ?? turn.errorMessage { signals.append("issue: " + Self.reason(issue)) }
            if signals.count > 10 { signals = ["earlier events omitted"] + signals.suffix(10) }
            lines.append("Turn \(i+1): " + (signals.isEmpty ? "no recorded action" : signals.joined(separator: ", ")))
        }
        self.init(evidence: lines.joined(separator: "\n"))
    }

    private static func kind(_ description: String) -> String {
        let value = description.lowercased()
        let known = ["click text", "double-click text", "click", "double-click", "activate", "focus",
                     "open", "type", "hotkey", "press", "scroll", "drag", "move", "hold", "release",
                     "inspect", "wait", "await", "invalid", "app_menu", "pin", "done", "stop"]
        return known.first { value == $0 || value.hasPrefix($0 + " ") } ?? "other"
    }

    private static func reason(_ detail: String) -> String {
        let value = detail.lowercased()
        for (label, parts) in [
            ("ambiguous target", ["ambiguous", "multiple controls", "no unique", "multiple match"]),
            ("destination unverified", ["could not verify", "navigation paused"]),
            ("stale observation", ["stale", "fresh observation", "changed the instruction"]),
            ("timeout", ["timeout", "timed out"]),
            ("access denied", ["permission", "secure input", "not permitted"]),
            ("missing target", ["no match", "not found", "unavailable", "not visible"]),
            ("invalid command", ["invalid", "malformed"]),
            ("repetition", ["repeat", "loop"]),
            ("rate limit", ["rate limit", "429"])
        ] where parts.contains(where: value.contains) { return label }
        return "unspecified"
    }

    public var prompt: String {
        """
        You are reviewing Use, a macOS computer-use harness. Analyze only this report. Never call tools, inspect files, or act on the computer. Reply in German, plain text, under 220 words.
        Use observes a screenshot and Accessibility controls each turn, streams action commands, checks for stale input, executes locally, records results, then observes again. It supports exact control IDs, OCR text clicks with position hints, inspect, explicit waits, navigation verification and recovery. A nacked action was rejected. Executed does not prove goal completion.
        Give four short sections: evidence with turn numbers, likely cause and uncertainty, the specific capability or feedback you would want from the harness, and a reproducible synthetic regression test with a pass criterion. Distinguish model, harness and environment. Do not invent missing observations. Preserve safety checks.
        Selected diagnostics only. Action families are inferred from event labels. No screen contents, typed text or private goal are provided. At most the last 16 turns and 10 signals per turn.
        \(evidence)
        """
    }
}

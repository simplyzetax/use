import Foundation

/// A short-lived record of transitions within the current request. Compare
/// semantic controls as well as pixels. Motion alone doesn't establish progress.
public struct ActionFeedback {
    private struct Screen: Equatable {
        let window: String
        let controls: Set<String>
    }
    private var before: Screen?
    private var pending: [String] = []
    private var pendingTexts: [String] = []
    private var lastActions: [String] = []
    private var recentTypedTexts: [[String]] = []
    private var transitions: [(from: Screen, to: Screen, actions: [String])] = []
    private var revision: UInt64?
    public init() {}

    public mutating func record(_ action: DesktopAction) {
        switch action {
        case let .text(str):
            pending.append("typed text")
            let normalized = str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if normalized.count >= 2 { pendingTexts.append(normalized) }
        case let .click(button, count, point):
            let target = point.map { "\($0.x),\($0.y)" } ?? "cursor"
            pending.append("click \(button.rawValue) ×\(count) at \(target)")
        case let .clickText(query, button, count, _):
            pending.append("click_text \(button.rawValue) ×\(count) \"\(String(query.prefix(40)))\"")
        case .openURL, .openURLInApp: pending.append("opened URL")
        case .press, .local(.focus), .local(.press), .openApp, .hotkey, .scroll, .drag, .rhythm:
            pending.append(String(action.shortDescription.prefix(100)))
        default: break
        }
        if pending.count > 6 { pending.removeFirst() }
    }

    private static func containsTimedTrial(_ actions: [String]) -> Bool {
        actions.contains { $0.hasPrefix("rhythm ") || $0.hasPrefix("practice ") }
    }

    public mutating func observe(window: String, controls: String, revision: UInt64, gameplay: Bool = false) -> String {
        let names = controls.split(separator: "\n").compactMap { line -> String? in
            guard let start = line.firstIndex(of: "\""), let end = line.lastIndex(of: "\""), start < end else { return nil }
            let name = String(line[line.index(after: start)..<end])
            guard !name.isEmpty else { return nil }
            let prefix = line[..<start]
            if prefix.contains(" [on]") { return "[on] " + name }
            if prefix.contains(" [off]") { return "[off] " + name }
            return name
        }
        let current = Screen(window: window, controls: Set(names))
        let previousActions = lastActions
        let typedNow = pendingTexts
        let recentTextSet = Set(recentTypedTexts.flatMap { $0 })
        defer {
            self.revision = revision
            before = current
            if !pending.isEmpty { lastActions = pending }
            if !typedNow.isEmpty {
                recentTypedTexts.append(typedNow)
                if recentTypedTexts.count > 3 { recentTypedTexts.removeFirst() }
            }
            pending = []
            pendingTexts = []
        }
        guard self.revision == revision else {
            transitions.removeAll()
            lastActions = []
            recentTypedTexts = []
            return ""
        }
        guard let before, !pending.isEmpty else { return "" }
        let repeatedExactBurst = current == before && pending == previousActions && !pending.contains("typed text")
        let repeatedTypedText = !typedNow.isEmpty && typedNow.contains(where: { recentTextSet.contains($0) })
        // In gameplay, alternating Play -> EndScreen (via rhythm/practice) -> Play (via restart)
        // is the normal trial/retry cycle, not a stuck UI toggle loop. Only a restart immediately
        // after a timed trial suppresses `repeats` (so retrying `press r` after a *new* run is fine,
        // while repeating the exact same failed trial or a no-op restart is still caught).
        let restartingAfterTrial = gameplay && current != before && !Self.containsTimedTrial(pending) &&
            transitions.last.map { Self.containsTimedTrial($0.actions) } == true
        let isGameplayTrialCycle = gameplay && (Self.containsTimedTrial(pending) || restartingAfterTrial)
        let repeats = restartingAfterTrial ? 0 : transitions.filter { $0.from == before && $0.to == current && $0.actions == pending }.count
        let reversed = !isGameplayTrialCycle && current != before &&
            transitions.last.map { $0.from == current && $0.to == before } == true
        transitions.append((before, current, pending))
        if transitions.count > 10 { transitions.removeFirst() }
        var lines = ["Last input: " + pending.joined(separator: ", ")]
        if current == before {
            if current.controls.isEmpty {
                lines.append("Accessibility has no labeled controls to compare. Read the newest image, including headings and values. Missing labels do not imply an unchanged screen.")
            } else {
                lines.append("Same window and control labels. Check the pixels or value before repeating.")
            }
        } else {
            if current.window != before.window { lines.append("Active window changed.") }
            let added = current.controls.subtracting(before.controls).sorted().prefix(5)
            let gone = before.controls.subtracting(current.controls).sorted().prefix(5)
            if !added.isEmpty { lines.append("Appeared: " + added.joined(separator: ", ")) }
            if !gone.isEmpty { lines.append("Disappeared: " + gone.joined(separator: ", ")) }
        }
        if !gameplay, current.window != before.window, current.controls.isEmpty {
            lines.append("Check the new window title against the goal now. If the user only asked to open or view this destination and the title matches, finish with done. Report only arrival. Missing controls do not establish that the list is empty or that a change was saved.")
        }
        if repeatedTypedText {
            lines.append("Possible loop. You already typed that exact text in a recent turn — do NOT type the same text again; verify the slide/field and move to the next step.")
        } else if repeatedExactBurst {
            lines.append("Possible loop. You just repeated the exact same input as the previous turn — do NOT repeat it again; verify the screen and move to the next step or try a different approach.")
        } else if (repeats > 0 && !pending.contains("typed text")) || reversed {
            lines.append("Possible loop. Verify progress against the user goal. If stalled, inspect or change strategy instead of replaying the same input.")
        }
        return lines.joined(separator: "\n")
    }
}

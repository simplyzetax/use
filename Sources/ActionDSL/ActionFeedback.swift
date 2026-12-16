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
    private var transitions: [(from: Screen, to: Screen, actions: [String])] = []
    private var revision: UInt64?
    public init() {}

    public mutating func record(_ action: DesktopAction) {
        switch action {
        case .text: pending.append("typed text")
        case let .click(button, count, point):
            let target = point.map { "\($0.x),\($0.y)" } ?? "cursor"
            pending.append("click \(button.rawValue) ×\(count) at \(target)")
        case .openURL, .openURLInApp: pending.append("opened URL")
        case .press, .local(.focus), .local(.press), .openApp, .hotkey, .scroll, .drag, .rhythm:
            pending.append(String(action.shortDescription.prefix(100)))
        default: break
        }
        if pending.count > 6 { pending.removeFirst() }
    }

    public mutating func observe(window: String, controls: String, revision: UInt64) -> String {
        let names = controls.split(separator: "\n").compactMap { line -> String? in
            guard let start = line.firstIndex(of: "\""), let end = line.lastIndex(of: "\""), start < end else { return nil }
            let name = String(line[line.index(after: start)..<end])
            return name.isEmpty ? nil : name
        }
        let current = Screen(window: window, controls: Set(names))
        defer { self.revision = revision; before = current; pending = [] }
        guard self.revision == revision else { transitions.removeAll(); return "" }
        guard let before, !pending.isEmpty else { return "" }
        let repeats = transitions.filter { $0.from == before && $0.to == current && $0.actions == pending }.count
        let reversed = current != before && transitions.last.map { $0.from == current && $0.to == before } == true
        transitions.append((before, current, pending))
        if transitions.count > 10 { transitions.removeFirst() }
        var lines = ["Last input: " + pending.joined(separator: ", ")]
        if current == before {
            lines.append("Same window and control labels. Check the pixels or value before repeating.")
        } else {
            if current.window != before.window { lines.append("Active window changed.") }
            let added = current.controls.subtracting(before.controls).sorted().prefix(5)
            let gone = before.controls.subtracting(current.controls).sorted().prefix(5)
            if !added.isEmpty { lines.append("Appeared: " + added.joined(separator: ", ")) }
            if !gone.isEmpty { lines.append("Disappeared: " + gone.joined(separator: ", ")) }
        }
        if repeats > 0 || reversed {
            lines.append("Possible loop. Verify progress against the user goal. If stalled, inspect or change strategy instead of replaying the same input.")
        }
        return lines.joined(separator: "\n")
    }
}

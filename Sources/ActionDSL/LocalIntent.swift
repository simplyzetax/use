import Foundation

/// Deliberately narrow grammar for explicit single-step input requests.
/// An unresolved app or ambiguous label falls through to ordinary planning.
public enum LocalIntent {
    public static func command(_ goal: String, installed: (String) -> Bool, uniqueControl: (String) -> Bool) -> DesktopAction? {
        let s = goal.trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: ".!")))
        guard !s.contains(where: \.isNewline) else { return nil }
        switch s.lowercased() {
        case "scrolle runter", "scroll runter", "scroll down", "scrolle nach unten": return .scroll(dy:-560,dx:0,point:nil)
        case "scrolle hoch", "scroll hoch", "scroll up", "scrolle nach oben": return .scroll(dy:560,dx:0,point:nil)
        case "cmd+f","press cmd+f","drücke cmd+f": return .press(keys:["cmd","f"])
        case "cmd+l","press cmd+l","drücke cmd+l": return .press(keys:["cmd","l"])
        default: break
        }
        let verbs = ["open ","launch ","öffne ","starte ","bitte öffne "]
        if let verb = verbs.first(where: { s.lowercased().hasPrefix($0) }) {
            let tail = String(s.dropFirst(verb.count))
            if !tail.contains(where: { $0.isWhitespace }), let url = URL(string: tail), ResearchURL.accepts(url) {
                return .openURL(url.absoluteString)
            }
            let name = String(tail.prefix(while: { $0 != "," })).components(separatedBy:" und ").first?
                .components(separatedBy:" and ").first ?? ""
            if !name.isEmpty, !name.contains("/"), name != ".", name != "..", installed(name) { return .openApp(name) }
        }
        for verb in ["click ","klicke auf ","klick auf ","focus ","fokussiere "] where s.lowercased().hasPrefix(verb) {
            let name = String(s.dropFirst(verb.count)).trimmingCharacters(in: .init(charactersIn:"\"“”„"))
            guard !name.isEmpty, !name.hasPrefix("#"), uniqueControl(name) else { return nil }
            return .local(verb.hasPrefix("fo") ? .focus(name) : .press(name))
        }
        return nil
    }

    public static func standalone(_ action: DesktopAction, goal: String) -> Bool {
        guard case let .openApp(name) = action else { return true }
        return goal.trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: ".!"))).hasSuffix(name)
            && !goal.contains(",") && !goal.lowercased().contains(" and ") && !goal.lowercased().contains(" und ")
    }
}

public struct PredictedControl: Sendable, Equatable {
    public let name: String
    public let focus: Bool

    public init?(_ line: String, goal: String) {
        let parts = line.trimmingCharacters(in: .whitespacesAndNewlines).split(separator:" ",maxSplits:1)
        guard parts.count == 2, ["focus","tab"].contains(parts[0]), parts[1].count <= 70,
              !parts[1].hasPrefix("#"), !parts[1].contains(where:\.isNewline) else { return nil }
        name = String(parts[1])
        focus = parts[0] == "focus"
        let searches = goal.range(of: #"\b(search|find|finde|suche|such|suchen|nachschauen)\b"#, options:[.regularExpression,.caseInsensitive]) != nil
        let exact = #"(?<![\p{L}\p{N}])"# + NSRegularExpression.escapedPattern(for:name) + #"(?![\p{L}\p{N}])"#
        guard goal.range(of:exact,options:[.regularExpression,.caseInsensitive]) != nil ||
                (focus && searches && ["search","suche","suchen"].contains(name.lowercased())) else { return nil }
    }

    public func verifiedAction(role: String, matches: Int, sameDestination: Bool,
                               sameRevision: Bool, secure: Bool) -> DesktopAction? {
        guard matches == 1, sameDestination, sameRevision, !secure else { return nil }
        if focus, ["AXSearchField","AXTextField"].contains(role) { return .local(.focus(name)) }
        if !focus, role == "AXTab" { return .local(.press(name)) }
        return nil
    }
}

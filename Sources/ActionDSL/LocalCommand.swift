import Foundation

/// All selectors reference the current window. An ambiguous match is never actionable.
public enum LocalCommand: Equatable, Sendable {
    case waitFor(Condition, String)
    case press(String)
    case appMenu(String)
    case focus(String)
    case pin(String, String)
    case ifExists(String), otherwise, endIf
    case invalid, invalidTiming

    public enum Condition: String, Sendable { case element, focused, window, changed, settled, app, semantic }

    public static func parse(_ verb: String, _ arguments: String) -> Self? {
        let args = arguments.trimmingCharacters(in: .whitespaces)
        let query = args.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        switch verb {
        case "await":
            // Quoted semantic condition: `await "The upload finished"`
            if args.hasPrefix("\""), args.hasSuffix("\""), args.count >= 3 {
                let inner = String(args.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                return inner.isEmpty ? .invalid : .waitFor(.semantic, inner)
            }
            let parts = args.split(separator: " ", maxSplits: 1)
            guard let name = parts.first, let kind = Condition(rawValue: name.lowercased()) else { return .invalid }
            let target = parts.dropFirst().first.map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: " \"")) } ?? ""
            let needsTarget = kind != .settled && kind != .changed
            return needsTarget == target.isEmpty ? .invalid : .waitFor(kind, target)
        case "app_menu": return query.isEmpty ? .invalid : .appMenu(query)
        case "activate": return query.isEmpty ? .invalid : .press(query)
        case "click" where args.hasPrefix("#"): return .press(query)
        case "focus": return query.isEmpty ? .invalid : .focus(query)
        case "pin":
            let pair = args.split(separator: "|", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2, !pair[0].isEmpty, !pair[1].isEmpty else { return .invalid }
            return .pin(pair[0], String(pair[1].prefix(180)))
        case "if_exists": return query.isEmpty ? .invalid : .ifExists(query)
        case "else": return args.isEmpty ? .otherwise : .invalid
        case "end", "endif": return args.isEmpty ? .endIf : .invalid
        default: return nil
        }
    }

    public var description: String {
        switch self {
        case let .waitFor(kind, query): return "await \(kind.rawValue) \(query)"
        case let .appMenu(query): return "app_menu \(query)"
        case let .press(query): return "activate \(query)"
        case let .focus(query): return "focus \(query)"
        case let .pin(query, text): return "pin \(query) | \(text)"
        case let .ifExists(query): return "if_exists \(query)"
        case .otherwise: return "else"
        case .endIf: return "end"
        case .invalid: return "invalid command"
        case .invalidTiming: return "Invalid timing. Use rhythm CYCLES KEY:MS [KEY+KEY:MS ...], 1–64 cycles, 1–16 phases of at least 25 ms, 45000 ms total maximum. Letters, arrows and space only."
        }
    }
}

/// One bounded branch per nesting level, no loops or arbitrary code.
public struct BranchStack {
    private var stack: [(active: Bool, seenElse: Bool)] = []
    public init() {}
    public var active: Bool { stack.allSatisfy(\.active) }
    public var balanced: Bool { stack.isEmpty }
    public mutating func handle(_ command: LocalCommand, exists: (String) -> Bool) -> Bool {
        switch command {
        case let .ifExists(query):
            guard stack.count < 4 else { return false }
            let match = active && exists(query)
            stack.append((match, false))
        case .otherwise:
            guard let last = stack.last, !last.seenElse else { return false }
            stack[stack.count - 1] = (!last.active, true)
        case .endIf: return stack.popLast() != nil
        default: return false
        }
        return true
    }
}

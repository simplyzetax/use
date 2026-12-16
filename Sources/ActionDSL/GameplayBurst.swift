import Foundation

/// Compile a single model response into one interruptible local trial.
/// Never concatenate across a branch, a cue, or a request to release keys.
public enum GameplayBurst {
    public static func compile(_ actions: [DesktopAction]) -> [DesktopAction] {
        var result = [DesktopAction]()
        for action in actions {
            if case let .rhythm(next, false) = action,
               case let .rhythm(prev, false) = result.last,
               prev.until == nil, next.until == nil, prev.score == nil, next.score == nil,
               prev.rhythm.cycles == 1, next.rhythm.cycles == 1,
               let merged = PracticePlan(prev.specification + " " + next.specification.dropFirst(2)) {
                result[result.count-1] = .rhythm(merged, adapt:false)
            } else {
                result.append(action)
            }
        }
        return result
    }

    /// A pointer-only prefix can acquire focus. The runtime must still
    /// re-read and compare the actual window before pressing any keys.
    public static func allowsPrefix(_ actions: [DesktopAction]) -> Bool {
        var clicked = false
        for action in actions {
            switch action {
            case .move: continue
            case .click(.left,1,_) where !clicked: clicked = true
            default: return false
            }
        }
        return true
    }

    public static func permits(_ action: DesktopAction) -> Bool {
        switch action {
        case .hotkey, .text, .openApp, .openURL, .openURLInApp: return false
        case let .press(keys):
            return !keys.contains { ["cmd","command","meta","super","⌘","ctrl","control","option","opt","alt","fn"].contains($0.lowercased()) }
        default: return true
        }
    }
}

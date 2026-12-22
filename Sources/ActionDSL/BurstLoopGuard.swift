import CoreGraphics
import Foundation

/// Intra-turn runaway circuit breaker for streaming desktop action bursts.
/// Detects three degenerate patterns BEFORE they execute dozens of blind OS actions:
/// 1. Hard per-turn OS mutation cap (without re-observing the screen)
/// 2. Period-1 repetition (`A, A, A, ...`)
/// 3. Period-2..4 oscillation (`A, B, A, B, A`, `A, B, C, A, B, C, A`, etc.)
///
/// Passive actions (`status`, `draw`, `clearDrawings`, `wait`, `inspect`, `done`, `vfs*`, conditionals)
/// are intentionally exempt so multi-stroke drawings and narration never trip the guard.
public struct BurstLoopGuard: Sendable {
    public let maxOSActionsPerTurn: Int
    private var history: [Entry] = []

    private struct Entry: Sendable {
        let key: String
        let repeatLimit: Int
    }

    public init(maxOSActionsPerTurn: Int = 12) {
        self.maxOSActionsPerTurn = max(3, maxOSActionsPerTurn)
    }

    public var recordedOSActionCount: Int { history.count }

    /// Records an OS-mutating action if applicable and returns a non-nil abort reason if the burst
    /// has entered a repetition/oscillation loop or exceeded the per-turn OS action cap.
    public mutating func recordAndCheck(_ action: DesktopAction) -> String? {
        guard let entry = Self.classify(action) else { return nil }

        // 1. Hard per-turn OS mutation cap
        if history.count >= maxOSActionsPerTurn {
            return "Exceeded per-turn action cap (\(maxOSActionsPerTurn) OS actions without re-observing the screen)."
        }

        history.append(entry)
        let n = history.count

        // 2. Period-1 repetition: same canonical action repeated past its consecutive limit
        var consecutive = 1
        var idx = n - 2
        while idx >= 0 && history[idx].key == entry.key {
            consecutive += 1
            idx -= 1
        }
        if consecutive > entry.repeatLimit {
            return "Repeated \(action.shortDescription) \(consecutive) times in one burst."
        }

        // 3. Period-2..4 oscillation: e.g. `A, B, A, B, A` (period 2, 5 actions)
        //    or `A, B, C, A, B, C, A` (period 3, 7 actions)
        //    or `move A, click A, move B, click B, ...` (period 4, 9 actions)
        for period in 2...4 {
            let needed = period * 2 + 1
            guard n >= needed else { continue }
            let start = n - needed
            var matchesCycle = true
            for offset in period..<needed {
                if history[start + offset].key != history[start + offset - period].key {
                    matchesCycle = false
                    break
                }
            }
            if matchesCycle {
                // Ensure the cycle actually oscillates (not all identical, already covered by period-1)
                let cycleSlice = history[start..<(start + period)].map(\.key)
                if Set(cycleSlice).count >= 2 {
                    return "Detected repeating \(period)-step action oscillation in one burst (\(action.shortDescription))."
                }
            }
        }

        return nil
    }

    private static func quantize(_ point: CGPoint) -> String {
        // 4px bucket absorbs 1-3px pointer jitter while keeping distinct UI elements separate.
        let qx = Int((point.x / 4.0).rounded())
        let qy = Int((point.y / 4.0).rounded())
        return "\(qx),\(qy)"
    }

    private static func classify(_ action: DesktopAction) -> Entry? {
        switch action {
        case let .click(button, count, point):
            let loc = point.map(quantize) ?? "cursor"
            // Allow at most 2 identical clicks in a row; 3rd identical click in one burst is a loop
            // (double/triple clicks use `click double` / `click triple`).
            return Entry(key: "click:\(button.rawValue):\(count):\(loc)", repeatLimit: 2)

        case let .clickText(query, button, count, near):
            let norm = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let loc = near.map(quantize) ?? "any"
            return Entry(key: "click_text:\(button.rawValue):\(count):\(norm):\(loc)", repeatLimit: 2)

        case let .move(x, y, rel, _):
            let key = rel ? "move:r:\(Int(x.rounded())),\(Int(y.rounded()))" : "move:a:\(quantize(CGPoint(x: x, y: y)))"
            return Entry(key: key, repeatLimit: 4)

        case let .drag(from, to, button, _):
            let startLoc = from.map(quantize) ?? "cursor"
            return Entry(key: "drag:\(button.rawValue):\(startLoc)->\(quantize(to))", repeatLimit: 2)

        case let .scroll(dy, dx, pt):
            let sy = dy > 0 ? "+" : (dy < 0 ? "-" : "0")
            let sx = dx > 0 ? "+" : (dx < 0 ? "-" : "0")
            let loc = pt.map(quantize) ?? "cursor"
            return Entry(key: "scroll:\(sy):\(sx):\(loc)", repeatLimit: 5)

        case let .press(keys):
            let norm = keys.map { $0.lowercased() }.joined(separator: "+")
            // Allow up to 5 repeated presses (e.g. `press cmd+z` or `press down` x5), block 6th.
            return Entry(key: "press:\(norm)", repeatLimit: 5)

        case let .holdKey(key):
            return Entry(key: "hold:\(key.lowercased())", repeatLimit: 3)

        case let .hotkey(hk):
            return Entry(key: "hotkey:\(hk.rawValue)", repeatLimit: 3)

        case let .text(str):
            let norm = str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().prefix(64)
            return Entry(key: "text:\(norm)", repeatLimit: 2)

        case let .openApp(name):
            return Entry(key: "open_app:\(name.lowercased())", repeatLimit: 2)

        case let .openURL(url):
            return Entry(key: "open_url:\(url.lowercased())", repeatLimit: 2)

        case let .openURLInApp(url, app):
            return Entry(key: "open_url:\(url.lowercased()):\(app.lowercased())", repeatLimit: 2)

        case let .local(cmd):
            switch cmd {
            case let .press(sel):
                return Entry(key: "local_press:\(sel.lowercased())", repeatLimit: 2)
            case let .focus(sel):
                return Entry(key: "local_focus:\(sel.lowercased())", repeatLimit: 2)
            case let .menuPath(path):
                return Entry(key: "local_menu:\(path.map { $0.lowercased() }.joined(separator: ">"))", repeatLimit: 2)
            case let .appMenu(item):
                return Entry(key: "local_appmenu:\(item.lowercased())", repeatLimit: 2)
            case let .setValue(sel, val):
                return Entry(key: "local_set:\(sel.lowercased()):\(val.lowercased().prefix(48))", repeatLimit: 2)
            case .waitFor, .ifExists, .otherwise, .endIf, .whenAppears, .pin, .invalid, .invalidTiming:
                return nil
            }

        // Passive, overlay, research, VFS, timing, and terminal actions do not trip the OS burst guard.
        case .status, .draw, .editDrawing, .expandDrawing, .removeDrawing, .clearAnnotations,
             .confirm, .cancelConfirmation, .wait, .sleep, .inspect, .done, .stop,
             .research, .rhythm, .release, .releaseKey, .holdMouse, .vfs:
            return nil
        }
    }
}

import Foundation

/// Turns raw DesktopActions and streaming model reasoning into ultra-concise,
/// intuitive single-line live activity descriptions for the floating top bar.
public enum ActivityNarrator {
    public struct Summary: Equatable, Sendable {
        public let icon: String
        public let text: String
        public let isPassiveWait: Bool

        public init(icon: String, text: String, isPassiveWait: Bool = false) {
            self.icon = icon
            self.text = text
            self.isPassiveWait = isPassiveWait
        }
    }

    public static func describe(_ action: DesktopAction, targetLabel: String? = nil, appName: String = "screen") -> Summary {
        let app = appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "screen" : appName
        switch action {
        case let .status(msg):
            return Summary(icon: "sparkles", text: clip(msg, max: 64))

        case let .click(btn, count, _):
            let verb: String
            let icon: String
            if count == 2 {
                verb = "Double-clicking"
                icon = "cursorarrow.click.2"
            } else if count == 3 {
                verb = "Triple-clicking"
                icon = "cursorarrow.click.2"
            } else if btn == .right {
                verb = "Right-clicking"
                icon = "cursorarrow.click"
            } else {
                verb = "Clicking"
                icon = "cursorarrow.click"
            }
            if let label = cleanTarget(targetLabel) {
                return Summary(icon: icon, text: "\(verb) \"\(clip(label, max: 36))\"")
            }
            return Summary(icon: icon, text: "\(verb) in \(clip(app, max: 24))")

        case let .clickText(query, btn, count, _):
            let verb = count == 2 ? "Double-clicking" : (btn == .right ? "Right-clicking" : "Finding & clicking")
            return Summary(icon: "text.viewfinder", text: "\(verb) \"\(clip(query, max: 34))\"")

        case let .text(str):
            return Summary(icon: "keyboard", text: "Typing \"\(clip(str, max: 32))\"")

        case let .press(keys):
            return Summary(icon: "command", text: "Pressing \(formatKeyChord(keys))")

        case let .hotkey(hk):
            return Summary(icon: "command", text: "Shortcut · \(hk.rawValue.replacingOccurrences(of: "_", with: " "))")

        case let .openApp(name):
            return Summary(icon: "app.badge", text: "Opening \(clip(name, max: 28))…")

        case let .openURL(raw), let .openURLInApp(raw, _):
            return Summary(icon: "globe", text: "Opening \(cleanHost(raw))…")

        case let .scroll(dy, dx, _):
            let dir = dy < 0 ? "down" : (dy > 0 ? "up" : (dx < 0 ? "right" : "left"))
            return Summary(icon: "arrow.up.arrow.down", text: "Scrolling \(dir) in \(clip(app, max: 22))")

        case .drag:
            return Summary(icon: "hand.draw", text: "Dragging in \(clip(app, max: 24))")

        case .move:
            return Summary(icon: "cursorarrow.motionlines", text: "Moving pointer…", isPassiveWait: true)

        case .holdKey(let key):
            return Summary(icon: "keyboard", text: "Holding \(key.uppercased())")

        case .holdMouse:
            return Summary(icon: "cursorarrow.click", text: "Holding mouse button")

        case .release, .releaseKey:
            return Summary(icon: "hand.raised", text: "Releasing input", isPassiveWait: true)

        case let .rhythm(_, adapt):
            return Summary(icon: "waveform.path", text: adapt ? "Adapting key timing…" : "Running key sequence…")

        case .inspect:
            return Summary(icon: "magnifyingglass", text: "Reading \(clip(app, max: 24)) controls…")

        case let .research(query, _):
            return Summary(icon: "globe", text: "Researching \"\(clip(query, max: 34))\"…")

        case let .local(cmd):
            switch cmd {
            case let .press(target), let .focus(target):
                if target.hasPrefix("#"), let label = cleanTarget(targetLabel) {
                    return Summary(icon: "cursorarrow.click", text: "Selecting \"\(clip(label, max: 34))\"")
                }
                return Summary(icon: "cursorarrow.click", text: "Selecting \"\(clip(target, max: 34))\"")
            case let .appMenu(title):
                return Summary(icon: "menubar.rectangle", text: "Opening menu \"\(clip(title, max: 34))\"")
            case let .menuPath(segments):
                return Summary(icon: "menubar.rectangle", text: "Menu · \(clip(segments.joined(separator: " › "), max: 36))")
            case let .setValue(target, _):
                return Summary(icon: "bolt.horizontal.fill", text: "Setting \"\(clip(target, max: 30))\"")
            case let .whenAppears(cond, _):
                return Summary(icon: "bolt.circle", text: "Auto-step on \"\(clip(cond, max: 30))\"")
            case let .waitFor(.semantic, condition):
                return Summary(icon: "bolt.circle", text: "Waiting: \(clip(condition, max: 36))", isPassiveWait: false)
            case let .waitFor(.app, name):
                return Summary(icon: "clock", text: "Waiting for \(clip(name, max: 26))…", isPassiveWait: true)
            case let .waitFor(.window, title):
                return Summary(icon: "clock", text: "Waiting for \"\(clip(title, max: 26))\"…", isPassiveWait: true)
            case let .waitFor(.element, label), let .waitFor(.focused, label):
                return Summary(icon: "clock", text: "Waiting for \"\(clip(label, max: 26))\"…", isPassiveWait: true)
            case .waitFor:
                return Summary(icon: "clock", text: "Checking result…", isPassiveWait: true)
            case .pin:
                return Summary(icon: "pin", text: "Pinning label on screen…")
            default:
                return Summary(icon: "gearshape", text: clip(cmd.description, max: 48), isPassiveWait: true)
            }

        case .wait, .sleep:
            return Summary(icon: "clock", text: "Checking result…", isPassiveWait: true)

        case .draw, .editDrawing, .expandDrawing:
            return Summary(icon: "pencil.tip.crop.circle", text: "Annotating screen…")

        case .removeDrawing, .clearAnnotations:
            return Summary(icon: "eraser", text: "Updating annotations…")

        case .vfs:
            return Summary(icon: "tray.full", text: "Checking memory…", isPassiveWait: true)

        case .confirm(_, _, let reason):
            return Summary(icon: "exclamationmark.shield", text: "Confirm: \(clip(reason, max: 40))")

        case .cancelConfirmation:
            return Summary(icon: "xmark.circle", text: "Cancelled confirmation", isPassiveWait: true)

        case .done:
            return Summary(icon: "checkmark.circle.fill", text: "Finishing up…")

        case .stop:
            return Summary(icon: "stop.circle", text: "Stopping…")
        }
    }

    /// Extracts the newest readable intent snippet from a live reasoning token stream.
    public static func extractThoughtHeadline(from reasoning: String) -> String? {
        let cleaned = reasoning
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "*", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count >= 10 else { return nil }

        // Split into candidate lines / sentences and pick the most recent informative one.
        let fragments = cleaned
            .components(separatedBy: CharacterSet(charactersIn: "\n.!?"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 8 }

        for raw in fragments.reversed() {
            var line = raw
            // Strip leading list markers or conversational filler
            while line.hasPrefix("-") || line.hasPrefix("•") || line.hasPrefix("#") {
                line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            for prefix in ["Okay, ", "Ok, ", "Wait, ", "Wait — ", "Hmm, ", "So, ", "Now, ", "First, ", "Actually, ", "Actually "] {
                if line.hasPrefix(prefix) {
                    line = String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                }
            }
            guard line.count >= 8 else { continue }
            // Skip raw coordinate dumps or JSON fragments
            if line.hasPrefix("{") || line.hasPrefix("[") || line.contains("\"commands\"") { continue }
            let capitalized = line.prefix(1).uppercased() + line.dropFirst()
            return clip(capitalized, max: 62)
        }
        return nil
    }

    public static func formatKeyChord(_ keys: [String]) -> String {
        let mapped = keys.map { key -> String in
            switch key.lowercased() {
            case "cmd", "command", "meta", "super": return "⌘"
            case "shift": return "⇧"
            case "opt", "option", "alt": return "⌥"
            case "ctrl", "control": return "⌃"
            case "return", "enter": return "↩"
            case "escape", "esc": return "⎋"
            case "delete", "backspace": return "⌫"
            case "tab": return "⇥"
            case "space": return "Space"
            case "up": return "↑"
            case "down": return "↓"
            case "left": return "←"
            case "right": return "→"
            default: return key.count == 1 ? key.uppercased() : key
            }
        }
        let modifiers = Set(["⌘", "⇧", "⌥", "⌃"])
        let allCompact = mapped.allSatisfy { modifiers.contains($0) || $0.count == 1 }
        return allCompact ? mapped.joined() : mapped.joined(separator: " + ")
    }

    private static func cleanHost(_ raw: String) -> String {
        let normalized = raw.contains("://") ? raw : "https://" + raw
        if let url = URL(string: normalized), var host = url.host, !host.isEmpty {
            if host.hasPrefix("www.") { host = String(host.dropFirst(4)) }
            return clip(host, max: 32)
        }
        return clip(raw, max: 32)
    }

    private static func cleanTarget(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func clip(_ text: String, max: Int) -> String {
        let singleLine = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard singleLine.count > max else { return singleLine }
        return String(singleLine.prefix(max - 1)) + "…"
    }
}

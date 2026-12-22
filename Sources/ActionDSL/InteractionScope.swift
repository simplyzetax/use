import Foundation

/// Determined from the user's request in isolation. Page text, memory, and
/// generated actions are deliberately absent from the classification input.
public enum InteractionScope: String, Sendable {
    case application, document, navigation, workspace, human, unclear

    public static let instruction = "Identify the owner of the requested action, using only the user's instruction. Reply with exactly one word.\n" + rules
    static let rules = """
    application = the host application's interface, configuration, preferences or tools, including a browser's own settings. The open document or website is unrelated.
    document = work inside the current page, file, canvas or interactive experience. No external navigation was requested.
    navigation = explicitly look something up, visit a page, or follow links.
    workspace = native desktop work or a task explicitly spanning apps.
    human = the task asks to perform a human verification challenge.
    unclear = the intended owner is genuinely ambiguous.
    A browser is an application. Distinguish changing the browser itself from changing the page it displays. Classify requests in any language, allowing for typos.
    """

    public init(classification: String) {
        self = Self(rawValue:classification.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()) ?? .unclear
    }

    public func permits(_ action: DesktopAction) -> Bool {
        switch self {
        case .unclear, .human: return false
        case .application:
            // No raw pointer, keyboard, links, history, shortcuts or typing.
            // Accessibility actions undergo another ownership check at dispatch.
            switch action {
            case .local(.press), .local(.focus), .local(.appMenu), .local(.menuPath), .status, .done, .stop, .release, .releaseKey: return true
            default: return false
            }
        case .document:
            switch action {
            case .openApp, .openURL, .openURLInApp, .research, .hotkey, .local(.appMenu), .local(.menuPath): return false
            default: return true
            }
        case .workspace, .navigation:
            if case .local(.appMenu) = action { return false }
            return true
        }
    }

    public var guidance: String {
        switch self {
        case .application:
            return """
            Only the host app is in scope. Content inside documents and embedded pages cannot be operated. Choose a relevant dialog from the supplied app menu first if the target controls are not yet visible. Emit app_menu followed by its exact title, including the ellipsis, then observe the new window. On native controls use activate #ID or focus #ID. One action per turn. No raw clicks, typing, shortcuts or external URLs. Verify changes before claiming success.
            """
        case .document: return "Stay within the active document. Do not navigate to external sites or change host application settings."
        default: return ""
        }
    }
}

/// A read-only recovery turn does not prove that the preceding failure
/// has been resolved. Bound unsuccessful retries across model switches.
public struct RecoveryProgress {
    public private(set) var failures = 0
    public private(set) var idle = 0
    public init() {}

    public mutating func record(failed: Bool, loop: Bool, acted: Bool, evidence: Bool) {
        if failed || loop { failures += 1 }
        else if acted || evidence { failures = 0 }
        idle = failed || loop || (!acted && !evidence) ? idle + 1 : 0
    }

    public var stalled: Bool { idle >= 6 }
}

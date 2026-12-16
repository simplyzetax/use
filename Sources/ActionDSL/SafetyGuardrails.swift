import CoreGraphics
import Foundation

public struct SafetyAssessment: Sendable, Equatable {
    public enum Decision: Sendable, Equatable {
        case allow
        case requireConfirmation(reason: String, durationMs: Int)
        case block(reason: String)
    }

    public let decision: Decision
    public init(_ decision: Decision) { self.decision = decision }
}

/// Deterministic, <1 ms client-side safety guardrail replacing Skydive's server-side GPU activation probes.
/// Inspects pending actions against active app context, Secure Input state, and destructive command patterns.
public struct SafetyGuardrails: Sendable {
    public struct Context: Sendable {
        public let frontmostBundleID: String?
        public let frontmostAppName: String?
        public let isSecureInputActive: Bool
        public let strictMode: Bool

        public init(
            frontmostBundleID: String? = nil,
            frontmostAppName: String? = nil,
            isSecureInputActive: Bool = false,
            strictMode: Bool = false
        ) {
            self.frontmostBundleID = frontmostBundleID
            self.frontmostAppName = frontmostAppName
            self.isSecureInputActive = isSecureInputActive
            self.strictMode = strictMode
        }
    }

    private static let terminalBundleIDs: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "dev.warp.Warp-Stable",
        "com.mitchellh.ghostty",
        "io.alacritty",
        "net.kovidgoyal.kitty",
    ]

    private static let messagingBundleIDs: Set<String> = [
        "com.apple.mail",
        "com.apple.MobileSMS",
        "com.tinyspeck.slackmacgap",
        "com.hnc.Discord",
        "ru.keepcoder.Telegram",
        "net.whatsapp.WhatsApp",
    ]

    private static let destructiveShellPatterns: [String] = [
        "rm -rf", "rm -fr", "sudo rm", "mkfs", "dd if=", "diskutil erase",
        "chmod -R 777", "curl | sh", "curl | bash", ":(){", "shutdown", "reboot",
    ]

    public init() {}

    public func evaluate(_ action: DesktopAction, context: Context) -> SafetyAssessment {
        if case .rhythm = action,
           context.isSecureInputActive || Self.terminalBundleIDs.contains(context.frontmostBundleID ?? "") ||
           Self.messagingBundleIDs.contains(context.frontmostBundleID ?? "") {
            return SafetyAssessment(.block(reason: "Timed keyboard input is unavailable in this context."))
        }
        // 1. Never blindly type into macOS Secure Input (password/keychain/Touch ID prompts)
        if context.isSecureInputActive {
            switch action {
            case .text, .press:
                return SafetyAssessment(.requireConfirmation(
                    reason: "Password or Secure Input field is active",
                    durationMs: 4000
                ))
            default:
                break
            }
        }

        // 2. Check destructive terminal commands
        if let bundle = context.frontmostBundleID, Self.terminalBundleIDs.contains(bundle) {
            if case let .text(typed) = action {
                let lower = typed.lowercased()
                for pattern in Self.destructiveShellPatterns where lower.contains(pattern) {
                    return SafetyAssessment(.requireConfirmation(
                        reason: "Potentially destructive shell command (\(pattern))",
                        durationMs: 4500
                    ))
                }
            }
        }

        // 3. Check send shortcuts in mail/messaging apps in strict/careful mode
        if context.strictMode,
           let bundle = context.frontmostBundleID,
           Self.messagingBundleIDs.contains(bundle)
        {
            if case let .press(keys) = action {
                let keySet = Set(keys)
                if keySet.contains("return") && (keySet.contains("cmd") || keySet.contains("command") || keySet.contains("shift")) {
                    return SafetyAssessment(.requireConfirmation(
                        reason: "Sending message in \(context.frontmostAppName ?? "messaging app")",
                        durationMs: 3500
                    ))
                }
            }
        }

        // 4. Explicit model-requested confirm always triggers the confirmation pill
        if case let .confirm(ms, _, reason) = action {
            return SafetyAssessment(.requireConfirmation(reason: reason, durationMs: ms))
        }

        return SafetyAssessment(.allow)
    }
}

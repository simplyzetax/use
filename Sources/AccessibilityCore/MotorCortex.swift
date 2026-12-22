import ActionDSL
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Closed-loop local Motor Cortex (sub-3 ms sensory-motor verification & aim-assist).
///
/// 1. **Micro-Spiral Aim-Assist (`snapToInteractiveControl`)**:
///    Before a raw coordinate click lands on dead background whitespace, probes a tiny
///    8-direction spiral (r = 8pt, 14pt) via `AXUIElementCopyElementAtPosition` without
///    moving the cursor. If a single unambiguous small interactive control sits nearby,
///    snaps dead-center onto it on Try #1!
/// 2. **Pre-Typing Focus Guard (`ensureEditableFocus`)**:
///    Verifies `kAXFocusedUIElementAttribute` is an editable field before typing text;
///    if a preceding click missed slightly, auto-focuses a unique nearby text field instead
///    of spraying keystrokes as accidental app hotkeys.
/// 3. **Element-At-Point Lookup (`describeElement`)**:
///    Lightweight <2 ms probe for Magnetic Co-Pilot user-pointer steering and Temporal Deixis.
public enum MotorCortex {
    public struct PointElement: Sendable, Equatable {
        public let role: String
        public let label: String
        public let frame: CGRect?
        public let isInteractive: Bool
        public let isEditable: Bool
    }

    public struct SnapResult: Sendable, Equatable {
        public let desktopPoint: CGPoint
        public let snapped: Bool
        public let label: String?
        public let offsetPoints: Double
    }

    public enum FocusGuardResult: Sendable, Equatable {
        case alreadyEditable
        case autoFocused(String?)
        case nonEditable(focusedRole: String?)
        case skipped
    }

    private static let interactiveRoles: Set<String> = [
        "AXButton", "AXLink", "AXTextField", "AXTextArea", "AXCheckBox", "AXRadioButton",
        "AXPopUpButton", "AXMenuButton", "AXMenuItem", "AXTab", "AXSlider", "AXComboBox",
        "AXSearchField", "AXSwitch", "AXDisclosureTriangle", "AXIncrementor",
    ]

    private static let editableRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox",
    ]

    /// Pure geometry helper (exposed for deterministic unit testing without OS AX calls).
    public static func selectUniqueSpiralTarget(
        original: CGPoint,
        probes: [(role: String, label: String, frame: CGRect, isInteractive: Bool)]
    ) -> SnapResult {
        var unique: [(label: String, frame: CGRect, dist: Double)] = []
        for probe in probes {
            guard probe.isInteractive,
                  probe.frame.width >= 6, probe.frame.height >= 6,
                  probe.frame.width <= 320, probe.frame.height <= 96
            else { continue }
            let center = CGPoint(x: probe.frame.midX, y: probe.frame.midY)
            let dist = hypot(center.x - original.x, center.y - original.y)
            guard dist <= 28.0 else { continue }
            let alreadySeen = unique.contains { existing in
                abs(existing.frame.minX - probe.frame.minX) < 2 &&
                abs(existing.frame.minY - probe.frame.minY) < 2 &&
                abs(existing.frame.width - probe.frame.width) < 2 &&
                abs(existing.frame.height - probe.frame.height) < 2
            }
            if !alreadySeen {
                unique.append((probe.label, probe.frame, dist))
            }
        }
        // Only snap when there is a single unambiguous interactive target nearby!
        guard unique.count == 1, let match = unique.first else {
            return SnapResult(desktopPoint: original, snapped: false, label: nil, offsetPoints: 0)
        }
        let target = CGPoint(x: match.frame.midX, y: match.frame.midY)
        return SnapResult(
            desktopPoint: target,
            snapped: match.dist >= 1.5,
            label: match.label.isEmpty ? nil : match.label,
            offsetPoints: match.dist
        )
    }

    /// Inspects the live Accessibility element under `desktopPoint` for `pid` (<2 ms).
    public static func describeElement(at desktopPoint: CGPoint, pid: pid_t) -> PointElement? {
        guard pid > 0, pid != getpid() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.04)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(desktopPoint.x), Float(desktopPoint.y), &hit) == .success,
              let elem = hit,
              let role = copyString(elem, kAXRoleAttribute as CFString)
        else { return nil }
        if copyString(elem, kAXSubroleAttribute as CFString) == "AXSecureTextField" {
            return PointElement(role: role, label: "Secure Field", frame: copyFrame(elem), isInteractive: true, isEditable: false)
        }
        let label = [
            copyString(elem, kAXTitleAttribute as CFString),
            copyString(elem, kAXDescriptionAttribute as CFString),
            copyString(elem, kAXValueAttribute as CFString),
        ].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty } ?? ""
        let enabled = copyBool(elem, kAXEnabledAttribute as CFString) ?? true
        return PointElement(
            role: role,
            label: String(label.prefix(64)),
            frame: copyFrame(elem),
            isInteractive: enabled && interactiveRoles.contains(role),
            isEditable: enabled && editableRoles.contains(role)
        )
    }

    /// Probes `(x, y)` and—if it lands on non-interactive dead whitespace—checks an 8-point micro-spiral
    /// (r = 8pt, 14pt) to snap dead-center onto an unambiguous interactive control on the first try!
    public static func snapToInteractiveControl(at desktopPoint: CGPoint, pid: pid_t) -> SnapResult {
        guard pid > 0, pid != getpid() else {
            return SnapResult(desktopPoint: desktopPoint, snapped: false, label: nil, offsetPoints: 0)
        }
        // If the exact point already hits an interactive control (or text input), never move it.
        if let direct = describeElement(at: desktopPoint, pid: pid), direct.isInteractive {
            return SnapResult(
                desktopPoint: desktopPoint,
                snapped: false,
                label: direct.label.isEmpty ? nil : direct.label,
                offsetPoints: 0
            )
        }

        let offsets: [(CGFloat, CGFloat)] = [
            (8, 0), (-8, 0), (0, 8), (0, -8),
            (10, 10), (-10, 10), (10, -10), (-10, -10),
            (14, 0), (-14, 0), (0, 14), (0, -14),
        ]
        var candidates: [(role: String, label: String, frame: CGRect, isInteractive: Bool)] = []
        for (dx, dy) in offsets {
            let p = CGPoint(x: desktopPoint.x + dx, y: desktopPoint.y + dy)
            guard let info = describeElement(at: p, pid: pid),
                  info.isInteractive,
                  let frame = info.frame
            else { continue }
            candidates.append((info.role, info.label, frame, true))
        }
        return selectUniqueSpiralTarget(original: desktopPoint, probes: candidates)
    }

    /// Pre-typing focus guard: checks whether the frontmost app currently focuses an editable control.
    /// If not, and a unique editable text field sits within 24 pt of `nearDesktopPoint`, focuses it cleanly!
    public static func ensureEditableFocus(pid: pid_t, nearDesktopPoint: CGPoint?) -> FocusGuardResult {
        guard pid > 0, pid != getpid(), !AXSnapshotter.isSecureInputActive() else { return .skipped }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.05)

        var focusObj: CFTypeRef?
        var focusedRole: String?
        if AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focusObj) == .success,
           let focusObj, CFGetTypeID(focusObj) == AXUIElementGetTypeID()
        {
            let focused = focusObj as! AXUIElement
            focusedRole = copyString(focused, kAXRoleAttribute as CFString)
            if let role = focusedRole {
                if editableRoles.contains(role) { return .alreadyEditable }
                // Web/Electron contenteditable divs & terminals expose settable selected text range or value
                var valueSettable = DarwinBoolean(false)
                var rangeSettable = DarwinBoolean(false)
                _ = AXUIElementIsAttributeSettable(focused, kAXValueAttribute as CFString, &valueSettable)
                _ = AXUIElementIsAttributeSettable(focused, kAXSelectedTextRangeAttribute as CFString, &rangeSettable)
                if valueSettable.boolValue || rangeSettable.boolValue || role == "AXWebArea" {
                    return .alreadyEditable
                }
            }
        }

        guard let near = nearDesktopPoint else {
            return .nonEditable(focusedRole: focusedRole)
        }
        let offsets: [(CGFloat, CGFloat)] = [(0, 0), (0, -14), (0, 14), (-16, 0), (16, 0), (0, -24), (0, 24)]
        var foundElement: AXUIElement?
        var foundFrame: CGRect?
        var foundLabel: String?
        for (dx, dy) in offsets {
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(app, Float(near.x + dx), Float(near.y + dy), &hit) == .success,
                  let elem = hit,
                  let role = copyString(elem, kAXRoleAttribute as CFString),
                  editableRoles.contains(role),
                  copyString(elem, kAXSubroleAttribute as CFString) != "AXSecureTextField",
                  copyBool(elem, kAXEnabledAttribute as CFString) != false
            else { continue }
            let frame = copyFrame(elem)
            if let existing = foundElement, !CFEqual(existing, elem) {
                if let ef = foundFrame, let nf = frame,
                   abs(ef.minX - nf.minX) > 2 || abs(ef.minY - nf.minY) > 2 {
                    return .nonEditable(focusedRole: focusedRole) // Ambiguous fields nearby
                }
            } else {
                foundElement = elem
                foundFrame = frame
                foundLabel = copyString(elem, kAXTitleAttribute as CFString) ?? copyString(elem, kAXDescriptionAttribute as CFString)
            }
        }
        if let target = foundElement,
           AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
        {
            return .autoFocused(foundLabel)
        }
        return .nonEditable(focusedRole: focusedRole)
    }

    // MARK: - Low-level AX attribute helpers

    private static func copyString(_ element: AXUIElement, _ attr: CFString) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr, &value) == .success else { return nil }
        return value as? String
    }

    private static func copyBool(_ element: AXUIElement, _ attr: CFString) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr, &value) == .success else { return nil }
        return (value as? NSNumber)?.boolValue
    }

    private static func copyFrame(_ element: AXUIElement) -> CGRect? {
        var posVal: CFTypeRef?
        var sizeVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posVal) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeVal) == .success,
              let posVal, let sizeVal,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID()
        else { return nil }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz)
        else { return nil }
        return CGRect(origin: pt, size: sz)
    }
}

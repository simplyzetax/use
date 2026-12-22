import ActionDSL
import AppKit
import ApplicationServices
@preconcurrency import Carbon
import CoreGraphics
import Foundation
import IOKit.hidsystem

/// Magic userData tag stamped onto every synthetic CGEvent posted by Use.
/// Allows PhysicalInputMonitor to distinguish physical human input from AI input with 100% accuracy (matching Skydive).
public enum SyntheticEventTag {
    public static let magicUserData: Int64 = 0x5553_4553_4B59_4456 // "USESKYDV"
}

public final class TaggedEventSource: @unchecked Sendable {
    public let source: CGEventSource?

    public init() {
        // Use .privateState so synthetic typing/clicks never collide with live HID hardware state or coalescing.
        let src = CGEventSource(stateID: .privateState) ?? CGEventSource(stateID: .hidSystemState)
        if let src {
            src.userData = SyntheticEventTag.magicUserData
            src.localEventsSuppressionInterval = 0.0
        }
        self.source = src
    }

    public func stamp(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: SyntheticEventTag.magicUserData)
    }
}

public enum InputExecutionError: Error, LocalizedError {
    case accessibilityDenied
    case interruptedByUser
    case invalidKey(String)
    case eventCreationFailed
    case missingWindow

    public var errorDescription: String? {
        switch self {
        case .accessibilityDenied: return "Accessibility permission is required to control mouse and keyboard."
        case .interruptedByUser: return "Interrupted by physical user input."
        case let .invalidKey(k): return "Unknown key: \(k)"
        case .missingWindow: return "Cannot identify a window behind Use. No input sent."
        case .eventCreationFailed: return "macOS could not create the requested CGEvent."
        }
    }
}

/// High-precision, Skydive-style desktop executor:
/// - Tagged synthetic CGEvents (`SyntheticEventTag.magicUserData`)
/// - Logarithmic Fitts-calibrated cursor travel (`deliberate`, `balanced`, `fast`) with mid-flight cursor bending
/// - Adaptive per-app/tier motor timings + Paste-Teleport (25x faster long-text entry with clipboard restore)
/// - Smooth client-side straight-drag interpolation + Force Touch micro-haptics
/// - Layout-independent Unicode typing with live streaming chunk support
public final class DesktopExecutor: @unchecked Sendable {
    public struct MotorTimingProfile: Sendable, Equatable {
        public let keyEventDelayMs: Double
        public let hoverSettleMs: Double
        public let clickHoldMs: Double
        public let postTextDrainMs: Double
        public let modifierDelayMs: Double
        public let keyHoldMs: Double

        public static func resolve(cursorSpeed: CursorSpeed, bundleID: String?, explicitTextDelayMs: Double?) -> Self {
            let isTerminalOrHeavy = bundleID.map { id in
                terminalBundles.contains(id) || id.contains("electron")
            } ?? false
            switch cursorSpeed {
            case .fast:
                return Self(
                    keyEventDelayMs: explicitTextDelayMs ?? (isTerminalOrHeavy ? 1.5 : 0.45),
                    hoverSettleMs: isTerminalOrHeavy ? 10.0 : 5.0,
                    clickHoldMs: isTerminalOrHeavy ? 14.0 : 9.0,
                    postTextDrainMs: isTerminalOrHeavy ? 22.0 : 12.0,
                    modifierDelayMs: 4.0,
                    keyHoldMs: 10.0
                )
            case .balanced:
                return Self(
                    keyEventDelayMs: explicitTextDelayMs ?? (isTerminalOrHeavy ? 2.5 : 1.2),
                    hoverSettleMs: isTerminalOrHeavy ? 16.0 : 10.0,
                    clickHoldMs: 14.0,
                    postTextDrainMs: 18.0,
                    modifierDelayMs: 6.0,
                    keyHoldMs: 12.0
                )
            case .deliberate:
                return Self(
                    keyEventDelayMs: explicitTextDelayMs ?? 3.5,
                    hoverSettleMs: 20.0,
                    clickHoldMs: 18.0,
                    postTextDrainMs: 28.0,
                    modifierDelayMs: 8.0,
                    keyHoldMs: 16.0
                )
            }
        }
    }

    public static let terminalBundles: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "dev.warp.Warp-Stable",
        "com.mitchellh.ghostty",
        "io.alacritty",
        "net.kovidgoyal.kitty",
    ]

    public var cursorSpeed: CursorSpeed = .balanced
    /// Optional explicit override for per-key event delay; nil uses adaptive `MotorTimingProfile`.
    public var textEventDelayMs: Double? = nil
    /// Uses snapshot/paste/restore (`Cmd+V`) for safe strings >= `pasteTeleportMinChars` outside Terminals/Secure Input.
    public var enablePasteTeleport: Bool = true
    public var pasteTeleportMinChars: Int = 14
    /// Subtle Force Touch trackpad tick on clicks & confirmations.
    public var hapticsEnabled: Bool = true
    public var onCursorMoved: (@Sendable (CGPoint) -> Void)?
    public var onClickRipple: (@Sendable (CGPoint, MouseButton) -> Void)?

    private let eventSource = TaggedEventSource()
    private let lock = NSLock()
    @MainActor public weak var composerPanel: NSPanel?
    private var heldMouseButton: MouseButton?
    private var heldDestination: ComposerDestination?
    private var directedRelease: CGEvent?
    private var heldKeys: Set<CGKeyCode> = []
    private var keyOwners: [CGKeyCode: pid_t] = [:]
    private var heldModifiers: CGEventFlags = []
    private var lastClickLocation: CGPoint?
    private var lastClickTime: Double = 0
    private var lastClickCount: Int = 0
    private var lastTextTypedTime: Double = 0
    private var lastModifierChordTime: Double = 0
    private var pendingMidFlightTarget: CGPoint?

    public init(cursorSpeed: CursorSpeed = .balanced, textEventDelayMs: Double? = nil) {
        self.cursorSpeed = cursorSpeed
        self.textEventDelayMs = textEventDelayMs
    }

    /// Smoothly bends an in-flight interpolated cursor move to a corrected target before touchdown!
    public func retargetActiveMove(to newTarget: CGPoint) {
        lock.withLock { pendingMidFlightTarget = newTarget }
    }

    /// Returns whether a string is eligible for Paste-Teleport (pure helper for testing).
    public static func shouldUsePasteTeleport(
        text: String,
        bundleID: String?,
        isSecureInput: Bool,
        enabled: Bool = true,
        minChars: Int = 14
    ) -> Bool {
        guard enabled, !isSecureInput, text.count >= minChars else { return false }
        if let bundleID, terminalBundles.contains(bundleID) { return false }
        if text.contains("\n") || text.contains("\r") || text.contains("\t") { return false }
        return true
    }

    @MainActor
    public func triggerHaptic(_ pattern: NSHapticFeedbackManager.FeedbackPattern = .alignment) {
        guard hapticsEnabled else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now)
    }

    private func activeTimingProfile() -> MotorTimingProfile {
        let bundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        return MotorTimingProfile.resolve(cursorSpeed: cursorSpeed, bundleID: bundle, explicitTextDelayMs: textEventDelayMs)
    }

    public static func hasAccessibilityPermission(prompt: Bool = false) -> Bool {
        let opts = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    public func currentPointerLocation() -> CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    // MARK: - Pointer Motion (Fitts Logarithmic / Instant)

    @MainActor
    public func move(
        to target: CGPoint,
        explicitSpeed: Double? = nil,
        isCancelled: @Sendable () -> Bool = { false }
    ) async throws {
        lock.withLock { pendingMidFlightTarget = nil }
        var start = currentPointerLocation()
        var currentTarget = target
        var dx = currentTarget.x - start.x
        var dy = currentTarget.y - start.y
        let dist = hypot(dx, dy)

        let duration = cursorSpeed.travelDuration(distancePoints: dist, explicitSpeed: explicitSpeed)
        let activeDragButton = lock.withLock { heldMouseButton }

        if duration <= 0.008 {
            if isCancelled() { throw InputExecutionError.interruptedByUser }
            let finalPt = lock.withLock { () -> CGPoint in
                let override = pendingMidFlightTarget
                pendingMidFlightTarget = nil
                return override ?? currentTarget
            }
            try postMouseMove(to: finalPt, dragging: activeDragButton)
            onCursorMoved?(finalPt)
            return
        }

        // Smooth 120 Hz interpolated curve (ease-out cubic) supporting live mid-flight retargeting
        let steps = max(2, Int((duration * 120.0).rounded()))
        let stepNs = UInt64((duration / Double(steps)) * 1_000_000_000)
        var currentPt = start
        var segmentStartStep = 0

        for i in 1...steps {
            if isCancelled() { throw InputExecutionError.interruptedByUser }
            if let bent = lock.withLock({ () -> CGPoint? in
                let p = pendingMidFlightTarget
                pendingMidFlightTarget = nil
                return p
            }) {
                start = currentPt
                currentTarget = bent
                dx = currentTarget.x - start.x
                dy = currentTarget.y - start.y
                segmentStartStep = i - 1
            }
            let denom = max(1, steps - segmentStartStep)
            let t = Double(i - segmentStartStep) / Double(denom)
            let eased = 1.0 - pow(1.0 - t, 3.0)
            let pt = CGPoint(x: start.x + dx * eased, y: start.y + dy * eased)
            currentPt = pt
            try postMouseMove(to: pt, dragging: activeDragButton)
            onCursorMoved?(pt)
            if i < steps {
                try? await Task.sleep(nanoseconds: stepNs)
            }
        }
    }

    @MainActor
    public func click(
        button: MouseButton = .left,
        count: Int = 1,
        at point: CGPoint? = nil,
        isCancelled: @Sendable () -> Bool = { false }
    ) async throws {
        let timing = activeTimingProfile()
        if let point {
            let start = currentPointerLocation()
            let dist = hypot(point.x - start.x, point.y - start.y)
            try await move(to: point, isCancelled: isCancelled)
            // Skip hover settle when the cursor was already parked on target (e.g. from speculative prefetchCursor!)
            if dist > 4.0 && timing.hoverSettleMs > 0 {
                try? await Task.sleep(nanoseconds: UInt64(timing.hoverSettleMs * 1_000_000))
            }
        }
        if isCancelled() { throw InputExecutionError.interruptedByUser }
        let loc = point ?? currentPointerLocation()
        let destination = try ComposerDestination.behind(composerPanel, at: loc)
        if destination == nil { CGWarpMouseCursorPosition(loc) }

        let (downType, upType, cgBtn) = mouseEventTypes(for: button)
        let now = ProcessInfo.processInfo.systemUptime
        let baseClickNum = lock.withLock { () -> Int in
            let isNearLast = lastClickLocation.map { hypot($0.x - loc.x, $0.y - loc.y) < 5.0 } ?? false
            return (count == 1 && isNearLast && (now - lastClickTime) < 0.35) ? (lastClickCount + 1) : 1
        }
        let holdNs = UInt64(timing.clickHoldMs * 1_000_000)

        for clickIndex in 0..<max(1, count) {
            if isCancelled() { throw InputExecutionError.interruptedByUser }
            let clickState = Int64(count > 1 ? (clickIndex + 1) : baseClickNum)
            guard let down = CGEvent(mouseEventSource: eventSource.source, mouseType: downType, mouseCursorPosition: loc, mouseButton: cgBtn),
                  let up = CGEvent(mouseEventSource: eventSource.source, mouseType: upType, mouseCursorPosition: loc, mouseButton: cgBtn)
            else { throw InputExecutionError.eventCreationFailed }

            eventSource.stamp(down)
            eventSource.stamp(up)
            down.setIntegerValueField(.mouseEventClickState, value: clickState)
            up.setIntegerValueField(.mouseEventClickState, value: clickState)

            let mods = lock.withLock { heldModifiers }
            if !mods.isEmpty {
                down.flags = mods
                up.flags = mods
            }

            if clickIndex > 0, try ComposerDestination.behind(composerPanel, at: loc) != destination {
                throw InputExecutionError.missingWindow
            }
            // Prepare both halves before dispatch. Never retarget mouse-up, even on Stop.
            let press = try destination?.directed(down, at: loc) ?? down
            let release = try destination?.directed(up, at: loc) ?? up
            if Task.isCancelled || isCancelled() { throw InputExecutionError.interruptedByUser }
            post(press, to: destination)
            onClickRipple?(loc, button)
            if clickIndex == 0 { triggerHaptic(.alignment) }
            try? await Task.sleep(nanoseconds: holdNs)
            post(release, to: destination)
            if clickIndex + 1 < count {
                try? await Task.sleep(nanoseconds: 32_000_000)
            }
        }

        lock.withLock {
            lastClickLocation = loc
            lastClickTime = ProcessInfo.processInfo.systemUptime
            lastClickCount = count > 1 ? count : baseClickNum
        }
    }

    @MainActor
    public func holdMouse(button: MouseButton = .left, at point: CGPoint? = nil, isCancelled: @Sendable () -> Bool = { false }) async throws {
        if let point {
            try await move(to: point, isCancelled: isCancelled)
        }
        let loc = point ?? currentPointerLocation()
        let destination = try ComposerDestination.behind(composerPanel, at: loc)
        let (downType, _, cgBtn) = mouseEventTypes(for: button)
        guard let down = CGEvent(mouseEventSource: eventSource.source, mouseType: downType, mouseCursorPosition: loc, mouseButton: cgBtn) else {
            throw InputExecutionError.eventCreationFailed
        }
        eventSource.stamp(down)
        let press = try destination?.directed(down, at: loc) ?? down
        let release = try directedUp(for: button, at: loc, to: destination)
        try lock.withLock {
            if Task.isCancelled || isCancelled() { throw InputExecutionError.interruptedByUser }
            guard heldMouseButton == nil else { throw InputExecutionError.eventCreationFailed }
            heldDestination = destination
            directedRelease = release
            post(press, to: destination)
            heldMouseButton = button
        }
    }

    @MainActor
    public func drag(
        from start: CGPoint?,
        to end: CGPoint,
        button: MouseButton = .left,
        speed: Double? = nil,
        isCancelled: @Sendable () -> Bool = { false }
    ) async throws {
        if let start {
            try await move(to: start, isCancelled: isCancelled)
        }
        try await holdMouse(button: button, isCancelled: isCancelled)
        // Ensure smooth drag interpolation even in fast mode (macOS apps drop drags that teleport in 1 event)
        let dragSpeed = speed ?? (cursorSpeed == .fast ? 2600.0 : nil)
        do {
            try await move(to: end, explicitSpeed: dragSpeed, isCancelled: isCancelled)
        } catch {
            releaseAllHeldInputs()
            throw error
        }
        releaseMouseButton()
    }

    @MainActor
    public func scroll(dy: Int, dx: Int = 0, at point: CGPoint? = nil, isCancelled: @Sendable () -> Bool = { false }) async throws {
        if let point {
            try await move(to: point, isCancelled: isCancelled)
        }
        if isCancelled() { throw InputExecutionError.interruptedByUser }
        guard let ev = CGEvent(
            scrollWheelEvent2Source: eventSource.source,
            units: .pixel,
            wheelCount: 2,
            wheel1: Int32(dy),
            wheel2: Int32(dx),
            wheel3: 0
        ) else { throw InputExecutionError.eventCreationFailed }
        eventSource.stamp(ev)
        let loc = point ?? currentPointerLocation()
        let destination = try ComposerDestination.behind(composerPanel, at: loc)
        let scroll = try destination?.directed(ev, at: loc) ?? ev
        if Task.isCancelled || isCancelled() { throw InputExecutionError.interruptedByUser }
        post(scroll, to: destination)
    }

    // MARK: - Layout-Independent Unicode Typing + Paste-Teleport

    /// Snapshots the user's NSPasteboard, pastes `text` via Cmd+V (~65 ms total regardless of length!),
    /// then restores the exact original clipboard contents intact.
    @MainActor
    private func pasteTeleport(_ text: String, isCancelled: @Sendable () -> Bool) async throws {
        // Never fire Cmd+V within <30ms of a previous Cmd chord (e.g. Cmd+L) so macOS WindowServer
        // and browser address bars finish processing modifier-up and focus acquisition first!
        let sinceChord = ProcessInfo.processInfo.systemUptime - lock.withLock { lastModifierChordTime }
        if sinceChord < 0.045 {
            try? await Task.sleep(nanoseconds: UInt64((0.045 - sinceChord) * 1_000_000_000))
        }
        if isCancelled() { throw InputExecutionError.interruptedByUser }

        let pb = NSPasteboard.general
        let savedItems: [[(NSPasteboard.PasteboardType, Data)]] = (pb.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in
                guard let data = item.data(forType: type) else { return nil }
                return (type, data)
            }
        }
        pb.clearContents()
        pb.setString(text, forType: .string)
        let expectedCount = pb.changeCount
        defer {
            if pb.changeCount == expectedCount {
                pb.clearContents()
                if !savedItems.isEmpty {
                    let restored: [NSPasteboardItem] = savedItems.compactMap { pairs in
                        guard !pairs.isEmpty else { return nil }
                        let item = NSPasteboardItem()
                        for (type, data) in pairs {
                            item.setData(data, forType: type)
                        }
                        return item
                    }
                    if !restored.isEmpty {
                        pb.writeObjects(restored)
                    }
                }
            }
        }
        try await press(keys: ["cmd", "v"], isCancelled: isCancelled)
        // Brief window so the target app finishes ingesting NSPasteboard before we restore clipboard & before Return fires.
        try? await Task.sleep(nanoseconds: 45_000_000)
        lock.withLock { lastTextTypedTime = ProcessInfo.processInfo.systemUptime }
    }

    public func typeChunk(_ text: String, isCancelled: @Sendable () -> Bool = { false }) async throws {
        guard !text.isEmpty else { return }
        if isCancelled() { throw InputExecutionError.interruptedByUser }

        let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let secure = IsSecureEventInputEnabled()
        if Self.shouldUsePasteTeleport(
            text: text,
            bundleID: frontBundle,
            isSecureInput: secure,
            enabled: enablePasteTeleport,
            minChars: pasteTeleportMinChars
        ) {
            try await pasteTeleport(text, isCancelled: isCancelled)
            return
        }

        let timing = activeTimingProfile()
        let delayNs = UInt64(max(0, timing.keyEventDelayMs) * 1_000_000)

        for scalar in text.unicodeScalars {
            if isCancelled() { throw InputExecutionError.interruptedByUser }
            if scalar == "\n" {
                try await press(keys: ["return"], isCancelled: isCancelled)
                continue
            }
            if scalar == "\t" {
                try await press(keys: ["tab"], isCancelled: isCancelled)
                continue
            }
            let chStr = String(scalar)
            let utf16 = Array(chStr.utf16)
            // Resolve active layout virtualKey when unmodified (avoids repeating virtualKey=0 80x in a row,
            // which macOS WindowServer/Terminal.app coalesces and drops!) while still setting exact Unicode string
            // so German/QWERTZ/AZERTY/symbols/emoji always type the exact intended character.
            let vk = KeyCodeMap.unmodifiedLayoutKeyCode(for: scalar) ?? 0
            guard let down = CGEvent(keyboardEventSource: eventSource.source, virtualKey: vk, keyDown: true),
                  let up = CGEvent(keyboardEventSource: eventSource.source, virtualKey: vk, keyDown: false)
            else { throw InputExecutionError.eventCreationFailed }

            eventSource.stamp(down)
            eventSource.stamp(up)
            down.flags = []
            up.flags = []
            down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
            up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)

            down.post(tap: .cgSessionEventTap)
            if delayNs > 0 { try? await Task.sleep(nanoseconds: delayNs) }
            up.post(tap: .cgSessionEventTap)
            if delayNs > 0 { try? await Task.sleep(nanoseconds: delayNs) }

            lock.withLock {
                lastTextTypedTime = ProcessInfo.processInfo.systemUptime
            }
        }
    }

    // MARK: - Keyboard & Symbolic HotKeys

    public func press(keys: [String], isCancelled: @Sendable () -> Bool = { false }) async throws {
        if isCancelled() { throw InputExecutionError.interruptedByUser }
        let timing = activeTimingProfile()
        // Brief drain pause if pressing a key (e.g. Return) right after streaming text so Terminal/apps flush the last char first
        let drainSec = timing.postTextDrainMs / 1000.0
        let sinceTyped = ProcessInfo.processInfo.systemUptime - lock.withLock { lastTextTypedTime }
        if sinceTyped < drainSec {
            let waitNs = UInt64((drainSec - sinceTyped) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: waitNs)
        }
        if isCancelled() { throw InputExecutionError.interruptedByUser }

        var modFlags: CGEventFlags = []
        var modKeyCodes: [(CGKeyCode, CGEventFlags)] = []
        var primaryKey: CGKeyCode?

        for key in keys {
            let lower = key.lowercased()
            if let flag = modifierFlag(for: lower) {
                modFlags.insert(flag)
                if let mCode = KeyCodeMap.keyCode(for: lower) {
                    modKeyCodes.append((mCode, flag))
                }
            } else if let code = KeyCodeMap.keyCode(for: lower) {
                primaryKey = code
            } else {
                throw InputExecutionError.invalidKey(key)
            }
        }

        // Modifier chords (Cmd+W, Cmd+R, Cmd+Shift+W, Cmd+Space, Cmd+Opt+F) MUST be posted to `.cghidEventTap`
        // with explicit modifier key-down / key-up transitions so Safari, Mail, AppKit NSMenu, and macOS system shortcuts
        // always trigger reliably!
        let tap: CGEventTapLocation = modFlags.isEmpty ? .cgSessionEventTap : .cghidEventTap
        let modDelayNs = UInt64(timing.modifierDelayMs * 1_000_000)
        let keyHoldNs = UInt64(timing.keyHoldMs * 1_000_000)

        if let code = primaryKey {
            // 1. Press modifiers down explicitly
            var activeMods: CGEventFlags = []
            for (mCode, mFlag) in modKeyCodes {
                activeMods.insert(mFlag)
                if let mDown = CGEvent(keyboardEventSource: eventSource.source, virtualKey: mCode, keyDown: true) {
                    eventSource.stamp(mDown)
                    mDown.flags = activeMods
                    mDown.post(tap: tap)
                }
            }
            if !modKeyCodes.isEmpty {
                try? await Task.sleep(nanoseconds: modDelayNs)
            }

            // 2. Press & release primary key with full modifier flags
            guard let down = CGEvent(keyboardEventSource: eventSource.source, virtualKey: code, keyDown: true),
                  let up = CGEvent(keyboardEventSource: eventSource.source, virtualKey: code, keyDown: false)
            else { throw InputExecutionError.eventCreationFailed }
            eventSource.stamp(down)
            eventSource.stamp(up)
            down.flags = modFlags
            up.flags = modFlags
            down.post(tap: tap)
            try? await Task.sleep(nanoseconds: keyHoldNs)
            up.post(tap: tap)

            // 3. Release modifiers cleanly in reverse order
            if !modKeyCodes.isEmpty {
                try? await Task.sleep(nanoseconds: modDelayNs)
                var remainingMods = activeMods
                for (mCode, mFlag) in modKeyCodes.reversed() {
                    remainingMods.remove(mFlag)
                    if let mUp = CGEvent(keyboardEventSource: eventSource.source, virtualKey: mCode, keyDown: false) {
                        eventSource.stamp(mUp)
                        mUp.flags = remainingMods
                        mUp.post(tap: tap)
                    }
                }
                lock.withLock { lastModifierChordTime = ProcessInfo.processInfo.systemUptime }
            }
        } else if !modFlags.isEmpty, let firstMod = keys.first, let modCode = KeyCodeMap.keyCode(for: firstMod.lowercased()) {
            guard let down = CGEvent(keyboardEventSource: eventSource.source, virtualKey: modCode, keyDown: true),
                  let up = CGEvent(keyboardEventSource: eventSource.source, virtualKey: modCode, keyDown: false)
            else { throw InputExecutionError.eventCreationFailed }
            eventSource.stamp(down)
            eventSource.stamp(up)
            down.flags = modFlags
            down.post(tap: tap)
            try? await Task.sleep(nanoseconds: keyHoldNs)
            up.flags = []
            up.post(tap: tap)
        }
    }

    public func holdKey(_ key: String, owner: pid_t? = nil, isCancelled: () -> Bool = { false }) throws {
        let lower = key.lowercased()
        guard let code = KeyCodeMap.keyCode(for: lower),
              let down = CGEvent(keyboardEventSource: eventSource.source, virtualKey: code, keyDown: true)
        else { throw InputExecutionError.invalidKey(key) }
        eventSource.stamp(down)
        try lock.withLock {
            if Task.isCancelled || isCancelled() { throw InputExecutionError.interruptedByUser }
            guard heldKeys.insert(code).inserted else { return }
            if let flag = modifierFlag(for: lower) { heldModifiers.insert(flag) }
            if let owner {
                keyOwners[code] = owner
                down.flags = []
                down.postToPid(owner)
            } else { down.post(tap: .cghidEventTap) }
        }
    }

    public func releaseKey(_ key: String) throws {
        guard let code = KeyCodeMap.keyCode(for: key),
              let up = CGEvent(keyboardEventSource: eventSource.source, virtualKey: code, keyDown: false)
        else { throw InputExecutionError.invalidKey(key) }
        eventSource.stamp(up)
        lock.withLock {
            guard heldKeys.remove(code) != nil else { return }
            if let flag = modifierFlag(for: key) { heldModifiers.remove(flag) }
            if let owner = keyOwners.removeValue(forKey: code) {
                up.flags = []
                up.postToPid(owner)
            } else { up.post(tap: .cghidEventTap) }
        }
    }

    public func performSymbolicHotKey(_ hotkey: SymbolicHotKey, isCancelled: @Sendable () -> Bool = { false }) async throws {
        let keys: [String]
        switch hotkey {
        case .spotlight: keys = ["cmd", "space"]
        case .spotlightWindow: keys = ["cmd", "opt", "space"]
        case .missionControl: keys = ["ctrl", "up"]
        case .applicationWindows: keys = ["ctrl", "down"]
        case .showDesktop: keys = ["f11"]
        case .spaceLeft: keys = ["ctrl", "left"]
        case .spaceRight: keys = ["ctrl", "right"]
        case .focusMenuBar: keys = ["ctrl", "f2"]
        case .focusDock: keys = ["ctrl", "f3"]
        case .focusNextWindow: keys = ["cmd", "`"]
        case .focusToolbar: keys = ["ctrl", "f5"]
        case .focusStatusItems: keys = ["ctrl", "f8"]
        case .toggleDockAutohide: keys = ["cmd", "opt", "d"]
        case .screenshot: keys = ["cmd", "shift", "3"]
        case .screenshotToClipboard: keys = ["cmd", "ctrl", "shift", "3"]
        case .screenshotRegion: keys = ["cmd", "shift", "4"]
        case .screenshotRegionToClipboard: keys = ["cmd", "ctrl", "shift", "4"]
        case .characterViewer: keys = ["cmd", "ctrl", "space"]
        case .lookUpWord: keys = ["cmd", "ctrl", "d"]
        case .previousInputSource: keys = ["ctrl", "space"]
        case .nextInputSource: keys = ["ctrl", "opt", "space"]
        case .help: keys = ["cmd", "shift", "/"]
        }
        try await press(keys: keys, isCancelled: isCancelled)
    }

    /// Immediately releases all synthetic held mouse buttons and keyboard keys (called on human interruption or stop).
    public func releaseAllHeldInputs() {
        releaseMouseButton()
        lock.lock()
        let keysToRelease = heldKeys
        let owners = keyOwners
        keyOwners.removeAll()
        heldKeys.removeAll()
        heldModifiers = []
        lock.unlock()

        for code in keysToRelease {
            if let up = CGEvent(keyboardEventSource: eventSource.source, virtualKey: code, keyDown: false) {
                eventSource.stamp(up)
                if let owner = owners[code] {
                    up.flags = []
                    up.postToPid(owner)
                } else { up.post(tap: .cghidEventTap) }
            }
        }
    }

    private func post(_ event: CGEvent, to destination: ComposerDestination?) {
        if let destination { event.postToPid(destination.pid) }
        else { event.post(tap: .cghidEventTap) }
    }

    @MainActor
    private func directedUp(for button: MouseButton, at point: CGPoint, to destination: ComposerDestination?) throws -> CGEvent? {
        guard let destination else { return nil }
        let (_, type, cgButton) = mouseEventTypes(for: button)
        guard let up = CGEvent(mouseEventSource: eventSource.source, mouseType: type, mouseCursorPosition: point, mouseButton: cgButton)
        else { throw InputExecutionError.eventCreationFailed }
        eventSource.stamp(up)
        return try destination.directed(up, at: point)
    }

    private func releaseMouseButton() {
        lock.lock()
        let btn = heldMouseButton
        let destination = heldDestination
        let release = directedRelease
        heldDestination = nil
        directedRelease = nil
        heldMouseButton = nil
        lock.unlock()

        guard let btn else { return }
        if let release { post(release, to: destination); return }
        let loc = currentPointerLocation()
        let (_, upType, cgBtn) = mouseEventTypes(for: btn)
        if let up = CGEvent(mouseEventSource: eventSource.source, mouseType: upType, mouseCursorPosition: loc, mouseButton: cgBtn) {
            eventSource.stamp(up)
            up.post(tap: .cghidEventTap)
        }
    }

    @MainActor
    private func postMouseMove(to point: CGPoint, dragging: MouseButton?) throws {
        let evType: CGEventType
        let cgBtn: CGMouseButton
        if let dragging {
            switch dragging {
            case .left: evType = .leftMouseDragged; cgBtn = .left
            case .right: evType = .rightMouseDragged; cgBtn = .right
            case .middle: evType = .otherMouseDragged; cgBtn = .center
            }
        } else {
            evType = .mouseMoved
            cgBtn = .left
        }
        guard let ev = CGEvent(mouseEventSource: eventSource.source, mouseType: evType, mouseCursorPosition: point, mouseButton: cgBtn) else {
            throw InputExecutionError.eventCreationFailed
        }
        eventSource.stamp(ev)
        if let dragging {
            try lock.withLock {
                guard heldMouseButton == dragging else { throw InputExecutionError.interruptedByUser }
                if let destination = heldDestination {
                    let move = try destination.directed(ev, at: point)
                    directedRelease = try directedUp(for: dragging, at: point, to: destination)
                    post(move, to: destination)
                } else { ev.post(tap: .cghidEventTap) }
            }
        } else { ev.post(tap: .cghidEventTap) }
    }

    private func mouseEventTypes(for button: MouseButton) -> (CGEventType, CGEventType, CGMouseButton) {
        switch button {
        case .left: return (.leftMouseDown, .leftMouseUp, .left)
        case .right: return (.rightMouseDown, .rightMouseUp, .right)
        case .middle: return (.otherMouseDown, .otherMouseUp, .center)
        }
    }

    private func modifierFlag(for name: String) -> CGEventFlags? {
        switch name {
        case "cmd", "command", "meta", "super": return .maskCommand
        case "ctrl", "control": return .maskControl
        case "opt", "option", "alt": return .maskAlternate
        case "shift": return .maskShift
        case "fn", "function": return .maskSecondaryFn
        default: return nil
        }
    }
}

// MARK: - macOS Virtual KeyCode Mapping (Layout-Aware via TIS + UCKeyTranslate)

public enum KeyCodeMap {
    private final class LayoutCache: @unchecked Sendable {
        static let shared = LayoutCache()
        private let lock = NSLock()
        private var table: [UInt32: CGKeyCode]?

        func lookup(_ scalar: UnicodeScalar) -> CGKeyCode? {
            let cached: [UInt32: CGKeyCode]? = lock.withLock { table }
            if let cached {
                return cached[scalar.value]
            }
            let built: [UInt32: CGKeyCode]
            if Thread.isMainThread {
                built = Self.buildTableOnMainThread()
            } else {
                built = DispatchQueue.main.sync { Self.buildTableOnMainThread() }
            }
            lock.withLock {
                if table == nil { table = built }
            }
            return built[scalar.value]
        }

        private static func buildTableOnMainThread() -> [UInt32: CGKeyCode] {
            var map: [UInt32: CGKeyCode] = [32: 49] // space
            guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
                  let rawPtr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
            else {
                return map
            }
            let data = Unmanaged<CFData>.fromOpaque(rawPtr).takeUnretainedValue() as Data
            data.withUnsafeBytes { rawBuf in
                guard let layoutPtr = rawBuf.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return }
                let kbdType = UInt32(LMGetKbdType())
                for code in 0..<128 {
                    var deadKeyState: UInt32 = 0
                    var chars = [UniChar](repeating: 0, count: 4)
                    var length = 0
                    let status = UCKeyTranslate(
                        layoutPtr,
                        UInt16(code),
                        UInt16(kUCKeyActionDown),
                        0,
                        kbdType,
                        OptionBits(kUCKeyTranslateNoDeadKeysBit),
                        &deadKeyState,
                        chars.count,
                        &length,
                        &chars
                    )
                    if status == noErr, length == 1, let s = UnicodeScalar(chars[0]), s.value < 128 {
                        if map[s.value] == nil {
                            map[s.value] = CGKeyCode(code)
                        }
                    }
                }
            }
            return map
        }
    }

    /// O(1) cached active keyboard layout virtual keyCode lookup (safe on any thread; supports German QWERTZ, US QWERTY, AZERTY, etc.).
    public static func unmodifiedLayoutKeyCode(for scalar: UnicodeScalar) -> CGKeyCode? {
        guard scalar.value < 128 else { return nil }
        return LayoutCache.shared.lookup(scalar)
    }

    public static func keyCode(for name: String) -> CGKeyCode? {
        let lower = name.lowercased()
        // For single-character keys (like "z", "y", "-", "/"), resolve via active macOS keyboard layout first
        // so Cmd+Z / Cmd+Y / Cmd+- work accurately on German QWERTZ and all international keyboards!
        if lower.unicodeScalars.count == 1, let scalar = lower.unicodeScalars.first,
           let layoutCode = unmodifiedLayoutKeyCode(for: scalar)
        {
            return layoutCode
        }
        switch lower {
        case "a": return 0
        case "s": return 1
        case "d": return 2
        case "f": return 3
        case "h": return 4
        case "g": return 5
        case "z": return 6
        case "x": return 7
        case "c": return 8
        case "v": return 9
        case "b": return 11
        case "q": return 12
        case "w": return 13
        case "e": return 14
        case "r": return 15
        case "y": return 16
        case "t": return 17
        case "1": return 18
        case "2": return 19
        case "3": return 20
        case "4": return 21
        case "6": return 22
        case "5": return 23
        case "=", "equal", "plus": return 24
        case "9": return 25
        case "7": return 26
        case "-", "minus": return 27
        case "8": return 28
        case "0": return 29
        case "]": return 30
        case "o": return 31
        case "u": return 32
        case "[": return 33
        case "i": return 34
        case "p": return 35
        case "return", "enter": return 36
        case "l": return 37
        case "j": return 38
        case "'", "quote": return 39
        case "k": return 40
        case ";", "semicolon": return 41
        case "\\", "backslash": return 42
        case ",", "comma": return 43
        case "/", "slash": return 44
        case "n": return 45
        case "m": return 46
        case ".", "period": return 47
        case "tab": return 48
        case "space": return 49
        case "`", "grave", "backtick": return 50
        case "delete", "backspace": return 51
        case "escape", "esc": return 53
        case "cmd", "command": return 55
        case "shift": return 56
        case "capslock": return 57
        case "opt", "option", "alt": return 58
        case "ctrl", "control": return 59
        case "fn": return 63
        case "f1": return 122
        case "f2": return 120
        case "f3": return 99
        case "f4": return 118
        case "f5": return 96
        case "f6": return 97
        case "f7": return 98
        case "f8": return 100
        case "f9": return 101
        case "f10": return 109
        case "f11": return 103
        case "f12": return 111
        case "home": return 115
        case "pageup", "page_up": return 116
        case "forwarddelete", "forward_delete": return 117
        case "end": return 119
        case "pagedown", "page_down": return 121
        case "left": return 123
        case "right": return 124
        case "down": return 125
        case "up": return 126
        default: return nil
        }
    }
}

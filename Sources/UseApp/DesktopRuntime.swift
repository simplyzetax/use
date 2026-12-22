import AccessibilityCore
import ActionDSL
import AppKit
import CaptureCore
import CerebrasEngine
import OverlayUI
import InputCore

@MainActor
final class DesktopRuntime {
    private struct Pin: Sendable {
        let node: UIElementNode
        let pid: pid_t
        let text: String
    }
    private var pins: [String: Pin] = [:]
    private var tracking: Task<Void, Never>?
    private let graph: AXSnapshotter
    private let overlay: ScreenOverlayController
    let axObserver = AXLiveObserver()
    var baseline: ScreenCaptureManager.Baseline?
    var detail: String?
    var failure: String?
    var verifiedSelector: String?
    var expectedControl: UIElementNode?
    var fsmCompletionSummary: String?
    var fsmStopReason: String?
    var clefClient: ClefDecisionClient?
    var clefApiKey: String = ""
    var clefEnabled: Bool = false

    init(graph: AXSnapshotter, overlay: ScreenOverlayController) {
        self.graph = graph
        self.overlay = overlay
    }

    func resolve(_ query: String) -> UIElementNode? {
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() else { return nil }
        if query.hasPrefix("#"), let id = Int(query.dropFirst()) {
            return graph.liveNode(id, pid: app.processIdentifier)
        }
        let nodes = graph.captureSnapshot(for: app).root?.matches(query) ?? []
        return nodes.count == 1 ? nodes.first : nil
    }

    static func installedApp(_ name: String) -> URL? {
        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: name) { return app }
        guard !name.contains("/"), name != ".", name != ".." else { return nil }
        let folders = ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                       NSHomeDirectory() + "/Applications"].map { URL(fileURLWithPath: $0) }
        let file = name.lowercased().hasSuffix(".app") ? name : name + ".app"
        for folder in folders {
            let path = folder.appendingPathComponent(file)
            if FileManager.default.fileExists(atPath: path.path) { return path }
        }
        let apps = folders.flatMap { (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? [] }
        return AppDestination.resolve(name, installed: apps)
    }

    /// The normal snapshot redacts paths. Read raw AX only for this check and
    /// retain neither page content nor the observed URL in the trace.
    func verifyNavigation(_ target: NavigationTarget, browser: URL? = nil,
                          stale: @escaping @Sendable () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        let graph = self.graph
        repeat {
            if stale() { throw InputExecutionError.interruptedByUser }
            if let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid(),
               browser == nil || app.bundleURL?.standardizedFileURL == browser?.standardizedFileURL {
                let matches = await graph.hasDestination(target, in: app)
                if stale() { throw InputExecutionError.interruptedByUser }
                if matches {
                    detail = "Verified active document URL"
                    return true
                }
            }
            try await Task.sleep(for: .milliseconds(130))
        } while ContinuousClock.now < deadline
        failure = "Could not verify the requested URL in the active document. Navigation paused."
        detail = failure
        return false
    }

    func run(_ command: LocalCommand, capture: ScreenCaptureManager,
             stale: @escaping @Sendable () -> Bool) async throws {
        func fail(_ message: String) { failure = message; detail = message }
        switch command {
        case let .waitFor(kind, target):
            if kind == .semantic {
                await runSemanticAwait(condition: target, capture: capture, stale: stale, fail: fail)
                return
            }
            if kind == .changed || kind == .settled {
                let budget = kind == .settled ? 700 : 2000
                let success = try await capture.waitForUISettle(since: baseline ?? capture.baseline(),
                    maxWaitMs: budget, firstChange: kind == .changed)
                if success {
                    detail = "Verified visual \(kind.rawValue)"
                } else if kind == .settled {
                    // Screen was already stable (no animation/change to wait for) — do not fail the turn!
                    detail = "Screen already stable"
                } else {
                    fail("No verified visual changed. Observe again.")
                }
                return
            }
            let appURL = kind == .app ? Self.installedApp(target) : nil
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            repeat {
                try Task.checkCancellation()
                if stale() { throw InputExecutionError.interruptedByUser }
                if let app = NSWorkspace.shared.frontmostApplication {
                    let matched: Bool
                    if kind == .app {
                        if let appURL {
                            matched = app.bundleURL?.standardizedFileURL == appURL.standardizedFileURL
                        } else {
                            matched = app.localizedName?.caseInsensitiveCompare(target) == .orderedSame || app.bundleIdentifier == target
                        }
                    } else if target.hasPrefix("#"), kind != .window {
                        matched = resolve(target).map { kind != .focused || $0.isFocused } ?? false
                    } else {
                        let graph = self.graph
                        let snap = await Task.detached(priority: .userInitiated) { graph.captureSnapshot(for: app) }.value
                        if kind == .window { matched = snap.windowTitle?.localizedCaseInsensitiveContains(target) == true }
                        else {
                            let nodes = snap.root?.matches(target) ?? []
                            matched = kind == .focused ? nodes.contains(where: \.isFocused) : !nodes.isEmpty
                        }
                    }
                    if matched, app.isActive {
                        if kind == .app {
                            // Give WindowServer / Space switch a moment to visually paint the activated app
                            // before the next turn captures its screenshot.
                            _ = try? await capture.waitForUISettle(since: baseline ?? capture.baseline(), maxWaitMs: 380, firstChange: true)
                        }
                        guard app.isActive, !stale() else { throw InputExecutionError.interruptedByUser }
                        detail = "Verified \(command.description)"
                        return
                    }
                }
                if let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier, frontPID != getpid() {
                    axObserver.attach(to: frontPID)
                    let rev = axObserver.currentRevision()
                    _ = await axObserver.waitForEvent(after: rev, timeoutMs: 55)
                } else {
                    try await Task.sleep(for: .milliseconds(55))
                }
            } while ContinuousClock.now < deadline
            fail("Timed out: \(command.description). Re-inspect.")
        case let .menuPath(segments):
            guard let app = NSWorkspace.shared.frontmostApplication, app.isActive, !stale() else {
                fail("No active app for menu \(segments.joined(separator: " > ")).")
                return
            }
            if graph.performMenuPath(segments, pid: app.processIdentifier) {
                detail = "Menu teleported: \(segments.joined(separator: " > "))"
            } else {
                fail("Menu path unavailable: \(segments.joined(separator: " > ")).")
            }
        case let .setValue(target, value):
            guard let app = NSWorkspace.shared.frontmostApplication, let node = expectedControl ?? resolve(target), app.isActive else {
                fail("Missing, ambiguous or stale target \(target). Re-inspect.")
                return
            }
            guard !stale(), graph.setLiveValue(node.id, pid: app.processIdentifier, value: value, expected: node) else {
                fail("AX set_value rejected for \(target). Focus and type instead.")
                return
            }
            verifiedSelector = node.label
            detail = "Set value directly in ~1ms"
        case let .whenAppears(condition, actionSpec):
            try await runMicroFSMStep(condition: condition, actionSpec: actionSpec, capture: capture, stale: stale, fail: fail)
        case let .press(target), let .focus(target), let .pin(target, _):
            guard let app = NSWorkspace.shared.frontmostApplication, let node = expectedControl ?? resolve(target), app.isActive else {
                fail("Missing, ambiguous or stale target \(target). Re-inspect.")
                return
            }
            if case let .pin(_, text) = command {
                guard attach(node, pid: app.processIdentifier, text: text) else { fail("Pin unavailable"); return }
                detail = "Attached to #\(node.id)"
                return
            }
            let focus = command == .focus(target)
            guard !stale(), graph.liveNode(node.id, pid: app.processIdentifier, focus: focus, expected: node) != nil
            else { fail("AX rejected \(command.description). Obtain fresh observation."); return }
            verifiedSelector = node.label
            detail = focus ? "Verified focus" : "AX press accepted; effect not yet verified"
        case .invalidTiming: fail(command.description)
        default: fail("Invalid control flow. Re-plan.")
        }
    }

    /// Reactive Micro-FSM executor: waits via event-driven `AXObserver` (zero polling!) for `condition`
    /// to appear uniquely in the frontmost app, then executes a safe guarded local transition in <3 ms
    /// with ZERO cloud round-trips! Aborts cleanly if Secure Input activates or an unexpected screen appears.
    private func runMicroFSMStep(
        condition: String,
        actionSpec: String,
        capture: ScreenCaptureManager,
        stale: @escaping @Sendable () -> Bool,
        fail: (String) -> Void
    ) async throws {
        guard let parsed = StreamingCommandParser().parseCompletedLine(actionSpec) else {
            fail("Micro-FSM invalid action: \(actionSpec)")
            return
        }
        // Only permit deterministic, semantically verified local transitions inside a Micro-FSM!
        let permitted: Bool
        switch parsed {
        case .local(.press), .local(.focus), .local(.setValue), .local(.menuPath), .stop, .done:
            permitted = true
        default:
            permitted = false
        }
        guard permitted else {
            fail("Micro-FSM only supports activate/focus/set_value/menu/stop/done.")
            return
        }

        let deadline = ContinuousClock.now.advanced(by: .milliseconds(2800))
        repeat {
            try Task.checkCancellation()
            if stale() { throw InputExecutionError.interruptedByUser }
            if AXSnapshotter.isSecureInputActive() {
                fail("Secure Input active during Micro-FSM. Handing back.")
                return
            }
            if let app = NSWorkspace.shared.frontmostApplication, app.isActive, app.processIdentifier != getpid() {
                axObserver.attach(to: app.processIdentifier)
                let rev = axObserver.currentRevision()
                let graph = self.graph
                let snap = await Task.detached(priority: .userInitiated) {
                    graph.captureSnapshot(for: app)
                }.value
                if stale() { throw InputExecutionError.interruptedByUser }
                if snap.isSecureInputActive {
                    fail("Secure Input active during Micro-FSM. Handing back.")
                    return
                }
                let titleMatched = snap.windowTitle?.localizedCaseInsensitiveContains(condition) == true
                let controlMatches = snap.root?.matches(condition) ?? []
                if titleMatched || controlMatches.count == 1 {
                    switch parsed {
                    case let .local(localCmd):
                        if case .press(let target) = localCmd, target.caseInsensitiveCompare(condition) == .orderedSame, controlMatches.count == 1 {
                            expectedControl = controlMatches[0]
                        } else if case .focus(let target) = localCmd, target.caseInsensitiveCompare(condition) == .orderedSame, controlMatches.count == 1 {
                            expectedControl = controlMatches[0]
                        } else if case .setValue(let target, _) = localCmd, target.caseInsensitiveCompare(condition) == .orderedSame, controlMatches.count == 1 {
                            expectedControl = controlMatches[0]
                        }
                        defer { expectedControl = nil }
                        try await run(localCmd, capture: capture, stale: stale)
                        if failure == nil {
                            detail = "Micro-FSM fired \(localCmd.description) on \"\(condition)\""
                        }
                        return
                    case let .done(summary):
                        fsmCompletionSummary = summary
                        detail = "Micro-FSM completed on \"\(condition)\""
                        return
                    case let .stop(reason):
                        fsmStopReason = reason ?? "Stopped on \"\(condition)\""
                        detail = fsmStopReason
                        return
                    default:
                        return
                    }
                }
                _ = await axObserver.waitForEvent(after: rev, timeoutMs: 65)
            } else {
                try await Task.sleep(for: .milliseconds(55))
            }
        } while ContinuousClock.now < deadline
        fail("Micro-FSM guard \"\(condition)\" did not appear. Observe fresh screen.")
    }

    private func runSemanticAwait(
        condition: String,
        capture: ScreenCaptureManager,
        stale: @escaping @Sendable () -> Bool,
        fail: (String) -> Void
    ) async {
        let key = clefApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clefEnabled, let clef = clefClient, !key.isEmpty else {
            let changed = (try? await capture.waitForUISettle(since: baseline ?? capture.baseline(), maxWaitMs: 2200, firstChange: true)) ?? false
            detail = changed
                ? "Visual change settled (Clef 2 disabled — verify \"\(condition)\" in next frame)"
                : "No visual change detected (Clef 2 disabled — inspect screen)"
            return
        }

        let deadline = ContinuousClock.now.advanced(by: .seconds(24))
        var checks = 0
        let maxChecks = 6
        var lastProb = 0.0

        while ContinuousClock.now < deadline && checks < maxChecks {
            if Task.isCancelled { return }
            if stale() {
                fail("Interrupted by user while waiting for \"\(condition)\".")
                return
            }
            checks += 1
            do {
                let frame = try await capture.captureFrame()
                let front = NSWorkspace.shared.frontmostApplication
                let appName = (front?.processIdentifier != getpid() ? front?.localizedName : nil) ?? "Desktop"
                let outcome = try await clef.evaluateSemanticAwait(
                    condition: condition,
                    jpegData: frame.jpegData,
                    appName: appName,
                    windowTitle: nil,
                    apiKey: key
                )
                lastProb = outcome.probability
                if outcome.conditionMet {
                    detail = "Clef 2 verified \"\(condition)\" (\(Int(outcome.probability * 100))%, \(Int(outcome.latencyMs))ms)"
                    return
                }
                if outcome.blocker == .loginOrCaptcha && outcome.blockerConfidence >= 0.80 {
                    fail("Clef 2 reflex: login/2FA/CAPTCHA detected (\(Int(outcome.blockerConfidence * 100))%) while waiting for \"\(condition)\". Ask the user.")
                    return
                }
                if outcome.blocker == .errorDialog && outcome.blockerConfidence >= 0.80 {
                    fail("Clef 2 reflex: error dialog visible (\(Int(outcome.blockerConfidence * 100))%) while waiting for \"\(condition)\". Inspect screen.")
                    return
                }
            } catch {
                // Network hiccup: fall back gracefully so the main model can inspect next turn
                detail = "Clef 2 check unavailable (\(error.localizedDescription)); inspect screen."
                return
            }

            if checks < maxChecks && ContinuousClock.now < deadline {
                // Gate next Clef 2 call behind local pixel change (or gentle 2.6s heartbeat for subtle progress text)
                let _ = try? await capture.waitForUISettle(since: capture.baseline(), maxWaitMs: 2600, firstChange: true)
            }
        }
        fail("Still waiting for \"\(condition)\" (last confidence \(Int(lastProb * 100))%). Re-inspect.")
    }

    func attach(_ node: UIElementNode, pid: pid_t, text: String) -> Bool {
        let key = "live-\(node.id)"
        guard node.frame != nil, pins[key] != nil || pins.count < 48 else { return false }
        pins[key] = Pin(node: node, pid: pid, text: text)
        overlay.showOverlay()
        render(key, node: node)
        track()
        return true
    }

    private func render(_ id: String, node: UIElementNode) {
        guard let pin = pins[id], let rect = node.frame, let transform = overlay.model.activeTransform else { return }
        let bounds = transform.primaryRegion.desktopBounds
        let x = rect.maxX + 155 < bounds.maxX ? rect.maxX + 85 : max(bounds.minX + 80, rect.minX - 85)
        let point = transform.toPicturePoint(desktopPoint: CGPoint(x: x, y: rect.midY))
        guard let point else { overlay.model.hiddenPins.insert(id); return }
        if overlay.model.hiddenPins.contains(id) { overlay.model.hiddenPins.remove(id) }
        let text = pin.text.replacingOccurrences(of: "{value}", with: String((node.value ?? node.label).prefix(80)))
        let spec = DrawingSpec(id: id, kind: .card, points: [point], width: 140, text: text)
        if overlay.model.drawings.first(where: { $0.id == id }) != spec {
            overlay.model.addDrawing(spec, transform: nil)
        }
    }

    private func track() {
        guard tracking == nil else { return }
        tracking = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self else { return }
                let model = overlay.model
                let visible = Set(model.drawings.map(\.id))
                pins = pins.filter { visible.contains($0.key) }
                if pins.isEmpty { model.hiddenPins.removeAll(); tracking = nil; return }
                let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
                let graph = self.graph
                let current = pins
                let live = await Task.detached(priority: .utility) {
                    current.compactMapValues { pin in
                        pin.pid == front ? graph.liveNode(pin.node.id, pid: pin.pid) : nil
                    }
                }.value
                for (id, pin) in current where model.drawings.contains(where: { $0.id == id }) {
                    if let node = live[id], node.role == pin.node.role, node.title == pin.node.title,
                       pin.text.contains("{value}") || node.label == pin.node.label {
                        render(id, node: node)
                    } else if !model.hiddenPins.contains(id) { model.hiddenPins.insert(id) }
                }
            }
        }
    }
}

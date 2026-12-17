import AccessibilityCore
import ActionDSL
import AppKit
import CaptureCore
import InputCore

/// Keep observation off the keyboard clock. Bind each trial to its original
/// window and user-input revision, including while a slow AX call is pending.
@MainActor
final class PracticeRuntime {
    private var history = PracticeHistory()
    private var control = ContinuousControl()
    private var readings = ControlReadouts()
    private var rememberedHints: [String] = []
    private var observedWindow: (pid_t, Int, String?)?

    func observe(_ snap: AccessibilitySnapshot, app: NSRunningApplication?, capture: ScreenCaptureManager) async -> String {
        guard let app, app.isActive, Self.safe(snap), let root = snap.root,
              let bounds = root.frame, !bounds.isEmpty else { return "" }
        if observedWindow?.0 != app.processIdentifier || observedWindow?.1 != root.id || observedWindow?.2 != snap.windowTitle {
            readings = ControlReadouts()
            control = ContinuousControl()
            history = PracticeHistory()
            rememberedHints = []
            observedWindow = (app.processIdentifier, root.id, snap.windowTitle)
        }
        let labels = root.visibleText(in: bounds)
        let buttonLabels = Set(root.visibleText(in: bounds, buttonsOnly: true).map { $0.lowercased() })
        let vision = await Task.detached(priority: .userInitiated) { capture.visibleLabels(in: bounds) }.value
        guard app.isActive, !Task.isCancelled else { return "" }
        let all = labels + vision
        var parts: [String] = []
        let numeric = readings.observe(all)
        if !numeric.isEmpty { parts.append(numeric) }

        // Surface concise non-button window text (instructions, HUD cues, coaching tips)
        // and retain multi-word instruction/hint lines so they survive screenshot pruning.
        var seen = Set<String>()
        var visibleLines: [String] = []
        var visibleChars = 0
        for raw in all {
            let clean = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard clean.count >= 2, clean.count <= 180 else { continue }
            let key = clean.lowercased()
            guard !buttonLabels.contains(key), seen.insert(key).inserted else { continue }
            if visibleChars + clean.count + 3 <= 360 {
                visibleLines.append(clean)
                visibleChars += clean.count + 3
            }
            let words = clean.split(separator: " ").count
            if words >= 4, clean.count >= 20, clean.contains(where: \.isLetter),
               !rememberedHints.contains(where: { $0.lowercased() == key })
            {
                rememberedHints.append(clean)
                if rememberedHints.count > 6 { rememberedHints.removeFirst() }
            }
        }
        if !visibleLines.isEmpty {
            parts.append("Visible window text: " + visibleLines.joined(separator: " | "))
        }
        let priorHints = rememberedHints.filter { hint in !visibleLines.contains { $0.caseInsensitiveCompare(hint) == .orderedSame } }
        if !priorHints.isEmpty {
            parts.append("Earlier screen hints: " + priorHints.joined(separator: " | "))
        }
        return parts.joined(separator: "\n")
    }

    func probe(_ key: String, pid: pid_t?, title: String?) -> PracticePlan? {
        let sameWindow = pid == owner && self.title == title
        return (sameWindow ? control : ContinuousControl()).probe(key)
    }
    private var owner: pid_t?
    private var title: String?
    private var trials = 0
    private var remainingMs = 10 * Rhythm.maxDurationMs
    private(set) var rejection: String?
    private(set) var lastExecutedPlan: PracticePlan?

    func summary(for pid: pid_t?, title: String?) -> String {
        guard pid == owner, self.title == title else { return "" }
        return [history.summary, control.advice].filter { !$0.isEmpty }.joined(separator:"\n")
    }

    private static func safe(_ snap: AccessibilitySnapshot) -> Bool {
        guard !snap.isSecureInputActive, let root = snap.root, root.role == "AXWindow",
              root.subrole != "AXDialog", !root.children.contains(where: { $0.role == "AXSheet" }) else { return false }
        let role = snap.focusedElementSummary?.split(separator: " ").first.map(String.init)
        return !["AXTextField","AXTextArea","AXSearchField","AXComboBox"].contains(role ?? "")
    }

    func run(_ proposed: PracticePlan, adapt: Bool, app: NSRunningApplication, requests: [String],
             capture: ScreenCaptureManager, executor: DesktopExecutor, expected: AccessibilitySnapshot, graph: AXSnapshotter,
             stale: @escaping @Sendable () -> Bool, status: @escaping (String) -> Void) async throws -> String? {
        rejection = "Timed input requires an explicit request to play or practice."
        guard PracticePlan.permitted(in: requests) else { return nil }
        rejection = "The active window changed, is a dialog or has text focus. Recheck the screen before continuing."
        let first = await Task.detached { graph.captureSnapshot(for: app, raw: true) }.value
        guard !stale(), app.isActive, Self.safe(first), let window = first.root,
              window.id == expected.root?.id, first.windowTitle == expected.windowTitle,
              first.bundleID == expected.bundleID, first.root?.webOrigin == expected.root?.webOrigin,
              let bounds = window.frame, bounds == expected.root?.frame,
              !bounds.isEmpty else { return nil }
        if owner != app.processIdentifier || first.windowTitle != title {
            owner = app.processIdentifier
            title = first.windowTitle
            history = PracticeHistory()
            control = ContinuousControl()
        }
        let plan = adapt ? history.next(for: proposed) : proposed
        let gameplay = ContinuousControl.enabled(in: requests)
        if gameplay && !control.permits(plan) {
            rejection = control.advice
            return nil
        }
        rejection = "Trial time budget exhausted. Report progress and stop."
        guard (gameplay || trials < 10), remainingMs >= 500 else { return nil }
        rejection = "Stop cue already visible. Inspect the result."
        let start = plan.evaluate(window.visibleText(in: bounds))
        guard !start.stop else { return nil }
        rejection = nil
        lastExecutedPlan = plan
        trials += 1
        let trial = trials
        let trialStarted = ContinuousClock.now
        let budgetForTrial = remainingMs
        defer {
            let elapsed = trialStarted.duration(to: .now)
            let elapsedMs = max(500, Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000))
            remainingMs = max(0, remainingMs - elapsedMs)
        }
        var peak: Double?
        let origin = window.webOrigin
        let initialButtons = Set(window.visibleText(in: bounds, buttonsOnly: true))
        var sceneChanges = 0
        var stopReason: String?
        var unsafe = false
        var lastCheck = ContinuousClock.now
        var samples = 0
        executor.releaseAllHeldInputs()
        defer { executor.releaseAllHeldInputs() }
        status("Trial \(trial) · \(plan.rhythm.cycles) cycles")
        var feedback = MotionFeedback()
        let motion = Task { @MainActor in
            while !Task.isCancelled {
                let pixels = await Task.detached(priority: .userInitiated) { capture.motionGrid(in: bounds) }.value
                guard !Task.isCancelled, let pixels else { return }
                feedback.observe(pixels)
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
        defer { motion.cancel() }
        let observation = Task { @MainActor in
            while !Task.isCancelled {
                let snap = await Task.detached(priority: .userInitiated) { graph.captureSnapshot(for: app, raw: true) }.value
                guard !Task.isCancelled else { return }
                guard Self.safe(snap), snap.windowTitle == first.windowTitle, snap.root?.id == window.id,
                      snap.root?.frame == bounds, snap.root?.webOrigin == origin else { unsafe = true; return }
                lastCheck = .now
                let buttons = Set(snap.root?.visibleText(in: bounds, buttonsOnly: true) ?? [])
                sceneChanges = PracticePlan.changedScene(from: initialButtons, to: buttons) ? sceneChanges + 1 : 0
                let labels = snap.root?.visibleText(in: bounds) ?? []
                var reading = plan.evaluate(labels)
                if (plan.score != nil && reading.value == nil) || (plan.until != nil && samples % 3 == 2 && !reading.stop) {
                    let text = await Task.detached(priority: .utility) { capture.visibleLabels(in: bounds) }.value
                    guard !Task.isCancelled else { return }
                    let ocr = plan.evaluate(text)
                    reading = (reading.stop || ocr.stop, reading.value ?? ocr.value)
                }
                samples += 1
                if let value = reading.value {
                    peak = max(peak ?? value, value)
                    status("Trial \(trial) · \(value) \(plan.score ?? "")")
                }
                if reading.stop { stopReason = "saw \(plan.until ?? "stop cue")"; return }
                if sceneChanges >= 2 { stopReason = "controls replaced"; return }
                try? await Task.sleep(for: .milliseconds(210))
            }
        }
        defer { observation.cancel() }
        try await plan.rhythm.play(shouldStop: {
            guard !unsafe, lastCheck.duration(to: .now) < .seconds(2), !stale(), app.isActive,
                  !AXSnapshotter.isSecureInputActive() else { throw InputExecutionError.interruptedByUser }
            if trialStarted.duration(to: .now) >= .milliseconds(budgetForTrial) { return true }
            return stopReason != nil
        }, send: { key, down in
            if down { try executor.holdKey(key, owner: app.processIdentifier, isCancelled: stale) }
            else { try executor.releaseKey(key) }
        })
        try Task.checkCancellation()
        if stale() || unsafe || !app.isActive { throw InputExecutionError.interruptedByUser }
        if stopReason == nil { readings.record(plan) }
        let improved = start.value.flatMap { initial in peak.map { $0 > initial } } ?? false
        control.record(plan, motion: feedback, measuredProgress: improved || stopReason != nil)
        let outcome = (stopReason ?? "sequence ended") + " · screen flow \(feedback.signal) (\(feedback.moving)/\(feedback.samples) moving samples)"
        history.record(plan, peak: peak, outcome: outcome)
        return "\(plan.specification) · \(outcome) · \(samples) samples · peak \(peak.map { String($0) } ?? "unknown")"
    }
}

private extension UIElementNode {
    func visibleText(in bounds: CGRect, buttonsOnly: Bool = false) -> [String] {
        var result: [String] = []
        if let frame, !frame.isEmpty, frame.intersects(bounds), !label.isEmpty,
           buttonsOnly ? role == "AXButton" : ["AXStaticText","AXHeading","AXButton","AXLink","AXValueIndicator"].contains(role) {
            result.append(label)
        }
        for child in children { result.append(contentsOf: child.visibleText(in: bounds, buttonsOnly: buttonsOnly)) }
        return result
    }
}

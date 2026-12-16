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
    private var owner: pid_t?
    private var title: String?
    private var trials = 0

    func summary(for pid: pid_t?, title: String?) -> String {
        guard pid == owner, self.title == title else { return "" }
        return history.summary
    }

    private static func safe(_ snap: AccessibilitySnapshot) -> Bool {
        guard !snap.isSecureInputActive, snap.root != nil else { return false }
        let role = snap.focusedElementSummary?.split(separator: " ").first.map(String.init)
        return !["AXTextField","AXTextArea","AXSearchField","AXComboBox"].contains(role ?? "")
    }

    func run(_ proposed: PracticePlan, adapt: Bool, app: NSRunningApplication, goal: String,
             capture: ScreenCaptureManager, executor: DesktopExecutor,
             stale: @escaping @Sendable () -> Bool, status: @escaping (String) -> Void) async throws -> String? {
        guard trials < 10, PracticePlan.permitted(by: goal) else { return nil }
        let graph = AXSnapshotter()
        graph.messagingTimeoutSeconds = 0.06
        let first = await Task.detached { graph.captureSnapshot(for: app, raw: true) }.value
        guard Self.safe(first), let window = first.root, window.role == "AXWindow",
              let bounds = window.frame, !bounds.isEmpty else { return nil }
        if owner != app.processIdentifier || first.windowTitle != title {
            owner = app.processIdentifier
            title = first.windowTitle
            history = PracticeHistory()
        }
        let plan = adapt ? history.next(for: proposed) : proposed
        let start = plan.evaluate(window.visibleText(in: bounds))
        guard !start.stop else { return nil }
        trials += 1
        let trial = trials
        var peak: Double?
        let initialButtons = Set(window.visibleText(in: bounds, buttonsOnly: true))
        var sceneChanges = 0
        var stopReason: String?
        var unsafe = false
        var lastCheck = ContinuousClock.now
        var samples = 0
        executor.releaseAllHeldInputs()
        defer { executor.releaseAllHeldInputs() }
        status("Trial \(trial) · \(plan.rhythm.cycles) cycles")
        let observation = Task { @MainActor in
            while !Task.isCancelled {
                let snap = await Task.detached(priority: .userInitiated) { graph.captureSnapshot(for: app, raw: true) }.value
                guard !Task.isCancelled else { return }
                guard Self.safe(snap), snap.windowTitle == first.windowTitle, snap.root?.id == window.id,
                      snap.root?.frame == bounds else { unsafe = true; return }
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
            return stopReason != nil
        }, send: { key, down in
            if down { try executor.holdKey(key, owner: app.processIdentifier, isCancelled: stale) }
            else { try executor.releaseKey(key) }
        })
        try Task.checkCancellation()
        if stale() || unsafe || !app.isActive { throw InputExecutionError.interruptedByUser }
        let outcome = stopReason ?? "sequence ended"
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

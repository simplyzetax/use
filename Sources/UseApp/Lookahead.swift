import AccessibilityCore
import ActionDSL
import AppKit
import CerebrasEngine
import MemoryStore

/// Speculation receives only the request and intended destination, never the
/// departing app's pixels. It has no executor. Never wait for a late prediction.
@MainActor
final class Lookahead {
    private var task: Task<Void,Never>?
    private var noteTask: Task<Void,Never>?
    private var note: String?
    private var generation = UUID()
    private var revision: UInt64 = 0
    private var destination: String?
    private var expectedBundle: String?
    private var candidates: [PredictedControl] = []

    func invalidate() {
        generation = UUID()
        task?.cancel()
        task = nil
        noteTask?.cancel()
        noteTask = nil
        note = nil
        destination = nil
        expectedBundle = nil
        candidates = []
    }

    func start(app: String, bundle: String?, goal: String, revision: UInt64, engine: CerebrasEngine, memory: SQLiteMemoryStore) {
        invalidate()
        guard engine.configuration.lookahead, goal.localizedCaseInsensitiveContains(app),
              !LocalIntent.standalone(.openApp(app), goal: goal), !AXSnapshotter.isSecureInputActive() else { return }
        let generation = self.generation
        self.revision = revision
        destination = app
        expectedBundle = bundle
        candidates = ["focus Search", "focus Suche", "focus Suchen"].compactMap { PredictedControl($0, goal:goal) }
        noteTask = Task { [weak self] in
            let content = await Task.detached(priority:.userInitiated) {
                memory.appNotePath(appName:app, bundleID:bundle).flatMap { memory.readNote(path:$0)?.content }
            }.value
            guard let self, self.generation == generation, !Task.isCancelled, let content else { return }
            self.note = String(content.prefix(600))
        }
        task = Task { [weak self] in
            let response = try? await engine.transform(
                system: "Predict up to three possible accessible labels in the opening app, one per line. Only 'focus LABEL' for a search field the user needs, or 'tab LABEL' for a tab explicitly requested. No coordinates or text entry. Output NONE if uncertain.",
                data: "Opening \(app)\nUser request: \(goal)", effort: .none)
            guard let self, self.generation == generation, !Task.isCancelled, let response else { return }
            self.candidates += response.split(whereSeparator:\.isNewline).prefix(3).compactMap { PredictedControl(String($0), goal:goal) }
        }
    }

    func consume(_ snap: AccessibilitySnapshot, revision: UInt64, appNote: inout String?) -> DesktopAction? {
        defer { invalidate() }
        guard let app = destination, let root = snap.root,
              !root.children.contains(where: { $0.role == "AXSheet" }), root.subrole != "AXDialog" else { return nil }
        let same = expectedBundle.map { snap.bundleID == $0 } ?? (snap.appName.caseInsensitiveCompare(app) == .orderedSame)
        guard same, self.revision == revision, !snap.isSecureInputActive else { return nil }
        appNote = note
        for candidate in candidates {
            let matches = root.matches(candidate.name)
            guard let node = matches.first, !node.isFocused, node.frame?.isEmpty == false else { continue }
            if let action = candidate.verifiedAction(role: node.role, matches:matches.count, sameDestination:same,
                                                     sameRevision: self.revision == revision, secure:snap.isSecureInputActive) {
                return action
            }
        }
        return nil
    }
}

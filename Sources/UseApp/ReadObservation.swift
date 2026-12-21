import AccessibilityCore
import CaptureCore
import CerebrasEngine
import InputCore
import MemoryStore

/// Every local read in a batch sees the same observation. Never recapture a
/// different window or expose browser chrome when page inspection is ambiguous.
struct ReadObservation: Sendable {
    let frame: CapturedFrame
    let snapshot: AccessibilitySnapshot
    let memory: SQLiteMemoryStore
    let monitor: PhysicalInputMonitor
    let revision: UInt64

    func current(needsScreen: Bool) -> Bool {
        !snapshot.isSecureInputActive && !AXSnapshotter.isSecureInputActive()
            && (!needsScreen || !monitor.isActionStale(capturedAtMonotonic: frame.monotonicSeconds, startedAtRevision: revision))
    }

    func perform(_ operation: ReadCall.Operation) async throws -> String {
        try Task.checkCancellation()
        guard current(needsScreen: operation == .inspect || operation == .ocr) else { return "" }
        switch operation {
        case .blocked: return ""
        case .memory(let path):
            return memory.readNote(path: path)?.content ?? ""
        case .search, .page:
            return try await BackgroundResearch.readPublic(operation)
        case .inspect, .ocr:
            let scoped: AccessibilitySnapshot
            if snapshot.root?.webDocument != nil {
                guard let page = snapshot.pageOnly(in: frame.transform.primaryRegion.desktopBounds) else { return "" }
                scoped = page
            } else {
                scoped = snapshot
            }
            guard let bounds = scoped.root?.frame, !bounds.isEmpty else { return "" }
            if operation == .inspect {
                return scoped.renderCompact(transform: frame.transform, maxLines: 100)
            }
            return await frame.inspectionText(in: bounds)
        }
    }
}

import Foundation
import MemoryStore

/// Offline measurements. No requests, screenshots or user content in the output.
enum TraceBenchmark {
    static func report(_ root: URL) throws {
        let fm = FileManager.default
        let single = root.appendingPathComponent("trace.json")
        let urls = fm.fileExists(atPath: single.path) ? [single] :
            try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).map { $0.appendingPathComponent("trace.json") }
        var groups: [String: [RecordedSessionTrace]] = [:]
        for url in urls {
            guard let data = try? Data(contentsOf: url),
                  let trace = try? JSONDecoder().decode(RecordedSessionTrace.self, from: data),
                  trace.endedAtISO != nil else { continue }
            groups["\(trace.provider) / \(trace.model)", default: []].append(trace)
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
        if groups.isEmpty { print("No finished Use traces found."); return }
        for key in groups.keys.sorted() {
            let sessions = groups[key] ?? []
            let turns = sessions.flatMap(\.turns)
            var waiting = 0.0
            var checks = 0
            var failures = 0
            for turn in turns {
                var started: [String: Double] = [:]
                for event in turn.actions {
                    if event.phase == "ready" { started[event.commandID] = event.timestampOffsetMs }
                    guard ["executed","failed"].contains(event.phase),
                          event.description.hasPrefix("Wait ") || event.description.hasPrefix("await "),
                          let begin = started.removeValue(forKey: event.commandID) else { continue }
                    waiting += max(0, event.timestampOffsetMs - begin)
                    checks += 1
                    if event.phase == "failed" { failures += 1 }
                }
            }
            let durations = sessions.compactMap { session -> Double? in
                guard let start = iso.date(from: session.startedAtISO),
                      let end = iso.date(from: session.endedAtISO ?? "") else { return nil }
                return end.timeIntervalSince(start) * 1000
            }
            let first = sessions.compactMap { $0.turns.first?.actions.first(where: { $0.phase == "ready" })?.timestampOffsetMs }
            print("\(key) · \(sessions.count) sessions · \(turns.count) turns · \(sessions.filter { $0.finalStatus == "done" }.count) marked done")
            print("  Session p50 \(percentile(durations, 0.5)) · p95 \(percentile(durations, 0.95)) · TTFT p50 \(percentile(turns.compactMap { $0.telemetry?.ttftMs }, 0.5))")
            print("  First command p50 \(percentile(first, 0.5)) · \(checks) waits · \(failures) failed · \(Int(waiting.rounded())) ms waiting")
        }
    }

    private static func percentile(_ values: [Double], _ p: Double) -> String {
        guard !values.isEmpty else { return "n/a" }
        return "\(Int(values.sorted()[max(0, Int(ceil(Double(values.count) * p)) - 1)].rounded())) ms"
    }
}

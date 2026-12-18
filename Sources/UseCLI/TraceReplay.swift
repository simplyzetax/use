import ActionDSL
import Foundation
import MemoryStore

/// Replay only model text. No input backend, screenshot IO or provider calls.
/// Never print command contents, titles, user prompts or paths.
enum TraceReplay {
    private static func parse(_ raw: String, width: Int) -> [DesktopAction] {
        let parser = StreamingCommandParser()
        var updates = [StreamingCommandUpdate]()
        var rest = raw[...]
        while !rest.isEmpty {
            let chunk = rest.prefix(width)
            updates += parser.feed(String(chunk))
            rest = rest[chunk.endIndex...]
        }
        updates += parser.finish()
        return updates.compactMap {
            if case let .ready(action) = $0.operation { return action }
            return nil
        }
    }

    static func run(_ root: URL) throws -> Bool {
        let fm = FileManager.default
        let single = root.appendingPathComponent("trace.json")
        let files = fm.fileExists(atPath: single.path) ? [single] :
            try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                .map { $0.appendingPathComponent("trace.json") }.filter { fm.fileExists(atPath: $0.path) }
        var counts = [String: Int]()
        for file in files {
            guard let data = try? Data(contentsOf: file),
                  let trace = try? JSONDecoder().decode(RecordedSessionTrace.self, from: data) else {
                counts["unreadable", default: 0] += 1
                continue
            }
            counts["sessions", default: 0] += 1
            for turn in trace.turns {
                counts["turns", default: 0] += 1
                for event in turn.actions where ["blocked", "nacked", "failed", "deferred"].contains(event.phase) {
                    counts["recorded_" + event.phase, default: 0] += 1
                }
                let raw = turn.rawAssistantContent
                guard !raw.isEmpty else { counts["empty", default: 0] += 1; continue }
                if turn.actions.contains(where: { ["local", "lookahead"].contains($0.commandID) }) {
                    counts["local", default: 0] += 1
                    continue
                }
                let actions = parse(raw, width: raw.count)
                if actions.isEmpty { counts["noCommands", default: 0] += 1 }
                if actions.contains(.local(.invalid)) { counts["invalid", default: 0] += 1 }
                for width in [1, 3, 7, 17, 64] {
                    counts["comparisons", default: 0] += 1
                    if actions != parse(raw, width: width) { counts["inconsistent", default: 0] += 1 }
                }
            }
        }
        print(String(decoding: try JSONSerialization.data(withJSONObject: counts, options: .sortedKeys), as: UTF8.self))
        return counts["comparisons"] != nil && counts["inconsistent"] == nil && counts["unreadable"] == nil
    }
}

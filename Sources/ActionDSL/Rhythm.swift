import Foundation

/// A phase describes the complete held set, not a series of independent taps.
public struct Rhythm: Sendable, Equatable {
    public struct Phase: Sendable, Equatable {
        public let keys: [String]
        public let ms: Int
    }
    public static let maxDurationMs = 45_000
    public var durationMs: Int { phases.reduce(0) { $0 + $1.ms } * cycles }
    public let cycles: Int
    public let phases: [Phase]

    public init?(_ specification: String) {
        let tokens = specification.lowercased().split(whereSeparator: \.isWhitespace)
        guard (2...17).contains(tokens.count), let cycles = Int(tokens[0]), (1...64).contains(cycles) else { return nil }
        var phases = [Phase]()
        for token in tokens.dropFirst() {
            let pair = token.split(separator: ":", omittingEmptySubsequences: false)
            guard pair.count == 2, let ms = Int(pair[1]), (25...Self.maxDurationMs).contains(ms) else { return nil }
            let keys = pair[0] == "-" ? [] : pair[0].split(separator: "+", omittingEmptySubsequences: false).map(String.init)
            guard keys.count <= 4, Set(keys).count == keys.count, keys.allSatisfy({
                ($0.utf8.count == 1 && $0.first?.isLetter == true) ||
                ["left","right","up","down","space"].contains($0)
            }) else { return nil }
            phases.append(Phase(keys: keys, ms: ms))
        }
        guard phases.contains(where: { !$0.keys.isEmpty }),
              phases.reduce(0, { $0 + $1.ms }) * cycles <= Self.maxDurationMs else { return nil }
        self.cycles = cycles
        self.phases = phases
    }

    public var specification: String {
        ([String(cycles)] + phases.map { ($0.keys.isEmpty ? "-" : $0.keys.joined(separator: "+")) + ":\($0.ms)" }).joined(separator: " ")
    }

    /// Keep a cumulative deadline so dispatch latency doesn't drift into the
    /// next beat. Following a long stall, rebase instead of flooding key events.
    @MainActor
    public func play(shouldStop: () throws -> Bool,
                     send: (String, Bool) throws -> Void) async throws {
        var held = [String]()
        defer { for key in held { try? send(key, false) } }
        var deadline = ContinuousClock.now
        for _ in 0..<cycles {
            for phase in phases {
                try Task.checkCancellation()
                if try shouldStop() { return }
                for key in held where !phase.keys.contains(key) {
                    try send(key, false)
                    held.removeAll { $0 == key }
                }
                for key in phase.keys where !held.contains(key) {
                    try send(key, true)
                    held.append(key)
                }
                let now = ContinuousClock.now
                if deadline.duration(to: now) > .milliseconds(min(30, phase.ms / 2)) { deadline = now }
                deadline += .milliseconds(phase.ms)
                // Observe loss of focus and stop cues even within a long phase.
                while ContinuousClock.now < deadline {
                    let wake = min(deadline, ContinuousClock.now.advanced(by: .milliseconds(25)))
                    try await Task.sleep(until: wake, tolerance: .milliseconds(1), clock: .continuous)
                    if try shouldStop() { return }
                }
            }
        }
    }
}

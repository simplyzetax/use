import Foundation

/// A timed experiment has a model-supplied sequence, an optional visible
/// stopping cue, and an optional numeric readout. No application-specific rules.
public struct PracticePlan: Equatable, Sendable {
    public let rhythm: Rhythm
    public let until: String?
    public let score: String?

    public static func permitted(by request: String) -> Bool {
        let options: String.CompareOptions = [.caseInsensitive, .regularExpression]
        let allow = #"\b(play(ing)?|beat(ing)?|practic(e|ing)|practis(e|ing)|train(ing)?|rhythm|timed (keys|input)|spiel(e|en)?|schaff(e)?|üb(e|en)?|trainier(e|en)?|tastenfolge|rhythmus)\b"#
        let deny = #"\b(don't|don’t|never|not|without|stop|explain|beschreib\w*|stopp\w*|nicht|kein\w*|erklär\w*|ohne)\b"#
        return request.range(of: allow, options: options) != nil && request.range(of: deny, options: options) == nil
    }

    /// Evaluates timed-input permission across ordered user/steering messages (oldest -> newest).
    /// Most recent explicit intent wins: a critique like "Du bist nicht weitergekommen." in an
    /// earlier turn must not permanently poison a follow-up like "Nochmal probieren.", while an
    /// explicit prohibition ("stop", "hör auf", "nicht spielen", "don't play") still blocks immediately.
    public static func permitted(in messages: [String]) -> Bool {
        let options: String.CompareOptions = [.caseInsensitive, .regularExpression]
        let allow = #"\b(play(ing)?|beat(ing)?|practic(e|ing)|practis(e|ing)|train(ing)?|rhythm|timed (keys|input)|spiel(e|en)?|schaff(e)?|üb(e|en)?|trainier(e|en)?|tastenfolge|rhythmus)\b"#
        let deny = #"\b(don't|don’t|never|not|without|stop|explain|beschreib\w*|stopp\w*|nicht|kein\w*|erklär\w*|ohne)\b"#
        let hardStop = #"\b(stop|stopp\w*|hör\w*\s+auf|abbrech\w*|cancel|explain|beschreib\w*|erklär\w*|don't\s+play|don’t\s+play|nicht\s+(?:mehr\s+)?spiel\w*|spiel\w*\s+nicht)\b"#
        for message in messages.reversed() {
            if message.range(of: hardStop, options: options) != nil { return false }
            let hasAllow = message.range(of: allow, options: options) != nil
            let hasDeny = message.range(of: deny, options: options) != nil
            if hasAllow { return !hasDeny }
        }
        return false
    }

    public init?(_ raw: String) {
        let parts = raw.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let rhythm = Rhythm(parts[0]), parts.count <= 3 else { return nil }
        var until: String?, score: String?
        for clause in parts.dropFirst() {
            let pair = clause.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard pair.count == 2, pair[1].count <= 60 else { return nil }
            let value = pair[1].trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            guard !value.isEmpty else { return nil }
            switch pair[0].lowercased() {
            case "until" where until == nil: until = value
            case "score" where score == nil: score = value
            default: return nil
            }
        }
        self.rhythm = rhythm
        self.until = until
        self.score = score
    }

    public var specification: String {
        rhythm.specification + (until.map { " | until " + $0 } ?? "") + (score.map { " | score " + $0 } ?? "")
    }

    /// If the original controls disappear and are replaced, return to the
    /// model even if it predicted the wrong stop label.
    public static func changedScene(from first: Set<String>, to now: Set<String>) -> Bool {
        let removed = first.subtracting(now).count
        let added = now.subtracting(first).count
        return removed >= 3 && added >= 2 && removed * 4 >= first.count
    }

    public func evaluate(_ labels: [String]) -> (stop: Bool, value: Double?) {
        let stop = until.map { cue in labels.contains { $0.localizedCaseInsensitiveContains(cue) } } ?? false
        guard let score else { return (stop, nil) }
        // Accept a numeric label on either side of the unit. Reject unrelated
        // text such as course titles, speed units and previous high scores.
        let escaped = NSRegularExpression.escapedPattern(for: score)
        let number = #"(-?\d{1,8}(?:[.,]\d{1,4})?)"#
        let pattern = #"(?i)^\s*(?:"# + number + #"\s*"# + escaped + "|" + escaped + #"\s*:?\s*"# + number + #")\s*$"#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return (stop, nil) }
        var candidates = Set<Double>()
        for (i, label) in labels.enumerated() {
            var samples = [label]
            if i + 1 < labels.count { samples.append(label + " " + labels[i+1]) }
            for sample in samples {
                guard let match = re.firstMatch(in: sample, range: NSRange(sample.startIndex..., in: sample)) else { continue }
                for n in 1...2 {
                    if let range = Range(match.range(at: n), in: sample),
                       let value = Double(sample[range].replacingOccurrences(of: ",", with: ".")) {
                        candidates.insert(value)
                    }
                }
            }
        }
        return (stop, candidates.count == 1 ? candidates.first : nil)
    }
}

/// Session-local experiment history. Keep observations separate from inferred
/// success. A changed image, a timeout and a missing metric are not rewards.
public struct PracticeHistory: Sendable {
    private struct Trial: Sendable {
        let plan: PracticePlan
        let peak: Double?
        let outcome: String
    }
    private var trials = [Trial]()
    public init() {}

    public mutating func record(_ plan: PracticePlan, peak: Double?, outcome: String) {
        trials.append(.init(plan: plan, peak: peak, outcome: outcome))
        if trials.count > 45 { trials.removeFirst() }
    }

    /// Search around the best measured timing, or the latest timing if the UI
    /// provided no score. Alternate faster/slower and avoid identical retries.
    public func next(for plan: PracticePlan) -> PracticePlan {
        let related = trials.filter {
            $0.plan.rhythm.phases.map(\.keys) == plan.rhythm.phases.map(\.keys) &&
            $0.plan.score == plan.score && $0.plan.until == plan.until
        }
        guard related.contains(where: { $0.plan == plan }) else { return plan }
        let best = related.compactMap { trial in trial.peak.map { (trial.plan, $0) } }.max { $0.1 < $1.1 }
        let seed = best?.0 ?? plan
        for percent in [85, 115, 70, 130, 95, 105, 80, 120] {
            let phases = seed.rhythm.phases.map { phase in
                let keys = phase.keys.isEmpty ? "-" : phase.keys.joined(separator: "+")
                return keys + ":" + String(max(25, min(Rhythm.maxDurationMs, phase.ms * percent / 100)))
            }
            let spec = plan.specification.replacingOccurrences(of: plan.rhythm.specification,
                with: ([String(plan.rhythm.cycles)] + phases).joined(separator: " "))
            if let candidate = PracticePlan(spec), !related.contains(where: { $0.plan == candidate }) { return candidate }
        }
        return plan
    }

    public var summary: String {
        guard let last = trials.last else { return "" }
        var lines = trials.suffix(4).map { trial in
            "rhythm \(trial.plan.specification) -> \(trial.outcome), peak \(trial.peak.map { String($0) } ?? "unreadable")"
        }
        if let best = trials.filter({ $0.plan.score == last.plan.score && $0.peak != nil })
            .max(by: { ($0.peak ?? 0) < ($1.peak ?? 0) }) {
            lines.append("Highest observed \(last.plan.score ?? ""): \(best.peak ?? 0) using \(best.plan.rhythm.specification)")
        }
        let recent = trials.suffix(3)
        let lastKeys = last.plan.rhythm.phases.map(\.keys)
        if recent.count == 3, recent.allSatisfy({ $0.plan.rhythm.phases.map(\.keys) == lastKeys }) {
            let seq = lastKeys.map { $0.isEmpty ? "-" : $0.joined(separator: "+") }.joined(separator: " → ")
            let peaks = recent.compactMap(\.peak)
            let flat = peaks.count < 2 || (peaks.last ?? 0) <= (peaks.first ?? 0) * 1.15
            if flat {
                lines.append("Same key sequence (\(seq)) stalled across 3 trials. Re-read the visible instructions/coaching hints and change phase order, overlapping chords (e.g. a+b), or per-phase duration ratios instead of scaling all keys equally.")
            }
        }
        return "Local trials. Compare the next screenshot with these outcomes. Change the sequence if timing alone fails.\n" + lines.joined(separator: "\n")
    }
}

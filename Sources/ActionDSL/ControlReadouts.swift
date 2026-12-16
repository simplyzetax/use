import Foundation

/// Numeric feedback from the controlled window. Admit only unambiguous,
/// named quantities. A change after a chord describes that entire chord.
public struct ControlReadouts: Sendable {
    private var before: [String:Double] = [:]
    private var pending: PracticePlan?
    private var evidence = [String]()
    public init() {}

    public mutating func record(_ plan: PracticePlan) { pending = plan }

    public mutating func observe(_ labels: [String]) -> String {
        let pattern = #"(?i)\b((?:(?:horizontal|vertical|lateral|heading|position|x|y)\s+)?(?:error|offset|deviation|angle|remaining|distance|speed|altitude|score|points|progress|time|abstand|rest|distanz|abweichung|winkel|tempo|punkte|zeit))\s*[:=]\s*([+-]?\d{1,8}(?:[.,]\d{1,4})?)\s*(px|km/h|m/s|km|cm|ms|m|s|ft|°|%)?(?![\p{L}\d])"#
        guard let regex = try? NSRegularExpression(pattern:pattern) else { return "" }
        var values = [String:Set<Double>]()
        for label in labels.prefix(120) {
            let text = label.replacingOccurrences(of:"−",with:"-")
            for m in regex.matches(in:text,range:NSRange(text.startIndex...,in:text)) {
                guard let name = Range(m.range(at:1),in:text), let n = Range(m.range(at:2),in:text),
                      let v = Double(text[n].replacingOccurrences(of:",",with:".")) else { continue }
                let unit = Range(m.range(at:3),in:text).map { " " + text[$0] } ?? ""
                values[text[name].lowercased() + unit,default:[]].insert(v)
            }
        }
        let current = values.compactMapValues { $0.count == 1 ? $0.first : nil }
        defer { before = current; pending = nil }
        if let plan = pending {
            let phases = plan.rhythm.phases
            let active = phases.filter { !$0.keys.isEmpty }
            let duration = active.reduce(0) { $0 + $1.ms } * plan.rhythm.cycles
            let simple = Set(active.map(\.keys)).count == 1
            var changes = [String]()
            for key in current.keys.sorted().prefix(6) {
                guard let a = before[key], let b = current[key] else { continue }
                var line = "\(key) \(a) → \(b)"
                if key.range(of:#"\b(error|offset|deviation|abweichung)\b"#,options:.regularExpression) != nil {
                    if b == 0 { line += " (centered; avoid further corrections)" }
                    else if a == b { line += " (unchanged)" }
                    else {
                        if a*b < 0 { line += " (overshot)" }
                        if abs(b) > abs(a) { line += " (farther from zero)" }
                        if simple {
                            let ms = Double(duration)*abs(b/(b-a))
                            if ms < Double(duration) {
                                let direction = (b-a)*b < 0 ? "same direction" : "opposite direction"
                                line += " (if aiming at zero, estimate \(max(25,Int(ms.rounded()))) ms \(direction) at this rate)"
                            }
                        }
                    }
                }
                changes.append(line)
            }
            if !changes.isEmpty { evidence.append(plan.rhythm.specification + " → " + changes.joined(separator:", ")) }
            evidence = Array(evidence.suffix(3))
        }
        guard !current.isEmpty else { return "" }
        let now = current.keys.sorted().prefix(6).map { "\($0) \(current[$0]!)" }.joined(separator:", ")
        return "Window readings NOW: " + now + "\nMeasured input effects (approximate, confirm visually):\n" + evidence.joined(separator:"\n")
    }
}

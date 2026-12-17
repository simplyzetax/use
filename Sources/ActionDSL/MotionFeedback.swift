import Foundation

/// Sparse block matching on a small, window-local luminance grid. Reject
/// textureless and ambiguous matches. Flow describes image movement only.
public struct MotionFeedback: Sendable {
    public static let width = 96, height = 60
    public private(set) var samples = 0
    public private(set) var still = 0
    public private(set) var moving = 0
    private var outward = 0, inward = 0, horizontal = 0, vertical = 0
    private var last: [UInt8]?
    public init() {}

    public mutating func observe(_ pixels: [UInt8]) {
        let w = Self.width, h = Self.height
        guard pixels.count == w*h else { return }
        defer { last = pixels }
        guard let last else { return }
        samples += 1
        var changed = 0, matches = 0, expansion = 0, dx = 0, dy = 0
        for y in stride(from: 8, to: h-7, by: 6) {
            for x in stride(from: 8, to: w-7, by: 6) {
                let origin = y*w+x
                func error(_ offset: Int, limit: Int) -> Int {
                    var sum = 0
                    for row in -2...2 {
                        let p = origin + row*w
                        for i in (p-2)...(p+2) { sum += abs(Int(last[i]) - Int(pixels[i+offset])) }
                        if sum > limit { break }
                    }
                    return sum
                }
                let base = error(0, limit: Int.max)
                guard base > 150 else { continue }
                changed += 1
                var best = base, next = base, u = 0, v = 0
                for j in -4...4 {
                    for i in -4...4 where i != 0 || j != 0 {
                        let value = error(j*w+i, limit: next)
                        if value < best { next = best; best = value; u = i; v = j }
                        else if value < next { next = value }
                    }
                }
                guard best*2 < base, best*5 < next*4 else { continue }
                matches += 1
                dx += u.signum()
                dy += v.signum()
                expansion += (u*(x-w/2) + v*(y-h/2)).signum()
            }
        }
        if changed < 4 { still += 1 }
        guard matches >= 6 else { return }
        moving += 1
        if expansion*2 > matches { outward += 1 }
        if expansion*2 < -matches { inward += 1 }
        if abs(dx)*2 > matches { horizontal += dx.signum() }
        if abs(dy)*2 > matches { vertical += dy.signum() }
    }

    public var signal: String {
        if samples < 2 { return "insufficient samples" }
        if still*4 >= samples*3 { return "mostly static" }
        if moving < 2 { return "inconclusive motion" }
        var tags = [String]()
        if outward*2 > moving { tags.append("expanding") }
        if inward*2 > moving { tags.append("contracting") }
        if abs(horizontal)*2 > moving { tags.append(horizontal > 0 ? "right" : "left") }
        if abs(vertical)*2 > moving { tags.append(vertical > 0 ? "down" : "up") }
        return tags.isEmpty ? "mixed motion" : tags.joined(separator:", ")
    }
}

/// Track runs of the same held set across bare holds and explicit timed
/// patterns. A short gap or a duration change is not a new steering strategy.
public struct ContinuousControl: Sendable {
    private var lastKeys: [String] = []
    private var consecutive = 0
    private var stationary = 0
    private var responding = false
    public init() {}

    public var advice: String {
        guard stationary >= 2 else { return "" }
        return "Stalled: two trials of " + lastKeys.joined(separator:"+") +
            " had little or no coherent movement. Do not retry that key set alone. Compare the images and change axis, direction or add a steering key."
    }

    private func signature(_ plan: PracticePlan) -> [String]? {
        let groups = Set(plan.rhythm.phases.map { $0.keys.sorted() }.filter { !$0.isEmpty })
        return groups.count == 1 ? groups.first : nil
    }

    public func permits(_ plan: PracticePlan) -> Bool {
        stationary < 2 || signature(plan) != lastKeys
    }

    public static func enabled(_ goal: String) -> Bool {
        PracticePlan.permitted(by: goal) &&
        goal.range(of: #"\b(game|games|spiel(?:e|en)?|videospiel|zocken|gameplay)\b"#,options:[.regularExpression,.caseInsensitive]) != nil
    }

    public static func enabled(in messages: [String]) -> Bool {
        guard PracticePlan.permitted(in: messages) else { return false }
        let gameWord = #"\b(game|games|spiel(?:e|en)?|videospiel|zocken|gameplay)\b"#
        return messages.contains { $0.range(of: gameWord, options: [.regularExpression, .caseInsensitive]) != nil }
    }
    public func probe(_ key: String) -> PracticePlan? {
        let repeated = [key] == lastKeys
        guard !repeated || stationary < 2 else { return nil }
        let cycles = repeated && responding ? min(4, consecutive+1) : 1
        return PracticePlan("\(cycles) \(key):\(repeated ? 1200 : 800)")
    }
    public mutating func record(_ plan: PracticePlan, motion: MotionFeedback, measuredProgress: Bool = false) {
        guard let keys = signature(plan) else {
            self = Self()
            return
        }
        if lastKeys != keys { self = Self() }
        lastKeys = keys
        consecutive += 1
        let negligible = motion.samples >= 5 && motion.moving * 8 <= motion.samples
        stationary = !measuredProgress && (motion.signal == "mostly static" || negligible) ? stationary + 1 : 0
        responding = motion.moving >= 2 && motion.moving*2 >= motion.samples
    }
}

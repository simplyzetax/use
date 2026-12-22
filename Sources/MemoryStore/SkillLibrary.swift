import Foundation
import Combine
import ActionDSL

/// A replay is data, never a saved shell command or model response.
public struct LearnedSkill: Codable, Equatable, Identifiable, Sendable {
    public enum Step: Codable, Equatable, Sendable {
        case launch(String)
        case visit(String)
        case expect(String, String)
        case focus(String)
        case activate(String)
        public var display: String {
            switch self {
            case .launch(let app): return "Open \(app)"
            case .visit(let url): return "Open \(url)"
            case .focus(let label): return "Focus \(label)"
            case .activate(let label): return "Press \(label)"
            case .expect(let condition, let value): return "Check \(condition) \(value)"
            }
        }
    }

    public let id: UUID
    public let goal: String
    public let bundle: String
    public let steps: [Step]
    public var successes: Int
    public var failures: Int
    public var lastVerified: Date

    public func matches(_ text: String, bundle: String?) -> Bool {
        (self.bundle == bundle || isPortable) && goal.caseInsensitiveCompare(text.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
    }

    /// Semantic fuzzy matcher for Composer skill suggestions (ignores filler/politeness words
    /// like "please", "bitte", "can you", "mal" while requiring strict non-subset intent parity
    /// so "open notes and delete" NEVER matches "open notes").
    public func semanticSimilarity(to text: String, bundle: String?) -> Double {
        guard self.bundle == bundle || isPortable else { return 0 }
        let a = Self.intentTokens(goal)
        let b = Self.intentTokens(text)
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        let inter = a.intersection(b).count
        let union = a.union(b).count
        return union > 0 ? Double(inter) / Double(union) : 0
    }

    private static let fillerTokens: Set<String> = [
        "please", "pls", "can", "could", "you", "the", "a", "an", "to", "me", "my",
        "bitte", "mal", "kannst", "du", "mir", "die", "der", "das", "ein", "eine", "den", "dem",
    ]

    private static func intentTokens(_ raw: String) -> Set<String> {
        let words = raw.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 2 && !fillerTokens.contains($0) }
        return Set(words)
    }

    public var isPortable: Bool {
        switch steps.first { case .launch, .visit: true; default: false }
    }

    public static func safeURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw), url.scheme == "https", url.host != nil, url.user == nil, url.password == nil,
              url.fragment == nil, url.query == nil else { return nil }
        return url
    }
}

public struct SkillRecorder {
    private var steps: [LearnedSkill.Step] = []
    private var eligible = true
    private var verified = false
    public init() {}
    public mutating func invalidate() { eligible = false }
    public mutating func observe(_ action: DesktopAction, resolvedLabel: String? = nil) {
        switch action {
        case .openApp(let name):
            steps.append(.launch(name)); verified = false
        case .openURL(let raw):
            guard LearnedSkill.safeURL(raw) != nil else { invalidate(); return }
            steps.append(.visit(raw)); verified = false
        case .local(.waitFor(let kind, let target)):
            guard !target.hasPrefix("#"), !target.isEmpty else { return }
            let check = LearnedSkill.Step.expect(kind.rawValue, target)
            if steps.last != check { steps.append(check) }
            verified = true
        case .local(.press), .local(.focus):
            guard let label = resolvedLabel, !label.isEmpty, !label.hasPrefix("#") else { invalidate(); return }
            if case .local(.focus) = action { steps.append(.focus(label)); verified = true }
            else { steps.append(.activate(label)); verified = false }
        case .inspect, .move, .status, .done, .wait, .sleep: break
        default: invalidate()
        }
        if steps.count > 16 { invalidate() }
    }

    public func finish(goal: String, bundle: String, observedApp: String?, observedTitle: String?) -> LearnedSkill? {
        guard eligible, !steps.isEmpty, bundle != "unknown", goal.count <= 200, !goal.isEmpty else { return nil }
        var recipe = steps
        if !verified {
            if case .launch(let name) = steps.last, observedApp?.caseInsensitiveCompare(name) == .orderedSame {
                recipe.append(.expect("app", name))
            } else if case .visit(let raw) = steps.last, let host = URL(string: raw)?.host,
                      let title = observedTitle, title.localizedCaseInsensitiveContains(host) {
                recipe.append(.expect("window", title))
            } else { return nil }
        }
        guard recipe.contains(where: {
            if case .expect = $0 { return false }
            return true
        }) else { return nil }
        return LearnedSkill(id: UUID(), goal: goal, bundle: bundle, steps: recipe,
                            successes: 1, failures: 0, lastVerified: Date())
    }
}

@MainActor
public final class SkillLibrary: ObservableObject {
    @Published public private(set) var skills: [LearnedSkill] = []
    @Published public private(set) var patterns: [String] = []
    @Published public private(set) var error: String?
    private let file: URL
    private struct Store: Codable { var skills: [LearnedSkill]; var patterns: [String] }
    public init(directory: URL = URL.applicationSupportDirectory.appendingPathComponent("Use")) {
        file = directory.appendingPathComponent("skills.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let store = try JSONDecoder().decode(Store.self, from: Data(contentsOf: file))
            skills = store.skills
            patterns = store.patterns
        } catch { self.error = error.localizedDescription }
    }

    public func bestSuggestion(for text: String, bundle: String?) -> LearnedSkill? {
        if let exact = skills.first(where: { $0.matches(text, bundle: bundle) }) {
            return exact
        }
        var best: (skill: LearnedSkill, score: Double)?
        for skill in skills {
            let score = skill.semanticSimilarity(to: text, bundle: bundle)
            if score >= 0.78, best == nil || score > best!.score {
                best = (skill, score)
            }
        }
        return best?.skill
    }

    public func remember(_ skill: LearnedSkill) {
        var next = skill
        if let old = skills.first(where: { $0.goal == skill.goal && $0.bundle == skill.bundle }) {
            next.successes += old.successes
            next.failures += old.failures
            skills.removeAll { $0.id == old.id }
        }
        skills.insert(next, at: 0)
        skills = Array(skills.prefix(80))
        save()
    }

    public func remember(pattern: String) {
        patterns = [pattern] + patterns.filter { $0 != pattern }.prefix(15)
        save()
    }

    public func record(_ id: UUID, success: Bool) {
        guard let index = skills.firstIndex(where: { $0.id == id }) else { return }
        if success { skills[index].successes += 1; skills[index].lastVerified = Date() }
        else { skills[index].failures += 1 }
        save()
    }
    public func remove(_ id: UUID) { skills.removeAll { $0.id == id }; save() }
    public func remove(pattern: String) { patterns.removeAll { $0 == pattern }; save() }
    public func clear() { skills = []; patterns = []; save() }
    private func save() {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(Store(skills: skills, patterns: patterns)).write(to: file, options: .atomic)
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}

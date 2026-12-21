import Foundation
import ActionDSL

public enum DesktopProtocol: String, Sendable, CaseIterable {
    case automatic, native, text
}

/// Public provider metadata only. Freeze the profile for a session, so a
/// catalog response never changes the grammar of a stream in flight.
public struct ModelProfile: Sendable {
    let tools: Bool
    let choice: Bool
    let efforts: [String]
    let mandatory: Bool
    var parallel = false

    static func known(_ name: String) -> Self? {
        let id = name.lowercased().split(separator: ":").first.map(String.init) ?? name
        switch id {
        case "deepseek/deepseek-v4.1-flash-1214", "deepseek/deepseek-v4.1-flash", "deepseek/deepseek-v4.1-flash-1017":
            return Self(tools: true, choice: true, efforts: ["none","low","high","max"], mandatory: false,
                        parallel: id == "deepseek/deepseek-v4.1-flash-1214")
        case "meta/muse-ember-1.1", "thinkingmachines/inkling-2-small":
            return Self(tools: true, choice: true, efforts: ["minimal","low","medium","high"], mandatory: true)
        case "anthropic/claude-haiku-5.5":
            return Self(tools: true, choice: true, efforts: ["none","low","medium","high"], mandatory: false)
        default: return nil
        }
    }

    func resolve(_ effort: ReasoningEffort) -> String? {
        if efforts.contains(effort.rawValue), effort != .none || !mandatory { return effort.rawValue }
        if effort == .none, !mandatory { return nil }
        let preference = effort == .none ? ["minimal","low","medium","high"] :
            (effort == .low ? ["low","minimal","medium","high"] : ["high","medium","low","max"])
        return preference.first(where: efforts.contains)
    }
}

public actor ModelCatalog {
    public static let shared = ModelCatalog()
    private var profiles: [String: ModelProfile] = [:]
    private var lastAttempt = Date.distantPast
    public func warm() async {
        guard Date().timeIntervalSince(lastAttempt) > 1800 else { return }
        lastAttempt = Date()
        let request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/models")!, timeoutInterval: 5)
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String:Any],
              let models = root["data"] as? [[String:Any]] else { return }
        for item in models {
            guard let name = item["id"] as? String, let params = item["supported_parameters"] as? [String],
                  let architecture = item["architecture"] as? [String:Any],
                  let modalities = architecture["input_modalities"] as? [String], modalities.contains("image") else { continue }
            let reasoning = item["reasoning"] as? [String:Any]
            profiles[name] = ModelProfile(tools: params.contains("tools"), choice: params.contains("tool_choice"),
                efforts: reasoning?["supported_efforts"] as? [String] ?? [],
                mandatory: reasoning?["mandatory"] as? Bool ?? false,
                parallel: params.contains("parallel_tool_calls"))
        }
    }
    public func resolved(_ configuration: EngineConfiguration) -> EngineConfiguration {
        var config = configuration
        guard config.provider == .openRouter else { return config }
        let base = String(config.model.prefix { $0 != ":" })
        config.profile = profiles[config.model] ?? profiles[base] ?? ModelProfile.known(config.model)
        return config
    }
}

public struct TurnRoute: Sendable {
    public let model: String
    public let effort: ReasoningEffort
    public let reason: String

    public init(_ config: EngineConfiguration, turn: Int, failures: Int, loop: Bool, goal: String, dialog: Bool, noChange: Bool = false, gameplay: Bool = false) {
        if let cli = config.provider.subscription {
            model = config.model
            effort = .high
            reason = cli.name
            return
        }
        let complex = goal.count > 240 || goal.range(of: #"\b(analys\w*|vergleich\w*|compare|investigate|debug|plan\w*|optimi\w*|besser|schöner|design\w*|format\w*|styl\w*|gestalt\w*|erstell\w*|create|improve|beautif\w*|organiz\w*)\b"#,
            options: [.regularExpression, .caseInsensitive]) != nil
        let recovery = config.recoveryModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let escalate = config.automaticRouting && config.provider == .openRouter && !recovery.isEmpty &&
            config.openRouterRouting == .autoLatency && failures >= 3 && recovery != config.model
        model = escalate ? recovery : config.model
        if escalate { effort = .high; reason = "recovery model" }
        else if config.automaticRouting && (failures >= 2 || loop) { effort = .high; reason = "stalled" }
        else if config.automaticRouting && gameplay { effort = .medium; reason = "gameplay" }
        else if config.automaticRouting && (failures == 1 || noChange || dialog || (turn == 1 && complex)) {
            effort = .low; reason = noChange ? "reassess" : (dialog ? "dialog" : "planning")
        } else {
            effort = turn == 1 ? config.speedTier.planningReasoningEffort : config.speedTier.reflexReasoningEffort
            reason = "interactive"
        }
    }
}

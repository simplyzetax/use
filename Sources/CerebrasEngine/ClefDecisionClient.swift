import Foundation

/// Persistent HTTP/2 client for Cloudflare Clef 2 (`cloudflare/clef-2`) via OpenRouter's
/// `/api/v1/decisions` single-pass multimodal decision endpoint.
/// Answers multiple typed questions (`noul` yes/no probability, `choice` with calibrated confidence)
/// in a single forward pass with zero output token cost.
public final class ClefDecisionClient: @unchecked Sendable {
    public static let endpointURL = URL(string: "https://openrouter.ai/api/v1/decisions")!
    public static let defaultModel = "cloudflare/clef-2"

    public enum Question: Sendable, Equatable {
        case noul(instructions: String)
        case choice(instructions: String, criteria: [String: String])

        func toJSON() -> [String: Any] {
            switch self {
            case let .noul(instructions):
                return [
                    "type": "noul",
                    "instructions": instructions,
                ]
            case let .choice(instructions, criteria):
                return [
                    "type": "choice",
                    "instructions": instructions,
                    "criteria": criteria,
                ]
            }
        }
    }

    public struct NoulAnswer: Sendable, Equatable {
        public let probability: Double
        public init(probability: Double) { self.probability = probability }
    }

    public struct ChoiceAnswer: Sendable, Equatable {
        public let choice: String
        public let confidence: Double
        public let probabilities: [String: Double]

        public init(choice: String, confidence: Double, probabilities: [String: Double]) {
            self.choice = choice
            self.confidence = confidence
            self.probabilities = probabilities
        }
    }

    public struct DecisionResult: Sendable, Equatable {
        public let nouls: [String: NoulAnswer]
        public let choices: [String: ChoiceAnswer]
        public let latencyMs: Double
        public let costUSD: Double?

        public init(nouls: [String: NoulAnswer], choices: [String: ChoiceAnswer], latencyMs: Double, costUSD: Double? = nil) {
            self.nouls = nouls
            self.choices = choices
            self.latencyMs = latencyMs
            self.costUSD = costUSD
        }
    }

    public enum BlockerKind: String, Sendable, Equatable {
        case clear
        case stillLoading = "still_loading"
        case cookieOrPopup = "cookie_or_popup"
        case loginOrCaptcha = "login_or_captcha"
        case errorDialog = "error_dialog"
    }

    public struct SemanticAwaitOutcome: Sendable, Equatable {
        public let conditionMet: Bool
        public let probability: Double
        public let blocker: BlockerKind
        public let blockerConfidence: Double
        public let latencyMs: Double

        public init(
            conditionMet: Bool,
            probability: Double,
            blocker: BlockerKind,
            blockerConfidence: Double,
            latencyMs: Double
        ) {
            self.conditionMet = conditionMet
            self.probability = probability
            self.blocker = blocker
            self.blockerConfidence = blockerConfidence
            self.latencyMs = latencyMs
        }
    }

    public struct PostActionReflexOutcome: Sendable, Equatable {
        public let blocker: BlockerKind
        public let blockerConfidence: Double
        public let actionTookEffect: Bool?
        public let effectProbability: Double
        public let latencyMs: Double

        public init(
            blocker: BlockerKind,
            blockerConfidence: Double,
            actionTookEffect: Bool?,
            effectProbability: Double,
            latencyMs: Double
        ) {
            self.blocker = blocker
            self.blockerConfidence = blockerConfidence
            self.actionTookEffect = actionTookEffect
            self.effectProbability = effectProbability
            self.latencyMs = latencyMs
        }
    }

    private let session: URLSession

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.default
            cfg.httpMaximumConnectionsPerHost = 2
            cfg.timeoutIntervalForRequest = 8
            cfg.timeoutIntervalForResource = 12
            cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: cfg)
        }
    }

    public func prewarm() {
        var req = URLRequest(url: Self.endpointURL)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 3
        session.dataTask(with: req) { _, _, _ in }.resume()
    }

    public static func buildRequest(
        stateText: String,
        images: [Data],
        questions: [String: Question],
        apiKey: String,
        model: String = defaultModel
    ) throws -> URLRequest {
        var stateItems: [[String: Any]] = [
            ["type": "text", "text": stateText],
        ]
        for img in images {
            stateItems.append([
                "type": "image_url",
                "image_url": ["url": "data:image/jpeg;base64,\(img.base64EncodedString())"],
            ])
        }

        var qDict: [String: Any] = [:]
        for (key, q) in questions {
            qDict[key] = q.toJSON()
        }

        let body: [String: Any] = [
            "model": model,
            "state": stateItems,
            "questions": qDict,
        ]

        var req = URLRequest(url: endpointURL)
        req.httpMethod = "POST"
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("https://t3.codes/use", forHTTPHeaderField: "HTTP-Referer")
        req.setValue("Use macOS Agent", forHTTPHeaderField: "X-Title")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return req
    }

    public static func parseResponse(data: Data, latencyMs: Double) throws -> DecisionResult {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let answers = root["answers"] as? [String: [String: Any]] else {
            let snippet = String(decoding: data.prefix(200), as: UTF8.self)
            throw NSError(domain: "ClefDecisionClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid Clef response: \(snippet)"])
        }

        var nouls: [String: NoulAnswer] = [:]
        var choices: [String: ChoiceAnswer] = [:]

        for (key, obj) in answers {
            let type = obj["type"] as? String
            if type == "noul", let p = obj["noul"] as? Double {
                nouls[key] = NoulAnswer(probability: p)
            } else if type == "choice", let picked = obj["choice"] as? String {
                let conf = obj["confidence"] as? Double ?? 0
                let probs = obj["probabilities"] as? [String: Double] ?? [:]
                choices[key] = ChoiceAnswer(choice: picked, confidence: conf, probabilities: probs)
            }
        }

        let usage = root["usage"] as? [String: Any]
        let cost = usage?["cost"] as? Double
        return DecisionResult(nouls: nouls, choices: choices, latencyMs: latencyMs, costUSD: cost)
    }

    public func decide(
        stateText: String,
        images: [Data],
        questions: [String: Question],
        apiKey: String,
        model: String = defaultModel
    ) async throws -> DecisionResult {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw NSError(domain: "ClefDecisionClient", code: 401, userInfo: [NSLocalizedDescriptionKey: "Missing OpenRouter API key for Clef 2"])
        }
        let req = try Self.buildRequest(stateText: stateText, images: images, questions: questions, apiKey: trimmedKey, model: model)
        let started = ProcessInfo.processInfo.systemUptime
        let (data, response) = try await session.data(for: req)
        let latencyMs = (ProcessInfo.processInfo.systemUptime - started) * 1000.0
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let snippet = String(decoding: data.prefix(200), as: UTF8.self)
            throw NSError(domain: "ClefDecisionClient", code: code, userInfo: [NSLocalizedDescriptionKey: "Clef 2 HTTP \(code): \(snippet)"])
        }
        return try Self.parseResponse(data: data, latencyMs: latencyMs)
    }

    /// Evaluates a semantic `await "CONDITION"` on the current desktop screenshot in a single fast Clef 2 pass.
    public func evaluateSemanticAwait(
        condition: String,
        jpegData: Data,
        appName: String,
        windowTitle: String?,
        apiKey: String
    ) async throws -> SemanticAwaitOutcome {
        let context = "Active macOS app: \(appName). Window: \(windowTitle ?? "untitled"). Waiting for condition: \(condition)"
        let questions: [String: Question] = [
            "condition_met": .noul(
                instructions: "Is the requested condition now clearly true and visible on screen: \(condition)?"
            ),
            "blocker": .choice(
                instructions: "Is anything currently blocking progress on screen?",
                criteria: [
                    BlockerKind.clear.rawValue: "Normal UI, no blocking popup, error, or login wall.",
                    BlockerKind.stillLoading.rawValue: "A loading spinner, progress bar, skeleton loader, or 'Working...' indicator is actively running.",
                    BlockerKind.cookieOrPopup.rawValue: "A cookie consent banner, newsletter modal, or dismissible overlay is blocking the page.",
                    BlockerKind.loginOrCaptcha.rawValue: "A sign-in form, 2FA prompt, password sheet, or CAPTCHA is blocking access.",
                    BlockerKind.errorDialog.rawValue: "An error alert, crash dialog, or failure banner is shown.",
                ]
            ),
        ]

        let result = try await decide(stateText: context, images: [jpegData], questions: questions, apiKey: apiKey)
        let prob = result.nouls["condition_met"]?.probability ?? 0
        let blockerChoice = result.choices["blocker"]
        let blocker = blockerChoice.flatMap { BlockerKind(rawValue: $0.choice) } ?? .clear
        let blockerConf = blockerChoice?.confidence ?? 0
        // Require high confidence (>= 0.72) and not actively blocked by a loading indicator
        let met = prob >= 0.72 && !(blocker == .stillLoading && blockerConf >= 0.75)
        return SemanticAwaitOutcome(
            conditionMet: met,
            probability: prob,
            blocker: blocker,
            blockerConfidence: blockerConf,
            latencyMs: result.latencyMs
        )
    }

    /// Single-pass post-action reflex: checks whether a navigation/click opened a cookie banner,
    /// login wall, error dialog, or is still loading — only fires reflexes at high confidence (>= 0.75).
    public func evaluatePostActionReflex(
        goal: String,
        lastAction: String,
        jpegData: Data,
        appName: String,
        windowTitle: String?,
        apiKey: String
    ) async throws -> PostActionReflexOutcome {
        let context = "Active macOS app: \(appName). Window: \(windowTitle ?? "untitled"). User goal: \(String(goal.prefix(160))). Just executed: \(lastAction)."
        let questions: [String: Question] = [
            "screen_blocker": .choice(
                instructions: "Classify the current desktop screen immediately after the action.",
                criteria: [
                    BlockerKind.clear.rawValue: "The target interface is loaded and ready for interaction.",
                    BlockerKind.stillLoading.rawValue: "The page or app is still visibly loading (spinner, blank page, progress bar).",
                    BlockerKind.cookieOrPopup.rawValue: "A cookie consent banner, overlay modal, or promotional popup is obstructing the content.",
                    BlockerKind.loginOrCaptcha.rawValue: "A login wall, 2FA prompt, macOS permission prompt, or CAPTCHA requires the user.",
                    BlockerKind.errorDialog.rawValue: "An error dialog, 404/network error, or failure message is blocking the task.",
                ]
            ),
            "action_took_effect": .noul(
                instructions: "Does the screen show that the recent action (\(lastAction)) progressed toward the goal?"
            ),
        ]

        let result = try await decide(stateText: context, images: [jpegData], questions: questions, apiKey: apiKey)
        let blockerChoice = result.choices["screen_blocker"]
        let blocker = blockerChoice.flatMap { BlockerKind(rawValue: $0.choice) } ?? .clear
        let blockerConf = blockerChoice?.confidence ?? 0
        let effectProb = result.nouls["action_took_effect"]?.probability ?? 0.5
        let tookEffect: Bool? = effectProb >= 0.75 ? true : (effectProb <= 0.25 ? false : nil)
        return PostActionReflexOutcome(
            blocker: blocker,
            blockerConfidence: blockerConf,
            actionTookEffect: tookEffect,
            effectProbability: effectProb,
            latencyMs: result.latencyMs
        )
    }
}

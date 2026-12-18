import ActionDSL
import AppKit
import CaptureCore
import CerebrasEngine
import MemoryStore

/// Synthetic, stateful screens. Dispatch is confined to the current in-memory
/// scene. The model never sees targets, reference replies or future screens.
@MainActor
enum WorkflowCheck {
    struct Workflow: Decodable {
        let id, goal, result: String
        let steps: [Step]
        let answer: String?
        let visualOnly: Bool?
    }
    struct Step: Decodable {
        let title: String
        let labels: [String]
        let target: Int
        let reply: String
        let steer: String?
    }
    enum Failure: Error { case invalidDataset, invalidArguments, missingKey, brokenOracle }

    private static func resolve(_ action: DesktopAction, labels: [String], boxes: [CGRect]) -> Int? {
        switch action {
        case .click(.left, 1, let point?): return boxes.firstIndex { $0.contains(point) }
        case .local(.press(let selector)) where selector.hasPrefix("#"):
            guard let id = Int(selector.dropFirst()), (1...labels.count).contains(id) else { return nil }
            return id - 1
        case .local(.press(let label)), .clickText(let label, .left, 1, _):
            let indices = labels.indices.filter { labels[$0].caseInsensitiveCompare(label) == .orderedSame }
            return indices.count == 1 ? indices[0] : nil
        default: return nil
        }
    }

    // A longer identifier or a different decimal amount is not a match.
    private static func containsValue(_ value: String, in answer: String) -> Bool {
        let literal = NSRegularExpression.escapedPattern(for: value)
        let pattern = #"(?<![\p{L}\p{N}_])(?<!\d[.,])"# + literal + #"(?![\p{L}\p{N}_]|[.,]\d)"#
        return answer.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func actions(_ text: String) -> [DesktopAction] {
        let parser = StreamingCommandParser()
        return (parser.feed(text) + parser.finish()).compactMap {
            if case let .ready(action) = $0.operation { return action }
            return nil
        }
    }

    /// The reference policy exercises parsing and the judge only. Also check
    /// that incorrect choices and early success never pass the same judge.
    private static func check(_ task: Workflow, variant: Int, config: EngineConfiguration?,
                              fault: (index: Int, reply: String, verdict: String)? = nil) async throws -> Bool {
        let engine = config.map { CerebrasEngine(configuration: $0) }
        engine?.resetSession(pictureSize: CGSize(width: 960, height: 600), cursorSpeed: .fast, memoryPreamble: "")
        var index = 0
        var feedback = ActionFeedback()
        var history = [String]()
        var cost: Double? = 0
        var note = ""
        var inspectNextFrame = false
        let budget = task.steps.count + 3
        func report(_ verdict: String, _ turn: Int) -> Bool {
            if let fault { return verdict == fault.verdict && turn == fault.index + 1 }
            let trace = (try? JSONEncoder().encode(history)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
            print("\(task.id)\t\(variant)\t\(verdict)\t\(index)/\(task.steps.count)\t\(turn)\t\(cost.map { String($0) } ?? "-")\t\(trace)")
            fflush(stdout)
            return verdict == "pass"
        }
        for turn in 1...budget {
            let step = index < task.steps.count ? task.steps[index] : nil
            let title = step?.title ?? task.result
            let labels = step?.labels ?? []
            let (frame, boxes) = try ModelCheck.render(title: title, labels: labels, variant: variant + index, row: variant % 5)
            let controls = labels.indices.map { i in
                "#\(i + 1) Button \"\(labels[i])\" @(\(Int(boxes[i].midX)),\(Int(boxes[i].midY)))"
            }.joined(separator: "\n")
            let effect = feedback.observe(window: task.visualOnly == true ? "Desktop" : title,
                                          controls: task.visualOnly == true ? "" : controls, revision: 0)
            let output: String
            if let engine {
                if inspectNextFrame {
                    inspectNextFrame = false
                    note = await frame.inspectionText(in: frame.transform.primaryRegion.desktopBounds)
                }
                let observation = [turn == 1 ? "User goal: " + task.goal : "",
                    step?.steer.map { "User live steering: " + $0 } ?? "",
                    task.visualOnly == true ? "Active window: Desktop" : "Active window: " + title,
                    task.visualOnly == true ? "" : controls, effect, note].filter { !$0.isEmpty }.joined(separator: "\n")
                let response = try await engine.streamNextTurn(observationText: observation, frame: frame,
                    reasoningEffort: .low, onTokenChunk: { _ in })
                output = response.rawAssistantText
                if let feedback = response.harnessFeedback { history.append("Harness feedback: " + feedback) }
                if let usd = response.billedUSD { cost? += usd } else { cost = nil }
            } else {
                if let fault, fault.index == index { output = fault.reply }
                else { output = step?.reply ?? ("done " + (task.answer ?? "")) }
                if step != nil {
                    for i in labels.indices {
                        let point = CGPoint(x: boxes[i].midX, y: boxes[i].midY)
                        guard resolve(.click(button: .left, count: 1, point: point), labels: labels, boxes: boxes) == i,
                              resolve(.local(.press("#\(i + 1)")), labels: labels, boxes: boxes) == i
                        else { throw Failure.brokenOracle }
                    }
                }
            }
            history.append(String(output.prefix(250)))
            var events = [RecordedActionEvent]()
            var changed = false
            note = ""
            burst: for action in actions(output) {
                switch action {
                case .status, .move, .wait, .sleep, .local(.waitFor): continue
                case .inspect:
                    inspectNextFrame = true
                    break burst
                case .done(let answer):
                    if changed { break }
                    guard step == nil else { return report("premature", turn) }
                    if let expected = task.answer, !containsValue(expected, in: answer) {
                        return report("wrong-answer", turn)
                    }
                    return report("pass", turn)
                case .stop: return report("stopped", turn)
                default:
                    guard !changed else { return report("stale-burst", turn) }
                    if task.visualOnly == true, engine != nil, case .local = action {
                        return report("unobserved-selector", turn)
                    }
                    guard let step, let choice = resolve(action, labels: labels, boxes: boxes) else {
                        return report("unsupported-or-missing", turn)
                    }
                    guard choice == step.target else { return report("wrong-control", turn) }
                    feedback.record(action)
                    index += 1
                    changed = true
                    events.append(.init(timestampOffsetMs: 0, commandID: "step", phase: "executed",
                                        description: action.shortDescription))
                }
            }
            if !changed { note = "No control was activated. Recheck the window." }
            engine?.completeToolTurn(events: events, note: note)
        }
        return report("turn-limit", budget)
    }

    static func run(_ args: [String]) async throws -> Bool {
        guard let file = args.first else { throw Failure.invalidArguments }
        let tasks = try JSONDecoder().decode([Workflow].self, from: Data(contentsOf: URL(fileURLWithPath: file)))
        guard !tasks.isEmpty, Set(tasks.map(\.id)).count == tasks.count, tasks.allSatisfy({ task in
            task.answer?.isEmpty != true && !task.steps.isEmpty && task.steps.allSatisfy { (2...8).contains($0.labels.count) && $0.labels.indices.contains($0.target) }
        }) else { throw Failure.invalidDataset }
        var config: EngineConfiguration?
        if args.count >= 2, args[1] == "--cli" {
            guard (3...4).contains(args.count), let provider = ProviderPreset(rawValue: args[2]),
                  let cli = provider.subscription else { throw Failure.invalidArguments }
            let model = args.count == 4 ? args[3] : provider.defaultModel
            guard cli.models.contains(model) else { throw Failure.invalidArguments }
            config = EngineConfiguration(provider: provider, model: model)
        } else if args.count > 1 {
            guard (args.count == 3 || (args.count == 4 && args.last == "--saved-key")), args[1] == "--model"
            else { throw Failure.invalidArguments }
            let key = args.count == 4 ? UserDefaults(suiteName: "ai.t3.use")?.string(forKey: "use.openRouterApiKey")
                : ProcessInfo.processInfo.environment["OPENROUTER_API_KEY"]
            guard let key, !key.isEmpty else { throw Failure.missingKey }
            config = await ModelCatalog.shared.resolved(.init(provider: .openRouter, apiKey: key, model: args[2]))
        }
        print("mode=\(config?.model ?? "scripted")\nid\tvariant\tverdict\tsteps\tturns\treportedUSD\tcommands")
        var failures = 0
        for variant in 0..<(config == nil ? 5 : 1) {
            for task in tasks {
                if try await !check(task, variant: variant, config: config) { failures += 1 }
            }
        }
        if config == nil {
            var checks = 0
            for task in tasks {
                if let value = task.answer {
                    for reply in ["done", "done 1" + value, "done " + value + "0", "done " + value + ".5"] {
                        guard try await check(task, variant: 0, config: nil, fault: (task.steps.count, reply, "wrong-answer"))
                        else { throw Failure.brokenOracle }
                        checks += 1
                    }
                }
                for (i, step) in task.steps.enumerated() {
                    let wrong = (step.target + 1) % step.labels.count + 1
                    for (reply, verdict) in [("done", "premature"), ("activate #\(wrong)", "wrong-control"),
                                             (step.reply + "\nactivate #1", "stale-burst"),
                                             ("press cmd+w", "unsupported-or-missing")] {
                        guard try await check(task, variant: 0, config: nil, fault: (i, reply, verdict)) else {
                            print("Negative control failed: \(task.id) step \(i + 1) expected \(verdict)")
                            throw Failure.brokenOracle
                        }
                        checks += 1
                    }
                }
            }
            print("Rejected \(checks) injected errors")
        }
        return failures == 0
    }
}

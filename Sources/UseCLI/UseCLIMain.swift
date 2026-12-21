import AccessibilityCore
import ActionDSL
import CaptureCore
import CerebrasEngine
import Foundation
import InputCore
import MemoryStore

@main
struct UseCLI {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let cmd = args.first else {
            printUsage()
            return
        }

        switch cmd {
        case "realtime-check":
            do { if try await !RealtimeCheck.run(Array(args.dropFirst())) { exit(1) } }
            catch { print("Realtime check failed: \(error)"); exit(1) }

        case "harness-review":
            do {
                guard args.count == 2 || (args.count == 4 && args[2] == "--with" && SubscriptionCLI(rawValue: args[3]) != nil)
                else { printUsage(); exit(2) }
                let report = args[1] == "demo" ? HarnessReview.example :
                    try HarnessReview(file: URL(fileURLWithPath: args[1]))
                if args.count == 4, let reviewer = SubscriptionCLI(rawValue: args[3]) {
                    print(try await reviewer.review(report))
                } else { print(report.prompt) }
            } catch { print(error.localizedDescription); exit(1) }

        case "workflows":
            do { if try await !WorkflowCheck.run(Array(args.dropFirst())) { exit(1) } }
            catch { print("Workflow check failed: \(error)"); exit(1) }

        case "ocr-check":
            do { if try await !ModelCheck.checkOCR() { exit(1) } }
            catch { print("OCR check failed: \(error)"); exit(1) }

        case "parallel-check":
            do { if try await !ModelCheck.parallelCheck(Array(args.dropFirst())) { exit(1) } }
            catch EngineError.httpError(_, let code, _) { print("Provider returned HTTP \(code)"); exit(1) }
            catch { print("Parallel check failed: \(error.localizedDescription)"); exit(1) }

        case "model-check":
            do { try await ModelCheck.run(Array(args.dropFirst())) }
            catch { fputs("Model check failed: \(error.localizedDescription)\n", stderr); exit(1) }

        case "ax-page-check", "ax-page-fixture":
            do {
                if cmd == "ax-page-fixture" { try PageCheck.serve(simulate: args.last == "--simulate") }
                else if args.count == 3, args[1] == "--cli", let provider = ProviderPreset(rawValue: args[2]) {
                    try await LabRun.run(provider: provider)
                } else if args.count != 1 { printUsage(); exit(2) }
                else { try await PageCheck.run() }
            } catch { print("Page check failed: \(error)"); exit(1) }

        case "ax-check", "ax-fixture":
            let path = args.dropFirst().first ?? "Evals/desktop.json"
            do {
                let check = try DesktopCheck(path: path)
                if cmd == "ax-fixture" { check.serve() }
                else { try await check.run(path: path) }
            } catch { print("Desktop check failed: \(error)"); exit(1) }

        case "replay":
            let root = args.dropFirst().first.map { URL(fileURLWithPath: $0) } ??
                URL.applicationSupportDirectory.appendingPathComponent("Use/Traces")
            do { if try !TraceReplay.run(root) { exit(1) } }
            catch { fputs("Unable to read traces.\n", stderr); exit(1) }

        case "benchmark":
            let root = args.dropFirst().first.map { URL(fileURLWithPath: $0) } ??
                URL.applicationSupportDirectory.appendingPathComponent("Use/Traces")
            do { try TraceBenchmark.report(root) }
            catch { fputs("Trace benchmark failed: \(error.localizedDescription)\n", stderr); exit(1) }

        case "inspect":
            let ax = AXSnapshotter()
            let snap = ax.captureFrontmostSnapshot()
            print(String(format: "Captured AX tree in %.1f ms", snap.captureMs))
            print(snap.renderCompact(transform: nil, maxLines: 100))

        case "capture":
            let cap = ScreenCaptureManager()
            do {
                let frame = try await cap.captureFrame()
                let kb = Double(frame.jpegData.count) / 1024.0
                print(String(format: "Captured %dx%d JPEG (%.1f KB) | capture=%.1f ms encode=%.1f ms | %@", Int(frame.pictureSize.width), Int(frame.pictureSize.height), kb, frame.captureMs, frame.encodeMs, frame.displaySummary))
                await cap.stopStream()
            } catch {
                fputs("Capture error: \(error.localizedDescription)\n", stderr)
                exit(1)
            }

        case "permissions":
            print("Screen Recording: \(ScreenCaptureManager.hasScreenRecordingPermission() ? "GRANTED" : "MISSING")")
            print("Accessibility:    \(DesktopExecutor.hasAccessibilityPermission(prompt: false) ? "GRANTED" : "MISSING")")
            print("Secure Input:     \(AXSnapshotter.isSecureInputActive() ? "ACTIVE" : "inactive")")

        case "ping-cerebras":
            await ping(provider: .cerebras, modelOverride: args.dropFirst().first)

        case "ping-openrouter":
            await ping(provider: .openRouter, modelOverride: args.dropFirst().first)

        default:
            printUsage()
        }
    }

    static func ping(provider: ProviderPreset, modelOverride: String?) async {
        let key = ProcessInfo.processInfo.environment[provider.envVarName] ?? ""
        guard !key.isEmpty else {
            fputs("Set \(provider.envVarName) to test \(provider.displayName).\n", stderr)
            exit(1)
        }
        let cap = ScreenCaptureManager()
        do {
            let frame = try await cap.captureFrame()
            let cfg = EngineConfiguration(provider: provider, apiKey: key, model: modelOverride ?? provider.defaultModel, speedTier: .fastest)
            let engine = CerebrasEngine(configuration: cfg)
            engine.resetSession(pictureSize: frame.pictureSize, cursorSpeed: .fast, memoryPreamble: "")
            let res = try await engine.streamNextTurn(
                observationText: "Describe what app is open in one short status line: status \"...\" then done \"ok\"",
                frame: frame,
                reasoningEffort: .none,
                onTokenChunk: { print($0, terminator: ""); fflush(stdout) }
            )
            print(String(format: "\n--- %@ (%@) | TTFT: %.0f ms | Decode: %.0f ms | Tokens: in=%d (cached=%d) out=%d ---", provider.displayName, cfg.model, res.ttftMs, res.decodeMs, res.promptTokens, res.cachedTokens, res.completionTokens))
            await cap.stopStream()
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    static func printUsage() {
        print("""
        use-cli — Headless verification tool for Use (Skydive-class macOS agent)

        Commands:
          realtime-check --self-test | --fixtures NEW_DIRECTORY  Offline judge or synthetic JPEGs
          realtime-check MODEL invoice|correction|shortcut [--saved-key]   Billable synthetic audio test
          harness-review demo|TRACE.json [--with codex|claude]   Preview locally or request a CLI critique
          workflows FILE [--model MODEL [--saved-key] | --cli codex|claude [MODEL]]  Scripted or billable multi-turn benchmark
          ocr-check                   Score Vision OCR on generated screens
          parallel-check MODEL [--saved-key]  Verify parallel tool calls on fake UI and notes (billable)
          model-check COUNT MODEL...  Compare first clicks on generated screens via OpenRouter (billable, 1–50 cases per model)
          ax-page-check [--cli codex|claude]   Synthetic WebKit checks, optional subscription simulation
          ax-check [file.json]        Test local commands against a temporary native window
          replay [trace-folder]       Check streaming consistency offline on local traces
          benchmark [trace-folder]    Summarize local timings by model without network calls
          permissions                 Check Screen Recording, Accessibility, and Secure Input status
          inspect                     Capture & prune frontmost app AXUIElement tree (9-stage pipeline)
          capture                     Benchmark ScreenCaptureKit + HW JPEG encoding
          ping-cerebras [model]       Test a streaming turn against Cerebras (CEREBRAS_API_KEY)
          ping-openrouter [model]     Test a streaming turn against OpenRouter (OPENROUTER_API_KEY)
        """)
    }
}

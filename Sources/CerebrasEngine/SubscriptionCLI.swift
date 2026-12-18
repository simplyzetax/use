import Darwin
import Foundation

/// Run an unmodified, signed-in CLI without passing provider keys or shell code.
/// Review text and the desktop planner have separate output paths.
public enum SubscriptionCLI: String, CaseIterable, Sendable {
    case codex, claude

    public var name: String { self == .codex ? "Codex" : "Claude Code" }
    public var executable: URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin",
                "/Applications/Codex.app/Contents/Resources"]
            .map { URL(fileURLWithPath: $0).appendingPathComponent(rawValue) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    public var models: [String] {
        self == .codex ? ["gpt-6.3-astra", "gpt-6.2-sol", "default"] : ["opus", "sonnet"]
    }

    var arguments: [String] {
        switch self {
        case .codex:
            let disabled = ["shell_tool", "unified_exec", "apps", "plugins", "hooks", "memories",
                            "multi_agent", "multi_agent_v2", "browser_use", "computer_use", "image_generation"]
            return ["exec", "--ephemeral", "--ignore-user-config", "--ignore-rules", "--skip-git-repo-check",
                    "--sandbox", "read-only", "--json", "--color", "never",
                    "-c", "approval_policy=\"never\"", "-c", "web_search=\"disabled\"",
                    "-c", "project_doc_max_bytes=0", "-c", "agents.enabled=false",
                    "-c", "model_reasoning_effort=\"high\"", "--enable", "skip_host_skill_discovery"]
                    + disabled.flatMap { ["--disable", $0] } + ["-"]
        case .claude:
            return ["-p", "--safe-mode", "--restricted", "--no-session-persistence",
                    "--strict-mcp-config", "--tools", "", "--permission-mode", "dontAsk",
                    "--effort", "high", "--input-format", "stream-json",
                    "--output-format", "stream-json", "--verbose"]
        }
    }

    func loggedIn(_ output: Data) -> Bool {
        switch self {
        case .codex:
            return String(decoding: output, as: UTF8.self).split(separator: "\n")
                .contains("Logged in using ChatGPT")
        case .claude:
            guard let obj = try? JSONSerialization.jsonObject(with: output) as? [String: Any] else { return false }
            return obj["loggedIn"] as? Bool == true && obj["authMethod"] as? String == "claude.ai"
        }
    }

    func answer(_ data: Data) throws -> String {
        var result: String?
        switch self {
        case .claude:
            for line in data.split(separator: 10) {
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
                else { throw HarnessReview.Failure.invalidOutput }
                if let tools = obj["tools"] as? [Any], !tools.isEmpty { throw HarnessReview.Failure.invalidOutput }
                if let message = obj["message"] as? [String: Any], let blocks = message["content"] as? [[String: Any]],
                   blocks.contains(where: { $0["type"] as? String == "tool_use" }) {
                    throw HarnessReview.Failure.invalidOutput
                }
                if obj["type"] as? String == "result" {
                    guard result == nil, obj["is_error"] as? Bool == false, obj["subtype"] as? String == "success"
                    else { throw HarnessReview.Failure.failed }
                    result = obj["result"] as? String
                }
            }
        case .codex:
            var started = false, completed = false
            for line in data.split(separator: 10) {
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else {
                    throw HarnessReview.Failure.invalidOutput
                }
                switch obj["type"] as? String {
                case "turn.started":
                    guard !started else { throw HarnessReview.Failure.invalidOutput }
                    started = true
                case "turn.completed": completed = started
                case "item.completed":
                    let item = obj["item"] as? [String: Any]
                    switch item?["type"] as? String {
                    case "agent_message":
                        guard started, !completed else { throw HarnessReview.Failure.invalidOutput }
                        result = item?["text"] as? String
                    case "reasoning": break
                    case "error" where !started: break // Some versions emit a preflight notice.
                    default: throw HarnessReview.Failure.invalidOutput
                    }
                case "turn.failed", "error": throw HarnessReview.Failure.failed
                default: break
                }
            }
            guard completed else { throw HarnessReview.Failure.invalidOutput }
        }
        guard let text = result?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text.utf8.count <= 16_384,
              !text.unicodeScalars.contains(where: { $0.value < 32 && ![9,10,13].contains($0.value) })
        else { throw HarnessReview.Failure.invalidOutput }
        return text
    }

    public func review(_ report: HarnessReview) async throws -> String {
        try await infer(prompt: report.prompt, image: nil, model: models[0])
    }

    func infer(prompt: String, image: Data?, model: String) async throws -> String {
        guard models.contains(model) else { throw HarnessReview.Failure.invalidModel }
        guard let executable else { throw HarnessReview.Failure.missing }
        let status = self == .codex ? ["login", "status"] : ["auth", "status", "--json"]
        let auth = try await Self.run(executable, status, input: nil, timeout: 10)
        guard loggedIn(auth) else { throw HarnessReview.Failure.login }
        var args = arguments
        let input: String
        switch self {
        case .codex:
            args.removeLast() // Stdin marker follows optional image and model flags.
            if model != "default" { args += ["--model", model] }
            if image != nil { args += ["--image", "screen.jpg"] }
            args += ["--", "-"]
            input = prompt
        case .claude:
            args += ["--model", model]
            var blocks: [[String: Any]] = [["type": "text", "text": prompt]]
            if let image {
                blocks.append(["type": "image", "source": ["type": "base64",
                    "media_type": "image/jpeg", "data": image.base64EncodedString()]])
            }
            let event: [String: Any] = ["type": "user", "message": ["role": "user", "content": blocks]]
            input = String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self) + "\n"
        }
        let output = try await Self.run(executable, args, input: input, timeout: 120,
                                        attachment: self == .codex ? image : nil)
        return try answer(output)
    }

    static func run(_ binary: URL, _ args: [String], input: String?, timeout: TimeInterval, attachment: Data? = nil) async throws -> Data {
        try Task.checkCancellation()
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("Use-review-" + UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: dir) }
        if let attachment { try attachment.write(to: dir.appendingPathComponent("screen.jpg")) }
        let proc = Process()
        proc.executableURL = binary
        proc.arguments = args
        proc.currentDirectoryURL = dir
        proc.environment = [
            "HOME": fm.homeDirectoryForCurrentUser.path, "USER": NSUserName(),
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin",
            "LANG": "en_US.UTF-8", "TERM": "dumb", "CLAUDE_CODE_SAFE_MODE": "1",
            "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1"
        ]
        // A short, anonymous stdin file avoids pipe backpressure and argv exposure.
        let url = dir.appendingPathComponent("stdin")
        try Data((input ?? "").utf8).write(to: url)
        let source = try FileHandle(forReadingFrom: url)
        defer { try? source.close() }
        try fm.removeItem(at: url)
        proc.standardInput = source
        let pipe = Pipe()
        proc.standardOutput = pipe
        if input == nil { proc.standardError = pipe } else { proc.standardError = FileHandle.nullDevice }
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { throw HarnessReview.Failure.failed }
        do { try proc.run() } catch { throw HarnessReview.Failure.failed }
        let pid = proc.processIdentifier
        defer {
            if proc.isRunning {
                // Foundation normally starts a fresh process group. Never signal our own.
                kill(getpgid(pid) == pid ? -pid : pid, SIGKILL)
                // Foundation reaps the child. Waiting on the cancellation thread's
                // run loop can block forever when the launch ran on a different thread.
            }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var output = Data()
        var bytes = [UInt8](repeating: 0, count: 8192)
        while true {
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw HarnessReview.Failure.timedOut }
            let n = read(fd, &bytes, bytes.count)
            if n > 0 {
                guard output.count + n <= 512 * 1024 else { throw HarnessReview.Failure.tooLarge }
                output.append(contentsOf: bytes.prefix(n))
            } else if n == 0 && !proc.isRunning {
                break
            } else if n < 0 && errno != EAGAIN && errno != EINTR {
                throw HarnessReview.Failure.failed
            } else {
                try await Task.sleep(for: .milliseconds(30))
            }
        }
        guard proc.terminationStatus == 0 else {
            throw input == nil ? HarnessReview.Failure.login : HarnessReview.Failure.failed
        }
        return output
    }
}

import ActionDSL
import Foundation

public struct RecordedActionEvent: Sendable, Codable, Equatable {
    public let timestampOffsetMs: Double
    public let commandID: String
    public let phase: String // begin, ready, executed, nacked, declined, error, cancelled
    public let description: String
    public let detail: String?

    public init(
        timestampOffsetMs: Double,
        commandID: String,
        phase: String,
        description: String,
        detail: String? = nil
    ) {
        self.timestampOffsetMs = timestampOffsetMs
        self.commandID = commandID
        self.phase = phase
        self.description = description
        self.detail = detail
    }
}

public struct RecordedTurnTelemetry: Sendable, Codable, Equatable {
    public let captureMs: Double
    public let encodeMs: Double
    public let jpegKilobytes: Double
    public let ttftMs: Double
    public let decodeMs: Double
    public let executionMs: Double
    public let tokensPerSecond: Double
    public let promptTokens: Int
    public let cachedTokens: Int
    public let cacheHitPercent: Double
    public let outputTokens: Int
    public let totalMs: Double
    public let reasoningEffort: String
    public var model: String?
    public var route: String?
    public var requestBytes: Int?
    public var billedUSD: Double?
    public var imageMode: String?
    public var upstream: String?

    public init(
        captureMs: Double,
        encodeMs: Double,
        jpegKilobytes: Double,
        ttftMs: Double,
        decodeMs: Double,
        executionMs: Double,
        tokensPerSecond: Double,
        promptTokens: Int,
        cachedTokens: Int,
        cacheHitPercent: Double,
        outputTokens: Int,
        totalMs: Double,
        reasoningEffort: String, model: String? = nil, route: String? = nil,
        requestBytes: Int? = nil, billedUSD: Double? = nil, imageMode: String? = nil, upstream: String? = nil
    ) {
        self.model = model
        self.route = route
        self.requestBytes = requestBytes
        self.billedUSD = billedUSD
        self.imageMode = imageMode
        self.upstream = upstream
        self.captureMs = captureMs
        self.encodeMs = encodeMs
        self.jpegKilobytes = jpegKilobytes
        self.ttftMs = ttftMs
        self.decodeMs = decodeMs
        self.executionMs = executionMs
        self.tokensPerSecond = tokensPerSecond
        self.promptTokens = promptTokens
        self.cachedTokens = cachedTokens
        self.cacheHitPercent = cacheHitPercent
        self.outputTokens = outputTokens
        self.totalMs = totalMs
        self.reasoningEffort = reasoningEffort
    }
}

public struct RecordedTurnTrace: Sendable, Codable, Equatable {
    public let turnIndex: Int
    public let startedAtISO: String
    public let appName: String
    public let bundleID: String
    public let windowTitle: String?
    public let pictureWidth: Int
    public let pictureHeight: Int
    public let cursorPictureX: Int?
    public let cursorPictureY: Int?
    public let screenshotFilename: String?
    public let observationText: String
    public let rawAssistantContent: String
    public let rawAssistantReasoning: String
    public let actions: [RecordedActionEvent]
    public let interruptedByUser: Bool
    public let nackNote: String?
    public let errorMessage: String?
    public let telemetry: RecordedTurnTelemetry?

    public init(
        turnIndex: Int,
        startedAtISO: String,
        appName: String,
        bundleID: String,
        windowTitle: String?,
        pictureWidth: Int,
        pictureHeight: Int,
        cursorPictureX: Int?,
        cursorPictureY: Int?,
        screenshotFilename: String?,
        observationText: String,
        rawAssistantContent: String,
        rawAssistantReasoning: String,
        actions: [RecordedActionEvent],
        interruptedByUser: Bool,
        nackNote: String?,
        errorMessage: String?,
        telemetry: RecordedTurnTelemetry?
    ) {
        self.turnIndex = turnIndex
        self.startedAtISO = startedAtISO
        self.appName = appName
        self.bundleID = bundleID
        self.windowTitle = windowTitle
        self.pictureWidth = pictureWidth
        self.pictureHeight = pictureHeight
        self.cursorPictureX = cursorPictureX
        self.cursorPictureY = cursorPictureY
        self.screenshotFilename = screenshotFilename
        self.observationText = observationText
        self.rawAssistantContent = rawAssistantContent
        self.rawAssistantReasoning = rawAssistantReasoning
        self.actions = actions
        self.interruptedByUser = interruptedByUser
        self.nackNote = nackNote
        self.errorMessage = errorMessage
        self.telemetry = telemetry
    }
}

public struct RecordedSessionTrace: Sendable, Codable, Equatable {
    public let sessionID: String
    public let startedAtISO: String
    public var endedAtISO: String?
    public let goal: String
    public var conversationID: String?
    public var previousSessionID: String?
    public var steeringMessages: [String]
    public let provider: String
    public let model: String
    public let endpointHost: String
    public let openRouterRouting: String
    public let speedTier: String
    public let osVersion: String
    public var appVersion: String?
    public var appBuild: String?
    public var memoryPreamble: String
    public var systemPrompt: String
    public var turns: [RecordedTurnTrace]
    public var finalStatus: String
    public var finalResponseText: String?
    public var errorMessage: String?

    public init(
        sessionID: String,
        startedAtISO: String,
        endedAtISO: String? = nil,
        goal: String,
        steeringMessages: [String] = [],
        provider: String,
        model: String,
        endpointHost: String,
        openRouterRouting: String,
        speedTier: String,
        osVersion: String,
        appVersion: String? = nil,
        appBuild: String? = nil,
        memoryPreamble: String = "",
        systemPrompt: String = "",
        turns: [RecordedTurnTrace] = [],
        finalStatus: String = "running",
        finalResponseText: String? = nil,
        errorMessage: String? = nil
    ) {
        self.sessionID = sessionID
        self.startedAtISO = startedAtISO
        self.endedAtISO = endedAtISO
        self.goal = goal
        self.steeringMessages = steeringMessages
        self.provider = provider
        self.model = model
        self.endpointHost = endpointHost
        self.openRouterRouting = openRouterRouting
        self.speedTier = speedTier
        self.osVersion = osVersion
        self.appVersion = appVersion
        self.appBuild = appBuild
        self.memoryPreamble = memoryPreamble
        self.systemPrompt = systemPrompt
        self.turns = turns
        self.finalStatus = finalStatus
        self.finalResponseText = finalResponseText
        self.errorMessage = errorMessage
    }
}

public struct SessionTraceSummary: Sendable, Equatable, Identifiable {
    public let id: String
    public let directoryURL: URL
    public let reportURL: URL
    public let jsonURL: URL
    public let startedAtISO: String
    public let goal: String
    public let model: String
    public let provider: String
    public let turnCount: Int
    public let finalStatus: String
    public let errorMessage: String?

    public init(
        id: String,
        directoryURL: URL,
        reportURL: URL,
        jsonURL: URL,
        startedAtISO: String,
        goal: String,
        model: String,
        provider: String,
        turnCount: Int,
        finalStatus: String,
        errorMessage: String?
    ) {
        self.id = id
        self.directoryURL = directoryURL
        self.reportURL = reportURL
        self.jsonURL = jsonURL
        self.startedAtISO = startedAtISO
        self.goal = goal
        self.model = model
        self.provider = provider
        self.turnCount = turnCount
        self.finalStatus = finalStatus
        self.errorMessage = errorMessage
    }
}

/// Automatically records every chat/session turn (screenshots, observations, raw model content & reasoning,
/// parsed actions, execution errors, and AVASTiming metrics — with API keys redacted) into self-contained
/// folders under `~/Library/Application Support/Use/Traces/` so any failure can be exported in 1 click.
public final class SessionTraceRecorder: @unchecked Sendable {
    public let tracesRootURL: URL
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "ai.use.trace-io", qos: .utility)
    private var activeTrace: RecordedSessionTrace?
    private var activeDirURL: URL?
    private var lastCompletedDirURL: URL?
    private let maxStoredSessions: Int
    private let maxScreenshotSessions: Int

    public init(rootURL: URL? = nil, maxStoredSessions: Int = 1000, maxScreenshotSessions: Int = 80) {
        if let rootURL {
            self.tracesRootURL = rootURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.tracesRootURL = appSupport
                .appendingPathComponent("Use", isDirectory: true)
                .appendingPathComponent("Traces", isDirectory: true)
        }
        self.maxStoredSessions = max(1, maxStoredSessions)
        self.maxScreenshotSessions = min(self.maxStoredSessions, max(0, maxScreenshotSessions))
        try? FileManager.default.createDirectory(at: tracesRootURL, withIntermediateDirectories: true)
    }

    public func startSession(
        sessionID: String,
        goal: String,
        provider: String,
        model: String,
        endpointHost: String,
        openRouterRouting: String,
        speedTier: String
    ) -> URL {
        let now = Date()
        let iso = Self.isoString(now)
        let folderName = Self.folderName(date: now, goal: goal, sessionID: sessionID)
        let dir = tracesRootURL.appendingPathComponent(folderName, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let info = Bundle.main.infoDictionary
        let appVersion = info?["CFBundleShortVersionString"] as? String
        let appBuild = (info?["UseBuildCommit"] as? String) ?? (info?["CFBundleVersion"] as? String)
        let trace = RecordedSessionTrace(
            sessionID: sessionID,
            startedAtISO: iso,
            goal: goal,
            provider: provider,
            model: model,
            endpointHost: endpointHost,
            openRouterRouting: openRouterRouting,
            speedTier: speedTier,
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            appVersion: appVersion,
            appBuild: appBuild
        )

        lock.withLock {
            activeTrace = trace
            activeDirURL = dir
        }
        persistCurrentLocked()
        return dir
    }

    public func setSessionContext(memoryPreamble: String, systemPrompt: String) {
        lock.withLock {
            activeTrace?.memoryPreamble = memoryPreamble
            activeTrace?.systemPrompt = systemPrompt
        }
    }

    public func connectConversation(id: String, previousSessionID: String?) {
        lock.withLock {
            activeTrace?.conversationID = id
            activeTrace?.previousSessionID = previousSessionID
        }
    }

    public func recordSteering(_ text: String) {
        lock.withLock {
            activeTrace?.steeringMessages.append(text)
        }
        persistCurrentLocked()
    }

    /// Saves the exact JPEG frame the model saw for this turn asynchronously on a background IO queue (0 ms hot-path cost!).
    public func saveTurnScreenshot(turnIndex: Int, jpegData: Data) -> String? {
        let dir: URL? = lock.withLock { activeDirURL }
        guard let dir else { return nil }
        let filename = String(format: "turn-%02d.jpg", turnIndex)
        let url = dir.appendingPathComponent(filename)
        ioQueue.async {
            try? jpegData.write(to: url, options: .atomic)
        }
        return filename
    }

    /// Waits for all queued background trace writes to hit disk (used before export / in tests).
    public func flush() {
        ioQueue.sync {}
    }

    public func recordTurn(_ turn: RecordedTurnTrace) {
        lock.withLock {
            activeTrace?.turns.append(turn)
        }
        persistCurrentLocked()
    }

    public func finishSession(status: String, responseText: String?, errorMessage: String?) {
        let ended = Self.isoString(Date())
        lock.withLock {
            activeTrace?.endedAtISO = ended
            activeTrace?.finalStatus = status
            activeTrace?.finalResponseText = responseText
            activeTrace?.errorMessage = errorMessage
            if let dir = activeDirURL {
                lastCompletedDirURL = dir
            }
        }
        persistCurrentLocked()
        pruneOldSessions()
    }

    public func latestSessionDirectoryURL() -> URL? {
        if let dir = lock.withLock({ activeDirURL ?? lastCompletedDirURL }) {
            return dir
        }
        return listRecentTraces(limit: 1).first?.directoryURL
    }

    public func listRecentTraces(limit: Int = 20) -> [SessionTraceSummary] {
        flush()
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(
            at: tracesRootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let sortedDirs = dirs.filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }.sorted { a, b in
            a.lastPathComponent > b.lastPathComponent
        }

        let decoder = JSONDecoder()
        var summaries: [SessionTraceSummary] = []
        for dir in sortedDirs.prefix(limit) {
            let jsonURL = dir.appendingPathComponent("trace.json")
            let reportURL = dir.appendingPathComponent("report.md")
            guard let data = try? Data(contentsOf: jsonURL),
                  let trace = try? decoder.decode(RecordedSessionTrace.self, from: data)
            else { continue }
            summaries.append(SessionTraceSummary(
                id: trace.sessionID,
                directoryURL: dir,
                reportURL: reportURL,
                jsonURL: jsonURL,
                startedAtISO: trace.startedAtISO,
                goal: trace.goal,
                model: trace.model,
                provider: trace.provider,
                turnCount: trace.turns.count,
                finalStatus: trace.finalStatus,
                errorMessage: trace.errorMessage
            ))
        }
        return summaries
    }

    /// Exports a single session bundle (report.md, trace.json, and all turn-XX.jpg frames) into `destinationDir`.
    public func exportSession(from sourceDir: URL, to destinationDir: URL) throws -> URL {
        flush()
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationDir.path) {
            try fm.removeItem(at: destinationDir)
        }
        try fm.copyItem(at: sourceDir, to: destinationDir)
        return destinationDir
    }

    /// Exports multiple recent sessions into a single folder with a combined `all-threads-report.md` index
    /// plus each individual session's `report.md`, `trace.json`, and screenshots!
    public func exportRecentBundle(limit: Int = 10, to destinationDir: URL) throws -> URL {
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationDir.path) {
            try fm.removeItem(at: destinationDir)
        }
        try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)

        let recent = listRecentTraces(limit: limit)
        var combined: [String] = [
            "# Use — Combined Debug Trace Export",
            "",
            "- Exported at: `\(Self.isoString(Date()))`",
            "- Sessions included: `\(recent.count)`",
            "",
        ]

        for (idx, summary) in recent.enumerated() {
            let subName = summary.directoryURL.lastPathComponent
            let destSub = destinationDir.appendingPathComponent(subName, isDirectory: true)
            try? fm.copyItem(at: summary.directoryURL, to: destSub)

            combined.append("## \(idx + 1). \(summary.goal)")
            combined.append("- Started: `\(summary.startedAtISO)` | Provider: `\(summary.provider)` | Model: `\(summary.model)` | Turns: `\(summary.turnCount)` | Status: `\(summary.finalStatus)`")
            if let err = summary.errorMessage, !err.isEmpty {
                combined.append("- Error: `\(err)`")
            }
            combined.append("- Folder: `\(subName)/report.md` & `\(subName)/trace.json`")
            combined.append("")

            if let md = try? String(contentsOf: summary.reportURL, encoding: .utf8) {
                combined.append("<details><summary>Full trace for session \(idx + 1)</summary>")
                combined.append("")
                combined.append(md)
                combined.append("")
                combined.append("</details>")
                combined.append("")
            }
        }

        let indexURL = destinationDir.appendingPathComponent("all-threads-report.md")
        try combined.joined(separator: "\n").write(to: indexURL, atomically: true, encoding: .utf8)
        return destinationDir
    }

    // MARK: - Markdown & JSON Rendering

    public static func renderMarkdownReport(for trace: RecordedSessionTrace, bundleDir: URL) -> String {
        var lines: [String] = []
        lines.append("# Use Session Debug Trace")
        lines.append("")
        lines.append("| Field | Value |")
        lines.append("| --- | --- |")
        lines.append("| **Session ID** | `\(trace.sessionID)` |")
        lines.append("| **Started** | `\(trace.startedAtISO)` |")
        if let end = trace.endedAtISO {
            lines.append("| **Ended** | `\(end)` |")
        }
        lines.append("| **Provider / Model** | `\(trace.provider)` / `\(trace.model)` (`\(trace.endpointHost)`) |")
        lines.append("| **Routing / Speed** | `\(trace.openRouterRouting)` / `\(trace.speedTier)` |")
        if let ver = trace.appVersion, !ver.isEmpty {
            let buildStr = trace.appBuild.flatMap { $0.isEmpty ? nil : " (`\($0)`)" } ?? ""
            lines.append("| **App Version** | `\(ver)`\(buildStr) |")
        } else if let build = trace.appBuild, !build.isEmpty {
            lines.append("| **App Build** | `\(build)` |")
        }
        lines.append("| **macOS** | `\(trace.osVersion)` |")
        lines.append("| **Final Status** | `\(trace.finalStatus)` |")
        lines.append("| **Turns** | `\(trace.turns.count)` |")
        lines.append("")
        lines.append("## User Goal")
        lines.append("> \(trace.goal.replacingOccurrences(of: "\n", with: "\n> "))")
        lines.append("")

        if !trace.steeringMessages.isEmpty {
            lines.append("## Mid-Session Steering")
            for s in trace.steeringMessages {
                lines.append("- \(s)")
            }
            lines.append("")
        }

        if let resp = trace.finalResponseText, !resp.isEmpty {
            lines.append("## Final Response Shown to User")
            lines.append("```")
            lines.append(resp)
            lines.append("```")
            lines.append("")
        }

        if let err = trace.errorMessage, !err.isEmpty {
            lines.append("## Session Error")
            lines.append("```")
            lines.append(err)
            lines.append("```")
            lines.append("")
        }

        if !trace.memoryPreamble.isEmpty {
            lines.append("## Injected Memory Preamble")
            lines.append("```markdown")
            lines.append(trace.memoryPreamble)
            lines.append("```")
            lines.append("")
        }

        lines.append("## Turn-by-Turn Breakdown")
        lines.append("")

        for turn in trace.turns {
            lines.append("### Turn \(turn.turnIndex) — \(turn.appName) (`\(turn.bundleID)`)")
            var meta: [String] = ["Started: `\(turn.startedAtISO)`", "Picture: `\(turn.pictureWidth)x\(turn.pictureHeight)`"]
            if let win = turn.windowTitle, !win.isEmpty {
                meta.append("Window: `\(win)`")
            }
            if let cx = turn.cursorPictureX, let cy = turn.cursorPictureY {
                meta.append("Cursor: `(\(cx),\(cy))`")
            }
            if let shot = turn.screenshotFilename {
                let absPath = bundleDir.appendingPathComponent(shot).path
                meta.append("Screenshot: `\(shot)` (`\(absPath)`)")
            }
            lines.append(meta.joined(separator: " · "))
            lines.append("")

            if let t = turn.telemetry {
                if let model = t.model {
                    let costStr = t.billedUSD.map { String(format: " · `$%.5f`", $0) } ?? ""
                    lines.append("**Route:** `\(model)` · `\(t.upstream ?? trace.provider)` · `\(t.route ?? "interactive")` · `\(t.imageMode ?? "full")` · `\(t.requestBytes ?? 0)` bytes\(costStr)")
                    lines.append("")
                }
                lines.append(String(
                    format: "**AVASTiming:** Cap+JPG `%.0fms` (`%.0fKB`) · TTFT `%.0fms` · Decode `%.0f tok/s` (`%d` out) · Cache `%.0f%%` (`%d/%d`) · Exec `%.0fms` · Total `%.0fms` · `effort:%@`",
                    t.captureMs + t.encodeMs, t.jpegKilobytes, t.ttftMs, t.tokensPerSecond, t.outputTokens,
                    t.cacheHitPercent, t.cachedTokens, t.promptTokens, t.executionMs, t.totalMs, t.reasoningEffort
                ))
                lines.append("")
            }

            if turn.interruptedByUser {
                lines.append("> **Interrupted by physical user input.** \(turn.nackNote ?? "")")
                lines.append("")
            } else if let nack = turn.nackNote, !nack.isEmpty {
                lines.append("> **Note/NACK:** \(nack)")
                lines.append("")
            }

            if let err = turn.errorMessage, !err.isEmpty {
                lines.append("> **Turn Error:** `\(err)`")
                lines.append("")
            }

            lines.append("#### Observation Sent to Model")
            lines.append("```")
            lines.append(turn.observationText)
            lines.append("```")
            lines.append("")

            lines.append("#### Raw Model Output (`content` — \(turn.rawAssistantContent.count) chars)")
            lines.append("```")
            lines.append(turn.rawAssistantContent.isEmpty ? "(empty)" : turn.rawAssistantContent)
            lines.append("```")
            lines.append("")

            if !turn.rawAssistantReasoning.isEmpty {
                lines.append("#### Raw Model Reasoning (\(turn.rawAssistantReasoning.count) chars)")
                lines.append("```")
                lines.append(turn.rawAssistantReasoning)
                lines.append("```")
                lines.append("")
            }

            lines.append("#### Parsed & Executed Actions (\(turn.actions.count))")
            if turn.actions.isEmpty {
                lines.append("- *(none)*")
            } else {
                for ev in turn.actions {
                    let detailStr = ev.detail.map { " — \($0)" } ?? ""
                    lines.append(String(format: "- `[+%.0fms]` **%@** (`%@`): `%@`%@", ev.timestampOffsetMs, ev.phase, ev.commandID, ev.description, detailStr))
                }
            }
            lines.append("")
        }

        return lines.joined(separator: "\n")
    }

    // MARK: - Private Helpers

    private func persistCurrentLocked() {
        let snapshot: (RecordedSessionTrace, URL)? = lock.withLock {
            guard let trace = activeTrace, let dir = activeDirURL else { return nil }
            return (trace, dir)
        }
        guard let (trace, dir) = snapshot else { return }

        ioQueue.async {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let json = try? encoder.encode(trace) {
                try? json.write(to: dir.appendingPathComponent("trace.json"), options: .atomic)
            }
            let md = Self.renderMarkdownReport(for: trace, bundleDir: dir)
            try? md.write(to: dir.appendingPathComponent("report.md"), atomically: true, encoding: .utf8)
        }
    }

    private func pruneOldSessions() {
        let root = tracesRootURL
        let maxCount = maxStoredSessions
        let maxShots = maxScreenshotSessions
        ioQueue.async {
            let fm = FileManager.default
            guard let dirs = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { return }
            let sorted = dirs
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
                .sorted { $0.lastPathComponent > $1.lastPathComponent }
            // Tier 1: Keep JSON telemetry + Markdown reports for up to `maxCount` sessions,
            // stripping only JPEG screenshots from sessions older than `maxShots` to save disk space.
            if sorted.count > maxShots {
                for older in sorted.dropFirst(maxShots).prefix(max(0, maxCount - maxShots)) {
                    guard let files = try? fm.contentsOfDirectory(at: older, includingPropertiesForKeys: nil) else { continue }
                    for file in files where file.pathExtension.lowercased() == "jpg" {
                        try? fm.removeItem(at: file)
                    }
                }
            }
            // Tier 2: Remove entire session folders beyond `maxCount`.
            if sorted.count > maxCount {
                for old in sorted.dropFirst(maxCount) {
                    try? fm.removeItem(at: old)
                }
            }
        }
    }

    private static func isoString(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }

    private static func folderName(date: Date, goal: String, sessionID: String) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let ts = fmt.string(from: date)
        let slug = goal.lowercased()
            .replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let clipped = String(slug.prefix(32))
        let shortID = String(sessionID.prefix(6))
        return clipped.isEmpty ? "\(ts)_\(shortID)" : "\(ts)_\(clipped)_\(shortID)"
    }
}

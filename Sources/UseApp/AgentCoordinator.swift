import AccessibilityCore
import ActionDSL
import AppKit
import CaptureCore
import CerebrasEngine
import Foundation
import InputCore
import MemoryStore
import OverlayUI
import VoiceCore

/// Central real-time orchestrator connecting:
/// ScreenCaptureKit -> Cerebras `inkling-2-small` SSE -> StreamingCommandParser (begin/delta/ready/cancelled)
/// -> SafetyGuardrails -> Tagged CGEvent DesktopExecutor + PhysicalInputMonitor + AXSnapshotter + SQLite VFS + OverlayUI.
@MainActor
public final class AgentCoordinator {
    public let capture: ScreenCaptureManager
    public let executor: DesktopExecutor
    public let inputMonitor: PhysicalInputMonitor
    public let axSnapshotter: AXSnapshotter
    public let memoryStore: SQLiteMemoryStore
    public let traceRecorder: SessionTraceRecorder
    public let engine: CerebrasEngine
    public let voice: VoiceController
    public let overlayController: ScreenOverlayController
    public let composerModel: ComposerViewModel

    private let lock = NSLock()
    private var previousFrontmostApp: NSRunningApplication?

    public func rememberTargetApp(_ app: NSRunningApplication?) {
        guard let app, app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        previousFrontmostApp = app
    }

    /// Returns keyboard/window focus back to the user's app before executing any actions (matching Skydive's "returning focus to the task").
    public func returnFocusToTargetApp() async {
        // Because our floating composer is a `.nonactivatingPanel`, the user's real app (e.g. Search)
        // is often STILL `NSWorkspace.shared.frontmostApplication` when they click in & press Enter!
        let myPID = ProcessInfo.processInfo.processIdentifier
        if let currentFront = NSWorkspace.shared.frontmostApplication,
           currentFront.processIdentifier != myPID
        {
            previousFrontmostApp = currentFront
        }

        // Release key focus from our floating panel without hiding it
        if let keyWin = NSApp.keyWindow {
            keyWin.resignKey()
        }

        if let app = previousFrontmostApp, !app.isTerminated {
            app.activate()
            try? await Task.sleep(nanoseconds: 70_000_000)
        }
    }
    private var runTask: Task<Void, Never>?
    private var activeGoal: String = ""
    private var recentSummaryLines: [String] = []
    private var sessionSteeringHistory: [String] = []
    private var consecutiveFailures: Int = 0
    private var pendingSteering: [String] = []
    private var pendingInspectionText: String?
    private var pendingVFSOutput: String?
    private var pendingNackNote: String?
    public var autoLearnEnabled: Bool = true

    public init(
        engineConfig: EngineConfiguration,
        composerModel: ComposerViewModel,
        overlayController: ScreenOverlayController,
        voice: VoiceController
    ) throws {
        self.capture = ScreenCaptureManager()
        self.executor = DesktopExecutor(cursorSpeed: engineConfig.speedTier.defaultCursorSpeed)
        self.inputMonitor = PhysicalInputMonitor()
        self.axSnapshotter = AXSnapshotter()
        self.memoryStore = try SQLiteMemoryStore()
        self.traceRecorder = SessionTraceRecorder()
        self.engine = CerebrasEngine(configuration: engineConfig)
        self.voice = voice
        self.overlayController = overlayController
        self.composerModel = composerModel

        wireCallbacks()
    }

    private func wireCallbacks() {
        // Animate custom Skydive-style agent cursor & click ripples on the transparent overlay
        executor.onCursorMoved = { [weak self] desktopPt in
            Task { @MainActor [weak self] in
                self?.overlayController.model.updateAgentCursor(to: desktopPt)
            }
        }
        executor.onClickRipple = { [weak self] desktopPt, button in
            Task { @MainActor [weak self] in
                self?.overlayController.model.showRipple(at: desktopPt, button: button)
            }
        }
        overlayController.onDrawingsChanged = { [weak self] count in
            self?.composerModel.drawingCount = count
        }

        // Instant human takeover when physical mouse/keyboard input is detected
        inputMonitor.onInterruption = { [weak self] activity, _ in
            guard let self else { return }
            self.executor.releaseAllHeldInputs()
            Task { @MainActor [weak self] in
                guard let self, self.composerModel.isRunning else { return }
                self.overlayController.cursorHider.restoreForUser()
                self.pendingNackNote = "User physically intervened (\(activity.rawValue)). Waiting for fresh frame after quiet period."
                self.composerModel.orbState = .paused
                self.composerModel.statusText = "Paused — you have control (\(activity.rawValue))"
                self.overlayController.model.agentStatusTag = "Paused (user)"
            }
        }

        // Double-Escape emergency kill
        inputMonitor.onEmergencyDoubleEscape = { [weak self] in
            Task { @MainActor [weak self] in
                self?.stopSession(reason: "Stopped (Escape pressed twice)")
            }
        }

        // Voice barge-in & live spoken steering
        voice.onBargeInDetected = { [weak self] in
            guard let self, self.composerModel.isRunning else { return }
            self.inputMonitor.recordExternalInterruption(.keyboard, quietMs: 500)
            self.composerModel.orbState = .listening
            self.composerModel.statusText = "Listening to your steering…"
        }
        voice.onFinalUtterance = { [weak self] utterance in
            guard let self else { return }
            let lower = utterance.lowercased()
            if lower == "stop" || lower == "cancel" || lower == "stop everything" {
                self.stopSession(reason: "Stopped by voice")
                return
            }
            self.submitPromptOrSteer(utterance)
        }
    }

    /// Pre-warms HTTP/2 TLS + ScreenCaptureKit stream when user presses Ctrl+Space.
    public func prepareOnComposerOpen() {
        engine.prewarmConnection()
        Task {
            try? await capture.ensureWarmStream()
        }
    }

    public func updateConfiguration(_ config: EngineConfiguration, showTimingHUD: Bool, autoLearnEnabled: Bool? = nil) {
        engine.configuration = config
        executor.cursorSpeed = config.speedTier.defaultCursorSpeed
        composerModel.speedTier = config.speedTier
        composerModel.showTimingHUD = showTimingHUD
        if let autoLearnEnabled {
            self.autoLearnEnabled = autoLearnEnabled
        }
    }

    public func submitPromptOrSteer(_ text: String) {
        if composerModel.isRunning {
            // Live mid-session steering!
            pendingSteering.append(text)
            sessionSteeringHistory.append(text)
            traceRecorder.recordSteering(text)
            engine.appendUserSteeringText(text)
            composerModel.pushActionLog("Steer: \(text)")
            composerModel.statusText = "Steering: \(text)"
            return
        }

        activeGoal = text
        recentSummaryLines = []
        sessionSteeringHistory = []
        consecutiveFailures = 0
        pendingSteering = []
        pendingInspectionText = nil
        pendingVFSOutput = nil
        pendingNackNote = nil

        composerModel.isRunning = true
        composerModel.errorBanner = nil
        composerModel.responseText = nil
        composerModel.orbState = .thinking
        composerModel.statusText = "Starting…"
        composerModel.pushActionLog("Goal: \(text)")

        overlayController.showOverlay()
        overlayController.model.updateAgentCursor(to: executor.currentPointerLocation())
        overlayController.setAgentCursorVisible(true)
        overlayController.model.agentStatusTag = "Starting…"
        inputMonitor.start()

        runTask?.cancel()
        runTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // Return focus to the user's app immediately so shortcuts, typing, and AX inspect hit their app, not Use.app!
            await self.returnFocusToTargetApp()
            await self.runReflexLoop(initialGoal: text)
        }
    }

    public func stopSession(reason: String = "Stopped") {
        runTask?.cancel()
        runTask = nil
        executor.releaseAllHeldInputs()
        overlayController.model.resolveConfirmation(approved: false)
        overlayController.hideConfirmationPanel()
        overlayController.setAgentCursorVisible(false)
        overlayController.model.agentStatusTag = nil
        composerModel.isRunning = false
        composerModel.orbState = .idle
        composerModel.statusText = reason
        inputMonitor.stop()
    }

    // MARK: - Core Skydive-Style Streaming Reflex Loop

    private func runReflexLoop(initialGoal: String) async {
        let sessionID = UUID().uuidString
        let safety = SafetyGuardrails()
        let maxTurns = 45
        var isFirstTurn = true
        var sessionTaskID: Int64?
        var sessionAppName = "Desktop"
        var sessionBundleID = "unknown"
        var sessionRecorded = false
        var finalTraceStatus = "stopped"
        var finalTraceResponse: String?
        var finalTraceError: String?
        var forceNoReasoningNextTurn = false

        _ = traceRecorder.startSession(
            sessionID: sessionID,
            goal: initialGoal,
            provider: engine.configuration.provider.rawValue,
            model: engine.configuration.model,
            endpointHost: engine.configuration.endpointURL.host ?? engine.configuration.endpointURL.absoluteString,
            openRouterRouting: engine.configuration.openRouterRouting.rawValue,
            speedTier: engine.configuration.speedTier.rawValue
        )

        defer {
            traceRecorder.finishSession(
                status: finalTraceStatus,
                responseText: finalTraceResponse,
                errorMessage: finalTraceError
            )
            executor.releaseAllHeldInputs()
            overlayController.setAgentCursorVisible(false)
            overlayController.model.agentStatusTag = nil
            composerModel.isRunning = false
            if composerModel.orbState != .error {
                composerModel.orbState = .idle
            }
            inputMonitor.stop()
        }

        do {
            for turn in 1...maxTurns {
                try Task.checkCancellation()

                // 1. Respect human physical quiet periods before capturing
                await inputMonitor.waitUntilQuiet()
                try Task.checkCancellation()

                // 2. Capture fresh screen frame + AXUIElement interactive hitboxes IN PARALLEL (saves ~15-30 ms/turn!)
                composerModel.orbState = .thinking
                let revAtCapture = inputMonitor.currentRevision()
                let targetApp = activeTargetApp()
                let snapshotter = axSnapshotter
                async let frameTask = capture.captureFrame()
                let axSnap = await Task.detached(priority: .userInitiated) {
                    snapshotter.captureSnapshot(for: targetApp)
                }.value
                let frame = try await frameTask
                overlayController.model.activeTransform = frame.transform

                if isFirstTurn {
                    sessionAppName = axSnap.appName
                    sessionBundleID = axSnap.bundleID ?? "unknown"
                    sessionTaskID = memoryStore.beginTask(
                        title: String(initialGoal.prefix(80)),
                        request: initialGoal,
                        appBundleID: sessionBundleID
                    )
                }

                let memoryPreamble = memoryStore.buildMemoryPreamble(
                    forApp: axSnap.appName,
                    bundleID: axSnap.bundleID,
                    goal: activeGoal
                )
                if isFirstTurn {
                    engine.resetSession(
                        pictureSize: frame.pictureSize,
                        cursorSpeed: executor.cursorSpeed,
                        memoryPreamble: memoryPreamble
                    )
                    traceRecorder.setSessionContext(
                        memoryPreamble: memoryPreamble,
                        systemPrompt: SystemPromptBuilder.build(
                            pictureSize: frame.pictureSize,
                            cursorSpeed: executor.cursorSpeed,
                            memoryPreamble: memoryPreamble,
                            customInstructions: engine.configuration.customInstructions,
                            usesNativeDesktopTool: engine.configuration.usesNativeDesktopTool
                        )
                    )
                } else {
                    _ = engine.rolloverIfNeeded(
                        userGoal: activeGoal,
                        recentSummary: recentSummaryLines.suffix(8).joined(separator: "\n"),
                        pictureSize: frame.pictureSize,
                        cursorSpeed: executor.cursorSpeed,
                        memoryPreamble: memoryPreamble
                    )
                }

                let screenshotFile = traceRecorder.saveTurnScreenshot(turnIndex: turn, jpegData: frame.jpegData)
                let turnStartISO = ISO8601DateFormatter().string(from: Date())
                let compactAX = axSnap.renderInteractiveSummary(transform: frame.transform, maxElements: 48)
                let activeDrawings = overlayController.model.renderActiveDrawingsSummary()
                let obsText = buildObservationText(
                    isFirstTurn: isFirstTurn,
                    goal: initialGoal,
                    frame: frame,
                    frontAppName: axSnap.appName,
                    frontBundleID: axSnap.bundleID ?? "unknown",
                    windowTitle: axSnap.windowTitle,
                    compactAX: compactAX,
                    activeDrawings: activeDrawings
                )
                isFirstTurn = false

                // 4. Adaptive reasoning_effort:
                // - Native tool-calling reasoning models (e.g. Cerebras `inkling-2-small`) use `.low` + `reasoning_format: "parsed"`
                //   + `desktop_actions` tool (~25 thinking tokens / ~15ms, ~90% prompt cache hit) because `effort:none` leaks monologue.
                // - Plain-text DSL models use `speedTier`'s configured effort (`.none` on Fastest).
                let effort: ReasoningEffort
                if engine.configuration.usesNativeDesktopTool {
                    effort = consecutiveFailures >= 2 ? .medium : .low
                } else if forceNoReasoningNextTurn {
                    effort = .none
                    forceNoReasoningNextTurn = false
                } else if turn == 1 {
                    effort = engine.configuration.speedTier.planningReasoningEffort
                } else if consecutiveFailures >= 2 {
                    effort = engine.configuration.provider == .cerebras ? .none : .medium
                } else if consecutiveFailures == 1 {
                    effort = engine.configuration.provider == .cerebras ? .none : .low
                } else {
                    effort = engine.configuration.speedTier.reflexReasoningEffort
                }

                // 5. Stream Cerebras SSE -> Live ActionDSL Parser -> Speculative Execution!
                let parser = StreamingCommandParser()
                let (updateStream, updateCont) = AsyncStream.makeStream(of: StreamingCommandUpdate.self)

                let streamTask = Task { () -> TurnStreamResult in
                    defer { updateCont.finish() }
                    let res = try await self.engine.streamNextTurn(
                        observationText: obsText,
                        frame: frame,
                        reasoningEffort: effort,
                        onTokenChunk: { chunk in
                            for upd in parser.feed(chunk) {
                                updateCont.yield(upd)
                            }
                        }
                    )
                    for upd in parser.finish() {
                        updateCont.yield(upd)
                    }
                    return res
                }
                defer { streamTask.cancel() }

                let tExecStart = ProcessInfo.processInfo.systemUptime
                var finishedGoalSummary: String?
                var lastStatusMessage: String?
                var didExecuteOSAction = false
                var didExplicitWait = false
                var sawAnyAction = false
                var interruptedMidBurst = false
                var streamedTextCommandIDs: Set<String> = []
                var streamedDoneCommandIDs: Set<String> = []
                var streamedDoneBuffer: String = ""
                var turnFailed = false
                var turnActionEvents: [RecordedActionEvent] = []
                var turnErrorMsg: String?

                func logActionEvent(_ cmdID: String, phase: String, desc: String, detail: String? = nil) {
                    let offsetMs = (ProcessInfo.processInfo.systemUptime - tExecStart) * 1000.0
                    turnActionEvents.append(RecordedActionEvent(
                        timestampOffsetMs: offsetMs,
                        commandID: cmdID,
                        phase: phase,
                        description: desc,
                        detail: detail
                    ))
                }

                for await update in updateStream {
                    try Task.checkCancellation()

                    switch update.operation {
                    case .begin(let cmdType):
                        logActionEvent(update.commandID, phase: "begin", desc: cmdType)
                        if cmdType == "text" {
                            if inputMonitor.isActionStale(capturedAtMonotonic: frame.monotonicSeconds, startedAtRevision: revAtCapture) {
                                interruptedMidBurst = true
                                streamTask.cancel()
                                executor.releaseAllHeldInputs()
                                pendingNackNote = "Skipped typing: user intervened."
                                logActionEvent(update.commandID, phase: "nacked", desc: "text", detail: pendingNackNote)
                                break
                            }
                            let secure = AXSnapshotter.isSecureInputActive()
                            if !secure {
                                streamedTextCommandIDs.insert(update.commandID)
                                composerModel.orbState = .acting
                                composerModel.statusText = "Typing…"
                                overlayController.model.agentStatusTag = "Typing…"
                            }
                        } else if cmdType == "done" {
                            streamedDoneCommandIDs.insert(update.commandID)
                            streamedDoneBuffer = ""
                            composerModel.statusText = "Replying…"
                        }

                    case let .delta(appendText):
                        if streamedTextCommandIDs.contains(update.commandID) {
                            sawAnyAction = true
                            didExecuteOSAction = true
                            do {
                                try await executor.typeChunk(appendText, isCancelled: { [weak self] in
                                    guard let self else { return true }
                                    return self.inputMonitor.isActionStale(capturedAtMonotonic: frame.monotonicSeconds, startedAtRevision: revAtCapture)
                                })
                            } catch InputExecutionError.interruptedByUser {
                                interruptedMidBurst = true
                                streamTask.cancel()
                                executor.releaseAllHeldInputs()
                                pendingNackNote = "Paused typing: user intervened."
                                logActionEvent(update.commandID, phase: "nacked", desc: "text delta", detail: pendingNackNote)
                            }
                        } else if streamedDoneCommandIDs.contains(update.commandID) {
                            streamedDoneBuffer += appendText
                            let display = streamedDoneBuffer.replacingOccurrences(of: "\\n", with: "\n")
                            if !display.isEmpty {
                                composerModel.responseText = display
                            }
                        }

                    case let .previewDrawing(spec):
                        // Optimistic live ink rendering while the stroke is still decoding!
                        overlayController.showOverlay()
                        overlayController.model.addDrawing(spec, transform: frame.transform)
                        composerModel.drawingCount = overlayController.logicalDrawingGroupCount

                    case let .prefetchCursor(picPt):
                        // Speculative pointer pre-flight while the rest of `move`/`click` is still streaming!
                        if !inputMonitor.isActionStale(capturedAtMonotonic: frame.monotonicSeconds, startedAtRevision: revAtCapture),
                           case let .desktopPoint(desktopPt, _) = frame.transform.resolve(picturePoint: picPt)
                        {
                            overlayController.setAgentCursorVisible(true)
                            try? await executor.move(to: desktopPt, isCancelled: { [weak self] in
                                guard let self else { return true }
                                return self.inputMonitor.isActionStale(capturedAtMonotonic: frame.monotonicSeconds, startedAtRevision: revAtCapture)
                            })
                        }

                    case let .ready(action):
                        sawAnyAction = true
                        logActionEvent(update.commandID, phase: "ready", desc: action.shortDescription)
                        // Avoid re-typing text that was already streamed character-by-character
                        if case .text = action, streamedTextCommandIDs.contains(update.commandID) {
                            recentSummaryLines.append(action.shortDescription)
                            composerModel.pushActionLog(action.shortDescription)
                            logActionEvent(update.commandID, phase: "executed", desc: action.shortDescription, detail: "streamed live")
                            continue
                        }

                        // Only physical OS input actions are fenced by human mouse/keyboard movement.
                        // Drawings, cards, status updates, inspect, and `done` answers never fight the user!
                        if requiresOSInputControl(action),
                           inputMonitor.isActionStale(capturedAtMonotonic: frame.monotonicSeconds, startedAtRevision: revAtCapture)
                        {
                            interruptedMidBurst = true
                            streamTask.cancel()
                            executor.releaseAllHeldInputs()
                            pendingNackNote = "Skipped \(action.shortDescription): user intervened."
                            logActionEvent(update.commandID, phase: "nacked", desc: action.shortDescription, detail: pendingNackNote)
                            break
                        }

                        // Deterministic <1 ms safety guardrail check
                        let front = NSWorkspace.shared.frontmostApplication
                        let guardCtx = SafetyGuardrails.Context(
                            frontmostBundleID: front?.bundleIdentifier,
                            frontmostAppName: front?.localizedName,
                            isSecureInputActive: AXSnapshotter.isSecureInputActive(),
                            strictMode: engine.configuration.speedTier == .careful
                        )
                        let assessment = safety.evaluate(action, context: guardCtx)
                        if case let .requireConfirmation(reason, durationMs) = assessment.decision {
                            let pt = confirmDesktopPoint(for: action, transform: frame.transform)
                            composerModel.orbState = .paused
                            composerModel.statusText = "Confirm: \(reason)"
                            let pending = PendingConfirmation(point: pt, reason: reason, durationMs: durationMs)
                            overlayController.presentConfirmationPanel(for: pending)
                            let approved = await overlayController.model.requestConfirmation(at: pt, reason: reason, durationMs: durationMs)
                            overlayController.hideConfirmationPanel()
                            if !approved {
                                pendingNackNote = "User declined action: \(action.shortDescription) (\(reason))."
                                logActionEvent(update.commandID, phase: "declined", desc: action.shortDescription, detail: reason)
                                break
                            }
                        }

                        composerModel.orbState = .acting
                        composerModel.statusText = action.shortDescription
                        overlayController.model.agentStatusTag = action.shortDescription
                        if case let .status(msg) = action {
                            lastStatusMessage = msg
                        }
                        composerModel.pushActionLog(action.shortDescription)
                        recentSummaryLines.append(action.shortDescription)

                        // Only hide system cursor when taking over OS pointer/keyboard
                        if requiresOSInputControl(action) {
                            overlayController.setAgentCursorVisible(true)
                        }

                        do {
                            if case .wait = action { didExplicitWait = true }
                            if case .sleep = action { didExplicitWait = true }
                            let outcome = try await executeAction(
                                action,
                                frame: frame,
                                revAtCapture: revAtCapture
                            )
                            logActionEvent(update.commandID, phase: "executed", desc: action.shortDescription)
                            switch outcome {
                            case .continued(let mutatedOS):
                                if mutatedOS { didExecuteOSAction = true }
                            case .done(let summary):
                                finishedGoalSummary = summary
                            case .stopped(let reason):
                                finishedGoalSummary = reason
                            }
                        } catch InputExecutionError.interruptedByUser {
                            interruptedMidBurst = true
                            streamTask.cancel()
                            executor.releaseAllHeldInputs()
                            pendingNackNote = "Paused \(action.shortDescription): user intervened."
                            logActionEvent(update.commandID, phase: "nacked", desc: action.shortDescription, detail: pendingNackNote)
                        } catch {
                            turnErrorMsg = error.localizedDescription
                            logActionEvent(update.commandID, phase: "error", desc: action.shortDescription, detail: error.localizedDescription)
                            throw error
                        }

                    case let .cancelled(reason):
                        logActionEvent(update.commandID, phase: "cancelled", desc: reason)
                        executor.releaseAllHeldInputs()
                    }

                    if finishedGoalSummary != nil || interruptedMidBurst {
                        break
                    }
                }

                // AsyncStream exits cleanly (returning nil) when `runTask` is cancelled (e.g. user clicked Stop!),
                // so check cancellation BEFORE awaiting `streamTask` or treating output as a finished answer!
                if Task.isCancelled {
                    streamTask.cancel()
                    throw CancellationError()
                }

                // If interrupted mid-burst, swallow the expected stream cancellation and cleanly
                // loop to wait for quiet period + capture a fresh post-human screenshot!
                if interruptedMidBurst {
                    let partial = try? await streamTask.value
                    traceRecorder.recordTurn(RecordedTurnTrace(
                        turnIndex: turn,
                        startedAtISO: turnStartISO,
                        appName: axSnap.appName,
                        bundleID: axSnap.bundleID ?? "unknown",
                        windowTitle: axSnap.windowTitle,
                        pictureWidth: Int(frame.pictureSize.width),
                        pictureHeight: Int(frame.pictureSize.height),
                        cursorPictureX: frame.cursorPicturePoint.map { Int($0.x) },
                        cursorPictureY: frame.cursorPicturePoint.map { Int($0.y) },
                        screenshotFilename: screenshotFile,
                        observationText: obsText,
                        rawAssistantContent: partial?.rawAssistantText ?? "",
                        rawAssistantReasoning: partial?.reasoningText ?? "",
                        actions: turnActionEvents,
                        interruptedByUser: true,
                        nackNote: pendingNackNote,
                        errorMessage: turnErrorMsg,
                        telemetry: nil
                    ))
                    continue
                }

                let streamResult: TurnStreamResult
                do {
                    streamResult = try await streamTask.value
                } catch let urlErr as URLError where urlErr.code == .cancelled {
                    finalTraceStatus = "stopped"
                    composerModel.statusText = "Stopped"
                    return
                } catch {
                    traceRecorder.recordTurn(RecordedTurnTrace(
                        turnIndex: turn,
                        startedAtISO: turnStartISO,
                        appName: axSnap.appName,
                        bundleID: axSnap.bundleID ?? "unknown",
                        windowTitle: axSnap.windowTitle,
                        pictureWidth: Int(frame.pictureSize.width),
                        pictureHeight: Int(frame.pictureSize.height),
                        cursorPictureX: frame.cursorPicturePoint.map { Int($0.x) },
                        cursorPictureY: frame.cursorPicturePoint.map { Int($0.y) },
                        screenshotFilename: screenshotFile,
                        observationText: obsText,
                        rawAssistantContent: "",
                        rawAssistantReasoning: "",
                        actions: turnActionEvents,
                        interruptedByUser: false,
                        nackNote: pendingNackNote,
                        errorMessage: error.localizedDescription,
                        telemetry: nil
                    ))
                    throw error
                }
                let execMs = (ProcessInfo.processInfo.systemUptime - tExecStart) * 1000.0

                // Record AVASTiming telemetry
                let telemetry = TurnTelemetry(
                    turnIndex: turn,
                    captureMs: frame.captureMs,
                    encodeMs: frame.encodeMs,
                    jpegKilobytes: Double(frame.jpegData.count) / 1024.0,
                    ttftMs: streamResult.ttftMs,
                    decodeMs: streamResult.decodeMs,
                    executionMs: execMs,
                    outputTokens: streamResult.completionTokens,
                    promptTokens: streamResult.promptTokens,
                    cachedTokens: streamResult.cachedTokens,
                    reasoningEffort: effort
                )
                composerModel.latestTelemetry = telemetry

                traceRecorder.recordTurn(RecordedTurnTrace(
                    turnIndex: turn,
                    startedAtISO: turnStartISO,
                    appName: axSnap.appName,
                    bundleID: axSnap.bundleID ?? "unknown",
                    windowTitle: axSnap.windowTitle,
                    pictureWidth: Int(frame.pictureSize.width),
                    pictureHeight: Int(frame.pictureSize.height),
                    cursorPictureX: frame.cursorPicturePoint.map { Int($0.x) },
                    cursorPictureY: frame.cursorPicturePoint.map { Int($0.y) },
                    screenshotFilename: screenshotFile,
                    observationText: obsText,
                    rawAssistantContent: streamResult.rawAssistantText,
                    rawAssistantReasoning: streamResult.reasoningText,
                    actions: turnActionEvents,
                    interruptedByUser: false,
                    nackNote: pendingNackNote,
                    errorMessage: turnErrorMsg,
                    telemetry: RecordedTurnTelemetry(
                        captureMs: telemetry.captureMs,
                        encodeMs: telemetry.encodeMs,
                        jpegKilobytes: telemetry.jpegKilobytes,
                        ttftMs: telemetry.ttftMs,
                        decodeMs: telemetry.decodeMs,
                        executionMs: telemetry.executionMs,
                        tokensPerSecond: telemetry.tokensPerSecond,
                        promptTokens: telemetry.promptTokens,
                        cachedTokens: telemetry.cachedTokens,
                        cacheHitPercent: telemetry.cacheHitPercent,
                        outputTokens: telemetry.outputTokens,
                        totalMs: telemetry.totalGlassToActionMs,
                        reasoningEffort: effort.rawValue
                    )
                ))

                // Lightweight debug dump of last turn so empty/odd outputs are trivial to inspect
                let turnLog = """
                turn=\(turn) provider=\(engine.configuration.provider.rawValue) model=\(engine.configuration.model) effort=\(effort.rawValue)
                sawAnyAction=\(sawAnyAction) finished=\(finishedGoalSummary != nil)
                --- CONTENT (\(streamResult.rawAssistantText.count) chars) ---
                \(streamResult.rawAssistantText)
                --- REASONING (\(streamResult.reasoningText.count) chars) ---
                \(streamResult.reasoningText)
                """
                try? turnLog.write(toFile: "/tmp/use-last-turn.log", atomically: true, encoding: .utf8)

                if let summary = finishedGoalSummary {
                    let cleanSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
                    let displaySummary: String
                    if !cleanSummary.isEmpty {
                        displaySummary = cleanSummary
                    } else if let fallbackStatus = lastStatusMessage?.trimmingCharacters(in: .whitespacesAndNewlines),
                              !fallbackStatus.isEmpty,
                              overlayController.model.drawings.isEmpty
                    {
                        displaySummary = fallbackStatus
                    } else {
                        displaySummary = ""
                    }
                    let outcomeForMemory = displaySummary.isEmpty ? "Completed" : displaySummary
                    memoryStore.recordSessionEvent(sessionID: sessionID, role: "assistant", summary: outcomeForMemory)
                    finalizeSessionMemory(
                        sessionID: sessionID,
                        taskID: sessionTaskID,
                        state: "done",
                        appName: sessionAppName,
                        bundleID: sessionBundleID,
                        goal: activeGoal,
                        steering: sessionSteeringHistory,
                        actions: recentSummaryLines,
                        outcome: outcomeForMemory
                    )
                    sessionRecorded = true
                    finalTraceStatus = "done"
                    finalTraceResponse = displaySummary.isEmpty ? nil : displaySummary
                    composerModel.statusText = "Done"
                    composerModel.responseText = displaySummary.isEmpty ? nil : displaySummary
                    composerModel.orbState = .idle
                    return
                }

                // If the model replied in natural text without any DSL verbs (e.g. answering a screen question directly),
                // show it cleanly in the floating Liquid Glass answer box instead of looping —
                // UNLESS it leaked raw tool-call markup (e.g. DeepSeek `<｜DSML｜...>` or `<tool_call>`), in which case nudge & retry!
                if !sawAnyAction {
                    let plain = streamResult.rawAssistantText
                        .replacingOccurrences(of: "\u{200B}", with: "")
                        .replacingOccurrences(of: "\u{200C}", with: "")
                        .replacingOccurrences(of: "\u{200D}", with: "")
                        .replacingOccurrences(of: "\u{FEFF}", with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let lowerPlain = plain.lowercased()
                    let looksLikeRawToolMarkup = lowerPlain.contains("dsml")
                        || lowerPlain.contains("<tool_call")
                        || lowerPlain.contains("<function_call")
                        || lowerPlain.contains("<invoke")
                        || lowerPlain.contains("< invoke")
                        || lowerPlain.contains("</invoke")
                        || lowerPlain.contains("</ invoke")
                        || lowerPlain.contains("< /invoke")
                        || lowerPlain.contains("< / invoke")
                        || lowerPlain.contains("</calls")
                        || lowerPlain.contains("</ calls")
                        || lowerPlain.contains("invoke>")
                        || lowerPlain.contains("calls>")
                    if !plain.isEmpty, !looksLikeRawToolMarkup {
                        memoryStore.recordSessionEvent(sessionID: sessionID, role: "assistant", summary: plain)
                        finalizeSessionMemory(
                            sessionID: sessionID,
                            taskID: sessionTaskID,
                            state: "done",
                            appName: sessionAppName,
                            bundleID: sessionBundleID,
                            goal: activeGoal,
                            steering: sessionSteeringHistory,
                            actions: recentSummaryLines,
                            outcome: plain
                        )
                        sessionRecorded = true
                        finalTraceStatus = "done"
                        finalTraceResponse = plain
                        composerModel.responseText = plain
                        composerModel.statusText = "Done"
                        composerModel.orbState = .idle
                        return
                    }
                    // Never display internal model reasoning as a fake final answer (e.g. Cerebras Inkling
                    // emitting empty `content` under reasoning_effort=low)! Instead force `effort: .none` and retry cleanly.
                    if !streamResult.reasoningText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       !engine.configuration.usesNativeDesktopTool
                    {
                        forceNoReasoningNextTurn = true
                    }
                    if looksLikeRawToolMarkup {
                        pendingNackNote = "Emit plain text command lines only, with no XML or angle-bracket tags (for example: open_url https://... or scroll -600 940,600 or done \"...\")."
                    } else if engine.configuration.usesNativeDesktopTool {
                        pendingNackNote = "Your previous turn had no tool call. Invoke the `desktop_actions` tool now with concrete commands (e.g. `{\"commands\": [\"open_url https://...\"]}` or `{\"commands\": [\"done \\\"your answer\\\"\"]}`)."
                    } else {
                        pendingNackNote = "Your previous response had empty output. Emit concrete plain-text action commands now (e.g. `open_url https://...` or `click X,Y`), or `done \"your answer\"`."
                    }
                    turnFailed = true
                }
                consecutiveFailures = turnFailed ? (consecutiveFailures + 1) : 0

                // Wait for UI settle via GPU tile-diff before grabbing next frame (skip if model already ran explicit `wait`)
                if didExecuteOSAction && !didExplicitWait {
                    await capture.waitForUISettle(minWaitMs: 55, maxWaitMs: 260)
                }
            }

            if !sessionRecorded {
                finalizeSessionMemory(
                    sessionID: sessionID,
                    taskID: sessionTaskID,
                    state: "stopped",
                    appName: sessionAppName,
                    bundleID: sessionBundleID,
                    goal: activeGoal,
                    steering: sessionSteeringHistory,
                    actions: recentSummaryLines,
                    outcome: "Reached max turns"
                )
            }
            finalTraceStatus = "max_turns"
            composerModel.statusText = "Reached max turns (\(maxTurns))"
        } catch is CancellationError {
            finalTraceStatus = "stopped"
            composerModel.statusText = "Stopped"
        } catch InputExecutionError.interruptedByUser {
            finalTraceStatus = "interrupted"
            composerModel.statusText = "Paused — user took over"
        } catch {
            finalTraceStatus = "error"
            finalTraceError = error.localizedDescription
            composerModel.orbState = .error
            composerModel.errorBanner = error.localizedDescription
            composerModel.statusText = "Error"
        }
    }

    private enum ActionOutcome {
        case continued(mutatedOS: Bool)
        case done(String)
        case stopped(String)
    }

    private func executeAction(
        _ action: DesktopAction,
        frame: CapturedFrame,
        revAtCapture: UInt64
    ) async throws -> ActionOutcome {
        let cancelCheck: @Sendable () -> Bool = { [weak self] in
            guard let self else { return true }
            return self.inputMonitor.isActionStale(capturedAtMonotonic: frame.monotonicSeconds, startedAtRevision: revAtCapture)
        }

        switch action {
        case let .move(x, y, relative, speed):
            if relative {
                let cur = executor.currentPointerLocation()
                try await executor.move(to: CGPoint(x: cur.x + x, y: cur.y + y), explicitSpeed: speed, isCancelled: cancelCheck)
            } else {
                switch frame.transform.resolve(picturePoint: CGPoint(x: x, y: y)) {
                case let .desktopPoint(pt, _):
                    try await executor.move(to: pt, explicitSpeed: speed, isCancelled: cancelCheck)
                case let .peekThumbnail(displayID):
                    capture.peekDisplay(displayID)
                    return .continued(mutatedOS: false)
                }
            }
            return .continued(mutatedOS: true)

        case let .click(button, count, point):
            var targetDesktop: CGPoint?
            if let point {
                switch frame.transform.resolve(picturePoint: point) {
                case let .desktopPoint(pt, _):
                    targetDesktop = pt
                case let .peekThumbnail(displayID):
                    capture.peekDisplay(displayID)
                    return .continued(mutatedOS: false)
                }
            }
            try await executor.click(button: button, count: count, at: targetDesktop, isCancelled: cancelCheck)
            return .continued(mutatedOS: true)

        case let .drag(from, to, button, speed):
            let startPt: CGPoint? = from.flatMap {
                if case let .desktopPoint(pt, _) = frame.transform.resolve(picturePoint: $0) { return pt }
                return nil
            }
            guard case let .desktopPoint(endPt, _) = frame.transform.resolve(picturePoint: to) else {
                return .continued(mutatedOS: false)
            }
            try await executor.drag(from: startPt, to: endPt, button: button, speed: speed, isCancelled: cancelCheck)
            return .continued(mutatedOS: true)

        case let .scroll(dy, dx, point):
            let pt: CGPoint? = point.flatMap {
                if case let .desktopPoint(dpt, _) = frame.transform.resolve(picturePoint: $0) { return dpt }
                return nil
            }
            try await executor.scroll(dy: dy, dx: dx, at: pt, isCancelled: cancelCheck)
            return .continued(mutatedOS: true)

        case let .press(keys):
            try await executor.press(keys: keys, isCancelled: cancelCheck)
            return .continued(mutatedOS: true)

        case let .holdKey(key):
            try executor.holdKey(key)
            return .continued(mutatedOS: true)

        case let .holdMouse(button):
            try await executor.holdMouse(button: button)
            return .continued(mutatedOS: true)

        case .release:
            executor.releaseAllHeldInputs()
            return .continued(mutatedOS: true)

        case let .text(str):
            try await executor.typeChunk(str, isCancelled: cancelCheck)
            return .continued(mutatedOS: true)

        case let .hotkey(hk):
            try await executor.performSymbolicHotKey(hk, isCancelled: cancelCheck)
            return .continued(mutatedOS: true)

        case let .sleep(ms), let .wait(ms):
            try? await Task.sleep(nanoseconds: UInt64(min(ms, 5000)) * 1_000_000)
            return .continued(mutatedOS: false)

        case .inspect:
            let snap = axSnapshotter.captureSnapshot(for: activeTargetApp())
            pendingInspectionText = snap.renderCompact(transform: frame.transform, maxLines: 140)
            return .continued(mutatedOS: false)

        case .confirm, .cancelConfirmation:
            // Handled by SafetyGuardrails confirmation flow above
            return .continued(mutatedOS: false)

        case let .draw(spec):
            overlayController.showOverlay()
            overlayController.model.addDrawing(spec, transform: frame.transform)
            composerModel.drawingCount = overlayController.logicalDrawingGroupCount
            return .continued(mutatedOS: false)

        case let .editDrawing(edit):
            overlayController.showOverlay()
            let ok = overlayController.model.editDrawing(edit)
            if !ok {
                pendingNackNote = "Drawing '\(edit.targetID)' not found. Check `Active on-screen drawings` IDs."
            }
            composerModel.drawingCount = overlayController.logicalDrawingGroupCount
            return .continued(mutatedOS: false)

        case let .expandDrawing(expand):
            overlayController.showOverlay()
            let ok = overlayController.model.expandDrawing(expand)
            if !ok {
                pendingNackNote = "Drawing '\(expand.targetID)' not found to expand. Check `Active on-screen drawings` IDs."
            }
            composerModel.drawingCount = overlayController.logicalDrawingGroupCount
            return .continued(mutatedOS: false)

        case let .removeDrawing(targetID):
            overlayController.model.removeDrawing(idOrGroup: targetID)
            composerModel.drawingCount = overlayController.logicalDrawingGroupCount
            overlayController.hideOverlayIfEmpty()
            return .continued(mutatedOS: false)

        case .clearAnnotations:
            overlayController.model.clearDrawings()
            composerModel.drawingCount = 0
            overlayController.hideOverlayIfEmpty()
            return .continued(mutatedOS: false)

        case let .vfs(vfsAction):
            pendingVFSOutput = memoryStore.execute(vfsAction)
            return .continued(mutatedOS: false)

        case let .status(msg):
            composerModel.statusText = msg
            overlayController.model.agentStatusTag = msg
            return .continued(mutatedOS: false)

        case let .openApp(appName):
            openApplication(named: appName)
            return .continued(mutatedOS: true)

        case let .openURL(rawURL):
            if let url = URL(string: rawURL) ?? URL(string: "https://\(rawURL)") {
                NSWorkspace.shared.open(url)
            }
            return .continued(mutatedOS: true)

        case let .openURLInApp(rawURL, appName):
            if let url = URL(string: rawURL) ?? URL(string: "https://\(rawURL)") {
                openURL(url, inApplicationNamed: appName)
            }
            return .continued(mutatedOS: true)

        case let .done(summary):
            return .done(summary)

        case let .stop(reason):
            return .stopped(reason ?? "Stopped")
        }
    }

    private func requiresOSInputControl(_ action: DesktopAction) -> Bool {
        switch action {
        case .move, .click, .drag, .scroll, .press, .holdKey, .holdMouse, .text, .hotkey:
            return true
        case .release, .sleep, .wait, .inspect, .confirm, .cancelConfirmation,
             .draw, .editDrawing, .expandDrawing, .removeDrawing, .clearAnnotations,
             .vfs, .status, .openApp, .openURL, .openURLInApp, .done, .stop:
            return false
        }
    }

    /// Records the session in episodic history and runs non-blocking background learning distillation
    /// (zero latency impact on the user!).
    private func finalizeSessionMemory(
        sessionID: String,
        taskID: Int64?,
        state: String,
        appName: String,
        bundleID: String,
        goal: String,
        steering: [String],
        actions: [String],
        outcome: String
    ) {
        if let taskID {
            memoryStore.finishTask(id: taskID, state: state, outcome: outcome)
        }
        memoryStore.recordHistoryEntry(
            sessionID: sessionID,
            appName: appName,
            appBundleID: bundleID,
            goal: goal,
            steering: steering,
            actionsSummary: actions,
            outcome: outcome
        )

        guard autoLearnEnabled else { return }

        // Only distill in the background when there is a meaningful learning signal:
        // - user steered/corrected mid-session, OR
        // - goal explicitly mentions preferences/remember/always/never/my, OR
        // - multi-step desktop workflow (>= 2 actions)
        let lowerGoal = goal.lowercased()
        let explicitSignal = ["remember", "prefer", "always", "never", "from now on", "default", "my name", "my email"].contains { lowerGoal.contains($0) }
        guard !steering.isEmpty || explicitSignal || actions.count >= 2 else { return }

        let store = memoryStore
        let eng = engine
        let appNotePath = store.appNotePath(appName: appName, bundleID: bundleID)
        let existingPrefs = store.readNote(path: "preferences.md")?.content ?? ""
        let existingMem = store.readNote(path: "memory.md")?.content ?? ""
        let existingApp = appNotePath.flatMap { store.readNote(path: $0)?.content } ?? ""

        Task.detached(priority: .utility) {
            let learnedOps = await eng.distillLearnings(
                goal: goal,
                appName: appName,
                appNotePath: appNotePath,
                userSteering: steering,
                actionsSummary: actions,
                outcome: outcome,
                existingPreferences: existingPrefs,
                existingMemory: existingMem,
                existingAppNotes: existingApp
            )
            for op in learnedOps {
                _ = store.execute(op)
            }
        }
    }

    private func resolveAppURL(named name: String) -> URL? {
        let workspace = NSWorkspace.shared
        if let appURL = workspace.urlForApplication(withBundleIdentifier: name) {
            return appURL
        }
        let clean = name.hasSuffix(".app") ? name : "\(name).app"
        let candidates = [
            "/Applications/\(clean)",
            "/System/Applications/\(clean)",
            "/System/Applications/Utilities/\(clean)",
            NSHomeDirectory() + "/Applications/\(clean)",
        ]
        for path in candidates where FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    private func openURL(_ url: URL, inApplicationNamed appName: String) {
        if let appURL = resolveAppURL(named: appName) {
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
            return
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-a", appName, url.absoluteString]
        try? proc.run()
    }

    private func openApplication(named name: String) {
        if let appURL = resolveAppURL(named: name) {
            NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration())
            return
        }
        // Fallback to `/usr/bin/open -a <name>` (handles localized names & running apps)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-a", name]
        try? proc.run()
    }

    private func activeTargetApp() -> NSRunningApplication? {
        let myPID = ProcessInfo.processInfo.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != myPID {
            previousFrontmostApp = front
            return front
        }
        return previousFrontmostApp
    }

    private func buildObservationText(
        isFirstTurn: Bool,
        goal: String,
        frame: CapturedFrame,
        frontAppName: String,
        frontBundleID: String,
        windowTitle: String?,
        compactAX: String,
        activeDrawings: String
    ) -> String {
        var lines: [String] = []
        if isFirstTurn {
            lines.append("User goal: \(goal)")
        }
        if !pendingSteering.isEmpty {
            lines.append("User live steering: \(pendingSteering.joined(separator: " | "))")
            pendingSteering.removeAll()
        }
        let cursorStr = frame.cursorPicturePoint.map { "(\(Int($0.x)),\(Int($0.y)))" } ?? "unknown"
        let winStr = windowTitle.map { " | Window: \"\($0)\"" } ?? ""
        lines.append(String(format: "Frame time: %.2fs | Active app: %@ (%@)%@ | Picture: %dx%d | Cursor: %@ | %@", frame.monotonicSeconds, frontAppName, frontBundleID, winStr, Int(frame.pictureSize.width), Int(frame.pictureSize.height), cursorStr, frame.displaySummary))

        if !activeDrawings.isEmpty {
            lines.append("Active on-screen drawings (edit/expand these instead of duplicating):\n\(activeDrawings)")
        }
        if !compactAX.isEmpty {
            lines.append("Clickable UI elements (exact picture X,Y centers):\n\(compactAX)")
        }
        if let nack = pendingNackNote {
            lines.append("Note: \(nack)")
            pendingNackNote = nil
        }
        if let inspect = pendingInspectionText {
            lines.append("--- Full Accessibility Inspect ---\n\(inspect)")
            pendingInspectionText = nil
        }
        if let vfs = pendingVFSOutput {
            lines.append("--- Memory VFS Output ---\n\(vfs)")
            pendingVFSOutput = nil
        }
        return lines.joined(separator: "\n")
    }

    private func confirmDesktopPoint(for action: DesktopAction, transform: CoordinateTransform) -> CGPoint {
        switch action {
        case let .confirm(_, pt, _):
            if case let .desktopPoint(dpt, _) = transform.resolve(picturePoint: pt) { return dpt }
        case let .click(_, _, pt?):
            if case let .desktopPoint(dpt, _) = transform.resolve(picturePoint: pt) { return dpt }
        default:
            break
        }
        return executor.currentPointerLocation()
    }
}

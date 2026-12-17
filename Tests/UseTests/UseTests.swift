import AccessibilityCore
import ActionDSL
import CerebrasEngine
import CoreGraphics
import Foundation
import InputCore
import MemoryStore
import OverlayUI
import XCTest

final class UseTests: XCTestCase {
    func testStreamingTextEmitsLiveBeginDeltaReady() {
        let parser = StreamingCommandParser()
        var all: [StreamingCommandUpdate] = []
        all += parser.feed("move 420,300\n")
        all += parser.feed("click left\n")
        all += parser.feed("text Hel")
        all += parser.feed("lo!")
        all += parser.feed("\npress return\n")
        all += parser.finish()

        XCTAssertEqual(all[0].operation, .ready(.move(x: 420, y: 300, relative: false, speed: nil)))
        XCTAssertEqual(all[1].operation, .ready(.click(button: .left, count: 1, point: nil)))
        XCTAssertEqual(all[2].operation, .begin(commandType: "text"))

        let deltas = all.compactMap { upd -> String? in
            if case let .delta(s) = upd.operation { return s }
            return nil
        }.joined()
        XCTAssertEqual(deltas, "Hello!")

        XCTAssertTrue(all.contains { $0.operation == .ready(.text("Hello!")) })
        XCTAssertTrue(all.contains { $0.operation == .ready(.press(keys: ["return"])) })
    }

    func testCompactCommandsAndAnnotationsParse() {
        let parser = StreamingCommandParser()
        XCTAssertEqual(parser.parseCompletedLine("move+10,-20 1500"), .move(x: 10, y: -20, relative: true, speed: 1500))
        XCTAssertEqual(parser.parseCompletedLine("scroll -350,0 500,400"), .scroll(dy: -350, dx: 0, point: CGPoint(x: 500, y: 400)))
        XCTAssertEqual(parser.parseCompletedLine("hotkey spotlight"), .hotkey(.spotlight))
        XCTAssertEqual(parser.parseCompletedLine("inspect"), .inspect)
        XCTAssertEqual(parser.parseCompletedLine("confirm 3000 800,600 \"Send email?\""), .confirm(milliseconds: 3000, point: CGPoint(x: 800, y: 600), reason: "Send email?"))

        if case let .draw(spec) = parser.parseCompletedLine("label 120,80 #FFFFFF style headline : Click Save") {
            XCTAssertEqual(spec.kind, .label)
            XCTAssertEqual(spec.text, "Click Save")
            XCTAssertEqual(spec.textStyle, .headline)
        } else {
            XCTFail("Expected label drawing action")
        }
    }

    func testCoordinateTransformSingleAndMultiMonitorPeek() {
        let primary = DisplayRegion(
            displayID: 1,
            desktopBounds: CGRect(x: 0, y: 0, width: 1512, height: 982),
            pictureRect: CGRect(x: 0, y: 0, width: 1280, height: 830),
            isPrimaryView: true,
            isMouseDisplay: true
        )
        let thumb2 = DisplayRegion(
            displayID: 2,
            desktopBounds: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
            pictureRect: CGRect(x: 240, y: 845, width: 200, height: 112),
            isPrimaryView: false,
            isMouseDisplay: false
        )
        let transform = CoordinateTransform(pictureSize: CGSize(width: 1280, height: 968), regions: [primary, thumb2], primaryRegion: primary)

        // Center of primary view -> center of desktop 1
        if case let .desktopPoint(pt, displayID) = transform.resolve(picturePoint: CGPoint(x: 640, y: 415)) {
            XCTAssertEqual(displayID, 1)
            XCTAssertEqual(pt.x, 756, accuracy: 1.0)
            XCTAssertEqual(pt.y, 491, accuracy: 1.0)
        } else {
            XCTFail("Expected desktop point")
        }

        // Clicking thumbnail 2 triggers peek instead of moving mouse
        XCTAssertEqual(transform.resolve(picturePoint: CGPoint(x: 300, y: 900)), .peekThumbnail(displayID: 2))
    }

    func testCursorSpeedFittsTiming() {
        XCTAssertEqual(CursorSpeed.fast.travelDuration(distancePoints: 900), 0)
        let bal600 = CursorSpeed.balanced.travelDuration(distancePoints: 600)
        let del600 = CursorSpeed.deliberate.travelDuration(distancePoints: 600)
        XCTAssertGreaterThan(del600, bal600)
        XCTAssertEqual(bal600, 600.0 / 2200.0, accuracy: 0.01)
    }

    func testSafetyGuardrailsCatchDestructiveShellAndSecureInput() {
        let guardrails = SafetyGuardrails()
        let termCtx = SafetyGuardrails.Context(frontmostBundleID: "com.apple.Terminal", frontmostAppName: "Terminal", isSecureInputActive: false)
        let res1 = guardrails.evaluate(.text("rm -rf ~/Desktop"), context: termCtx)
        if case .requireConfirmation = res1.decision {} else { XCTFail("Should require confirmation for rm -rf") }

        let secCtx = SafetyGuardrails.Context(frontmostBundleID: "com.apple.Safari", frontmostAppName: "Safari", isSecureInputActive: true)
        let res2 = guardrails.evaluate(.text("my-secret"), context: secCtx)
        if case .requireConfirmation = res2.decision {} else { XCTFail("Should require confirmation when Secure Input is active") }
    }

    func testAXTreePrunerCollapsesRedundantHierarchyAndShortensURLs() {
        let raw = UIElementNode(
            id: 1,
            role: "AXWindow",
            title: "Browser",
            children: [
                UIElementNode(id: 2, role: "AXGroup", children: [
                    UIElementNode(id: 3, role: "AXGroup", children: [
                        UIElementNode(id: 4, role: "AXButton", children: [
                            UIElementNode(id: 5, role: "AXStaticText", value: "Submit"),
                        ]),
                        UIElementNode(id: 6, role: "AXLink", url: "https://example.com/docs?utm_source=abc&tracking=123", children: [
                            UIElementNode(id: 7, role: "AXStaticText", value: "Read Docs"),
                        ]),
                        UIElementNode(id: 8, role: "AXGroup", isEnabled: false, children: []),
                    ]),
                ]),
            ]
        )
        let pruned = UIElementTreePruner().prune(raw)
        XCTAssertEqual(pruned.children.count, 2)
        XCTAssertEqual(pruned.children[0].role, "AXButton")
        XCTAssertEqual(pruned.children[0].title, "Submit")
        XCTAssertEqual(pruned.children[1].role, "AXLink")
        XCTAssertEqual(pruned.children[1].title, "Read Docs")
        XCTAssertEqual(pruned.children[1].url, "example.com/docs")
    }

    func testPhysicalInputMonitorFenceMarksStaleActions() {
        let monitor = PhysicalInputMonitor()
        let rev0 = monitor.currentRevision()
        let captureTime = ProcessInfo.processInfo.systemUptime
        XCTAssertFalse(monitor.isActionStale(capturedAtMonotonic: captureTime, startedAtRevision: rev0))

        monitor.recordExternalInterruption(.pointer, quietMs: 200)
        XCTAssertTrue(monitor.isActionStale(capturedAtMonotonic: captureTime, startedAtRevision: rev0))
        XCTAssertFalse(monitor.snapshot().isQuiet)
    }

    func testSQLiteMemoryStoreVFSAndFTSSearch() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("use-test-\(UUID().uuidString).sqlite3")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let store = try SQLiteMemoryStore(databaseURL: tmp)
        _ = store.execute(.write(path: "memory.md", content: "User prefers dark mode and Cerebras inkling-2-small."))
        _ = store.execute(.append(path: "memory.md", content: "Default browser is Safari."))

        let readBack = store.execute(.read(path: "memory.md", offset: nil, limit: nil))
        XCTAssertTrue(readBack.contains("Cerebras inkling-2-small"))
        XCTAssertTrue(readBack.contains("Safari"))

        let search = store.execute(.search(query: "Cerebras"))
        XCTAssertTrue(search.contains("memory.md"))

        // Skydive-style patch, memorize smart routing + deduplication, episodic history, and smart preamble
        let patchOut = store.execute(.patch(path: "memory.md", find: "Safari", replace: "Arc"))
        XCTAssertTrue(patchOut.contains("Patched"))
        XCTAssertTrue(store.readNote(path: "memory.md")?.content.contains("Arc") == true)

        _ = store.execute(.memorize(fact: "User always prefers ultra-short answers.", category: nil))
        _ = store.execute(.memorize(fact: "User always prefers ultra-short answers.", category: nil))
        let prefs = store.readNote(path: "preferences.md")?.content ?? ""
        XCTAssertEqual(prefs.components(separatedBy: "ultra-short").count - 1, 1) // deduplicated

        _ = store.execute(.write(path: "apps/safari.md", content: "- Cmd+L focuses address bar"))
        store.recordHistoryEntry(
            sessionID: "s1",
            appName: "Safari",
            appBundleID: "com.apple.Safari",
            goal: "Open Hacker News in Safari",
            steering: ["Use dark theme"],
            actionsSummary: ["Open Safari", "Open https://news.ycombinator.com"],
            outcome: "Opened Hacker News."
        )
        let histSearch = store.execute(.historySearch(query: "Hacker News"))
        XCTAssertTrue(histSearch.contains("Safari"))
        XCTAssertTrue(histSearch.contains("Use dark theme"))

        let preamble = store.buildMemoryPreamble(forApp: "Safari", bundleID: "com.apple.Safari", goal: "Check Hacker News")
        XCTAssertTrue(preamble.contains("preferences.md"))
        XCTAssertTrue(preamble.contains("apps/safari.md"))
        XCTAssertTrue(preamble.contains("Relevant Past Sessions"))
    }

    func testProviderRequestFormattingForCerebrasAndOpenRouter() throws {
        // Cerebras request includes prompt_cache_key & reasoning_effort
        let cerebras = CerebrasEngine(configuration: EngineConfiguration(provider: .cerebras, apiKey: "cb-test"))
        let cbReq = try cerebras.buildRequest(messages: [["role": "user", "content": "hi"]], cacheKey: "k1", reasoningEffort: .none)
        XCTAssertEqual(cbReq.url?.absoluteString, "https://api.cerebras.ai/v1/chat/completions")
        let cbBody = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(cbReq.httpBody)) as? [String: Any])
        XCTAssertEqual(cbBody["prompt_cache_key"] as? String, "k1")
        XCTAssertEqual(cbBody["reasoning_effort"] as? String, "none")

        // OpenRouter request includes attribution headers, latency sort, and omits Cerebras-specific fields
        let orEngine = CerebrasEngine(configuration: EngineConfiguration(provider: .openRouter, apiKey: "or-test", model: "google/gemini-2.5-flash"))
        let orReq = try orEngine.buildRequest(messages: [["role": "user", "content": "hi"]], cacheKey: "k1", reasoningEffort: .low)
        XCTAssertEqual(orReq.url?.absoluteString, "https://openrouter.ai/api/v1/chat/completions")
        XCTAssertEqual(orReq.value(forHTTPHeaderField: "X-Title"), "Use macOS Agent")
        let orBody = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(orReq.httpBody)) as? [String: Any])
        XCTAssertNil(orBody["prompt_cache_key"])
        XCTAssertEqual((orBody["provider"] as? [String: Any])?["sort"] as? String, "latency")
        XCTAssertEqual((orBody["reasoning"] as? [String: Any])?["effort"] as? String, "low")

        // Custom base URL (e.g. Groq) auto-appends /chat/completions
        let groq = CerebrasEngine(configuration: EngineConfiguration(
            provider: .custom,
            endpointURL: URL(string: "https://api.groq.com/openai/v1")!,
            apiKey: "gsk-test",
            model: "meta-llama/llama-4-scout-17b-16e-instruct"
        ))
        let groqReq = try groq.buildRequest(messages: [["role": "user", "content": "hi"]], cacheKey: "k1", reasoningEffort: .none)
        XCTAssertEqual(groqReq.url?.absoluteString, "https://api.groq.com/openai/v1/chat/completions")

        // OpenRouter pinned to Cerebras upstream provider (e.g. for Inkling via OpenRouter)
        let orCerebras = CerebrasEngine(configuration: EngineConfiguration(
            provider: .openRouter,
            apiKey: "or-test",
            model: "thinkingmachines/inkling-2-small",
            openRouterRouting: .cerebrasOnly
        ))
        let orCbReq = try orCerebras.buildRequest(messages: [["role": "user", "content": "hi"]], cacheKey: "k1", reasoningEffort: .none)
        let orCbBody = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(orCbReq.httpBody)) as? [String: Any])
        let providerObj = try XCTUnwrap(orCbBody["provider"] as? [String: Any])
        XCTAssertEqual(providerObj["only"] as? [String], ["cerebras"])
        XCTAssertEqual(providerObj["allow_fallbacks"] as? Bool, false)
    }

    func testSkydiveCardsArrowsInkAndWindowOpeningParse() {
        let parser = StreamingCommandParser()

        if case let .draw(card) = parser.parseCompletedLine("card 400,250 width 340 #32ADE6 : [[sf:sparkles]] Tip | Click here to save") {
            XCTAssertEqual(card.kind, .card)
            XCTAssertEqual(card.title, "[[sf:sparkles]] Tip")
            XCTAssertEqual(card.text, "Click here to save")
            XCTAssertEqual(card.width, 340)
        } else {
            XCTFail("Expected card drawing")
        }

        if case let .draw(ink) = parser.parseCompletedLine("ink highlighter yellow size 20 100,100 180,110 260,105") {
            XCTAssertEqual(ink.kind, .ink)
            XCTAssertEqual(ink.inkTool, .highlighter)
            XCTAssertEqual(ink.colorHex, "#FFCC00")
            XCTAssertEqual(ink.points.count, 3)
        } else {
            XCTFail("Expected ink stroke")
        }

        if case let .draw(arrow) = parser.parseCompletedLine("arrow 300,200,150,100 red width 4") {
            XCTAssertEqual(arrow.kind, .arrow)
            XCTAssertEqual(arrow.colorHex, "#FF3B30")
            XCTAssertEqual(arrow.points.count, 2)
        } else {
            XCTFail("Expected arrow drawing")
        }

        XCTAssertEqual(parser.parseCompletedLine("open_app Safari"), .openApp("Safari"))
        XCTAssertEqual(parser.parseCompletedLine("open_url https://example.com"), .openURL("https://example.com"))
    }

    @MainActor
    func testGroupedEditableAndExpandableDrawings() {
        let parser = StreamingCommandParser()
        let overlay = ScreenOverlayController()

        // Parse grouped drawings and add them
        if case let .draw(eye) = parser.parseCompletedLine("circle 400,300,12 yellow id=left_eye group=smiley"),
           case let .draw(smile) = parser.parseCompletedLine("ink pen yellow size 5 id=mouth group=smiley 380,340 420,360"),
           case let .draw(note) = parser.parseCompletedLine("card 700,200 id=tip : Step 1")
        {
            overlay.model.addDrawing(eye, transform: nil)
            overlay.model.addDrawing(smile, transform: nil)
            overlay.model.addDrawing(note, transform: nil)
        } else {
            XCTFail("Expected grouped drawing actions")
        }

        // 2 parts in `smiley` + 1 far-away card = 2 logical groups (not 3!)
        XCTAssertEqual(overlay.model.drawings.count, 3)
        XCTAssertEqual(overlay.logicalDrawingGroupCount, 2)

        // Expand ink stroke in place (no duplicate stroke created)
        if case let .expandDrawing(exp) = parser.parseCompletedLine("expand_drawing mouth 460,340 480,320") {
            XCTAssertTrue(overlay.model.expandDrawing(exp))
            let updatedMouth = overlay.model.drawings.first(where: { $0.id == "mouth" })
            XCTAssertEqual(updatedMouth?.points.count, 4)
        } else {
            XCTFail("Expected expand_drawing")
        }

        // Expand card text in place
        if case let .expandDrawing(expCard) = parser.parseCompletedLine("expand_drawing tip : Step 2") {
            XCTAssertTrue(overlay.model.expandDrawing(expCard))
            XCTAssertEqual(overlay.model.drawings.first(where: { $0.id == "tip" })?.text, "Step 1\nStep 2")
        } else {
            XCTFail("Expected expand_drawing for card")
        }

        // Move entire `smiley` group by +50,-10 and recolor to cyan
        if case let .editDrawing(editGrp) = parser.parseCompletedLine("edit_drawing smiley move +50,-10 cyan") {
            XCTAssertTrue(overlay.model.editDrawing(editGrp))
            let eyeAfter = overlay.model.drawings.first(where: { $0.id == "left_eye" })
            XCTAssertEqual(eyeAfter?.points.first, CGPoint(x: 450, y: 290))
            XCTAssertEqual(eyeAfter?.colorHex, "#32ADE6")
        } else {
            XCTFail("Expected edit_drawing for group")
        }

        // Active summary lists IDs & groups cleanly
        let summary = overlay.model.renderActiveDrawingsSummary()
        XCTAssertTrue(summary.contains("id=left_eye group=smiley"))
        XCTAssertTrue(summary.contains("id=mouth group=smiley"))

        // Remove entire group in one command
        if case let .removeDrawing(target) = parser.parseCompletedLine("remove_drawing smiley") {
            overlay.model.removeDrawing(idOrGroup: target)
            XCTAssertEqual(overlay.model.drawings.count, 1)
            XCTAssertEqual(overlay.model.drawings.first?.id, "tip")
        } else {
            XCTFail("Expected remove_drawing")
        }
    }

    func testDeepSeekDSMLToolCallFallbackParsesCleanly() {
        let parser = StreamingCommandParser()
        let raw = """
        <｜DSML｜ calls>
        <｜DSML｜ invoke name="open_url" url="https://www.google.com/search?q=cool+viral+tweet" />
        <｜DSML｜ parameter name="wait" ms="2500" />
        </｜DSML｜ calls>
        <｜DSML｜ calls>
        <｜DSML｜ invoke name="text" string="true">ls -1 ~/Developer/work 2>/dev/null; echo ---</｜DSML｜ parameter>
        </｜DSML｜ invoke>
        <｜DSML｜ invoke name="click" string="false">945,438</｜DSML｜ parameter>
        </｜DSML｜ invoke>
        <｜DSML｜ invoke name="move" string="false">900,400</｜DSML｜ parameter>
        </｜DSML｜ invoke>
        <｜DSML｜ invoke name="press" string="true">cmd+k</｜DSML｜ parameter>
        </｜DSML｜ invoke>
        <｜DSML｜ invoke name="open_app" string="true">Finder</｜DSML｜ parameter>
        </｜DSML｜ invoke>
        <｜DSML｜ invoke name="status" string="true">Checking projects</｜DSML｜ parameter>
        </｜DSML｜ invoke>
        </｜DSML｜ calls>
        """
        let updates = parser.feed(raw) + parser.finish()
        let actions = updates.compactMap { upd -> DesktopAction? in
            if case let .ready(a) = upd.operation { return a }
            return nil
        }
        XCTAssertEqual(actions, [
            .openURL("https://www.google.com/search?q=cool+viral+tweet"),
            .wait(milliseconds: 2500),
            .text("ls -1 ~/Developer/work 2>/dev/null; echo ---"),
            .click(button: .left, count: 1, point: CGPoint(x: 945, y: 438)),
            .move(x: 900, y: 400, relative: false, speed: nil),
            .press(keys: ["cmd", "k"]),
            .openApp("Finder"),
            .status("Checking projects"),
        ])

        // Also test DeepSeek's malformed unclosed-quote & zero-width-space DSML variants from real traces!
        let malformed = """
        <\u{200B}｜DSML｜ calls>
        <｜DSML｜ invoke name="wait 2500</｜DSML｜ parameter>
        </｜DSML｜ invoke>
        <｜DSML｜ invoke name="open_app Safari</｜DSML｜ parameter>
        </｜DSML｜ invoke>
        <｜DSML｜ invoke name="scroll -600 940,600</｜DSML｜ parameter>
        </｜DSML｜ invoke>
        <｜DSML｜ invoke name="click 940,700<\u{200B}/></｜DSML｜ parameter>
        </｜DSML｜ invoke>
        <\u{200B} invoke name="click 940,650<\u{200B}/><\u{200B}/ invoke>
        <\u{200B} invoke name="open_url" string="true">https://console.groq.com/docs/models<\u{200B}/</｜DSML｜ parameter>
        <\u{200B}/ invoke>
        <\u{200B}/ calls>
        """
        let p2 = StreamingCommandParser()
        let parsedMalformed = (p2.feed(malformed) + p2.finish()).compactMap { upd -> DesktopAction? in
            if case let .ready(a) = upd.operation { return a }
            return nil
        }
        XCTAssertEqual(parsedMalformed, [
            .wait(milliseconds: 2500),
            .openApp("Safari"),
            .scroll(dy: -600, dx: 0, point: CGPoint(x: 940, y: 600)),
            .click(button: .left, count: 1, point: CGPoint(x: 940, y: 700)),
            .click(button: .left, count: 1, point: CGPoint(x: 940, y: 650)),
            .openURL("https://console.groq.com/docs/models"),
        ])
    }

    func testSessionTraceRecorderExportsMarkdownJSONAndScreenshots() throws {
        let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent("use-traces-\(UUID().uuidString)", isDirectory: true)
        let exportDest = FileManager.default.temporaryDirectory.appendingPathComponent("use-export-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: tmpRoot)
            try? FileManager.default.removeItem(at: exportDest)
        }

        let recorder = SessionTraceRecorder(rootURL: tmpRoot)
        let dir = recorder.startSession(
            sessionID: "sess-123",
            goal: "Check CPU cores in Terminal",
            provider: "openrouter",
            model: "deepseek/deepseek-v4.1-flash-1017:nitro",
            endpointHost: "openrouter.ai",
            openRouterRouting: "auto_latency",
            speedTier: "fastest"
        )
        let shot = recorder.saveTurnScreenshot(turnIndex: 1, jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]))
        XCTAssertEqual(shot, "turn-01.jpg")

        recorder.recordTurn(RecordedTurnTrace(
            turnIndex: 1,
            startedAtISO: "2026-12-16T12:00:00Z",
            appName: "Terminal",
            bundleID: "com.apple.Terminal",
            windowTitle: "zsh",
            pictureWidth: 1280,
            pictureHeight: 830,
            cursorPictureX: 640,
            cursorPictureY: 415,
            screenshotFilename: shot,
            observationText: "User goal: Check CPU cores",
            rawAssistantContent: "text sysctl -n hw.ncpu\npress return",
            rawAssistantReasoning: "Running sysctl.",
            actions: [RecordedActionEvent(timestampOffsetMs: 12, commandID: "cmd_1", phase: "executed", description: "Type \"sysctl -n hw.ncpu\"")],
            interruptedByUser: false,
            nackNote: nil,
            errorMessage: nil,
            telemetry: RecordedTurnTelemetry(
                captureMs: 25, encodeMs: 14, jpegKilobytes: 146, ttftMs: 500, decodeMs: 120,
                executionMs: 90, tokensPerSecond: 1400, promptTokens: 2000, cachedTokens: 1600,
                cacheHitPercent: 80, outputTokens: 18, totalMs: 749, reasoningEffort: "none"
            )
        ))
        recorder.finishSession(status: "done", responseText: "10 cores.", errorMessage: nil)

        let recent = recorder.listRecentTraces(limit: 5)
        XCTAssertEqual(recent.count, 1)
        XCTAssertEqual(recent[0].goal, "Check CPU cores in Terminal")
        XCTAssertEqual(recent[0].turnCount, 1)

        let md = try String(contentsOf: dir.appendingPathComponent("report.md"), encoding: .utf8)
        XCTAssertTrue(md.contains("sysctl -n hw.ncpu"))
        XCTAssertTrue(md.contains("turn-01.jpg"))

        let exported = try recorder.exportRecentBundle(limit: 5, to: exportDest)
        XCTAssertTrue(FileManager.default.fileExists(atPath: exported.appendingPathComponent("all-threads-report.md").path))
    }

    func testSessionTraceTwoTierRetentionAndRouteMetadata() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("use-traces-tier-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fm = FileManager.default

        // Create 4 deterministically ordered session folders (older -> newer)
        var dirs: [URL] = []
        for idx in 1...4 {
            let dir = root.appendingPathComponent(String(format: "2026-12-%02d_12-00-00_session-%d_id%d", idx, idx, idx), isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let trace = RecordedSessionTrace(
                sessionID: "s-\(idx)",
                startedAtISO: "2026-12-0\(idx)T12:00:00Z",
                endedAtISO: "2026-12-0\(idx)T12:01:00Z",
                goal: "Session \(idx)",
                provider: "openrouter",
                model: "thinkingmachines/inkling-2-small:nitro",
                endpointHost: "openrouter.ai",
                openRouterRouting: "auto_latency",
                speedTier: "balanced",
                osVersion: "macOS",
                appVersion: "0.1.0",
                appBuild: "abc1234",
                turns: [
                    RecordedTurnTrace(
                        turnIndex: 1,
                        startedAtISO: "2026-12-0\(idx)T12:00:01Z",
                        appName: "Search",
                        bundleID: "com.officecommun.search",
                        windowTitle: nil,
                        pictureWidth: 1080,
                        pictureHeight: 700,
                        cursorPictureX: 10,
                        cursorPictureY: 20,
                        screenshotFilename: "turn-01.jpg",
                        observationText: "obs",
                        rawAssistantContent: "press r",
                        rawAssistantReasoning: "",
                        actions: [],
                        interruptedByUser: false,
                        nackNote: nil,
                        errorMessage: nil,
                        telemetry: RecordedTurnTelemetry(
                            captureMs: 10, encodeMs: 5, jpegKilobytes: 100, ttftMs: 200, decodeMs: 50,
                            executionMs: 20, tokensPerSecond: 1000, promptTokens: 5000, cachedTokens: 4000,
                            cacheHitPercent: 80, outputTokens: 50, totalMs: 300, reasoningEffort: "medium",
                            model: "thinkingmachines/inkling-2-small:nitro", route: "gameplay",
                            requestBytes: 12345, billedUSD: 0.00123, imageMode: "comparison", upstream: "Cerebras"
                        )
                    ),
                ],
                finalStatus: "done"
            )
            let json = try JSONEncoder().encode(trace)
            try json.write(to: dir.appendingPathComponent("trace.json"))
            let md = SessionTraceRecorder.renderMarkdownReport(for: trace, bundleDir: dir)
            try md.write(to: dir.appendingPathComponent("report.md"), atomically: true, encoding: .utf8)
            try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: dir.appendingPathComponent("turn-01.jpg"))
            dirs.append(dir)
        }

        // Verify report.md now renders App Version/Build and per-turn Route/Upstream/Cost!
        let report4 = try String(contentsOf: dirs[3].appendingPathComponent("report.md"), encoding: .utf8)
        XCTAssertTrue(report4.contains("`0.1.0` (`abc1234`)"))
        XCTAssertTrue(report4.contains("**Route:** `thinkingmachines/inkling-2-small:nitro` · `Cerebras` · `gameplay`"))
        XCTAssertTrue(report4.contains("$0.00123"))

        // Trigger pruning via finishSession (note: startSession would create a 5th folder, so test via finishSession on a fresh recorder with maxStored=4, maxShots=2)
        let pruner = SessionTraceRecorder(rootURL: root, maxStoredSessions: 4, maxScreenshotSessions: 2)
        _ = pruner.startSession(sessionID: "s-5", goal: "Session 5", provider: "openrouter", model: "m", endpointHost: "h", openRouterRouting: "auto_latency", speedTier: "balanced")
        _ = pruner.saveTurnScreenshot(turnIndex: 1, jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]))
        pruner.finishSession(status: "done", responseText: "ok", errorMessage: nil)
        pruner.flush()

        // Wait briefly for the newly created folder to be checked: 5 total -> oldest (dirs[0]) deleted completely!
        XCTAssertFalse(fm.fileExists(atPath: dirs[0].path))
        // dirs[1] & dirs[2] are older than maxScreenshotSessions=2 -> trace.json & report.md KEPT, .jpg REMOVED!
        for keptWithoutShots in [dirs[1], dirs[2]] {
            XCTAssertTrue(fm.fileExists(atPath: keptWithoutShots.appendingPathComponent("trace.json").path))
            XCTAssertTrue(fm.fileExists(atPath: keptWithoutShots.appendingPathComponent("report.md").path))
            XCTAssertFalse(fm.fileExists(atPath: keptWithoutShots.appendingPathComponent("turn-01.jpg").path))
        }
        // dirs[3] is #2 most recent (within maxScreenshotSessions=2) -> screenshot KEPT!
        XCTAssertTrue(fm.fileExists(atPath: dirs[3].appendingPathComponent("turn-01.jpg").path))
    }

    func testOptimisticStreamingDoneInkCursorPrefetchAndOpenURLInApp() {
        let parser = StreamingCommandParser()

        // 1. open_url ... in Safari
        XCTAssertEqual(
            parser.parseCompletedLine("open_url https://console.groq.com/docs/models in Safari"),
            .openURLInApp(url: "https://console.groq.com/docs/models", app: "Safari")
        )

        // 2. Speculative cursor pre-flight mid-line (before \n!)
        let movePartial = parser.feed("click left 940,600 ")
        XCTAssertTrue(movePartial.contains {
            if case let .prefetchCursor(pt) = $0.operation { return pt == CGPoint(x: 940, y: 600) }
            return false
        })
        _ = parser.feed("\n")

        // 3. Live streaming ink vertices mid-line (before \n!)
        let inkPartial = parser.feed("ink pen red size 5 100,100 150,120 ")
        XCTAssertTrue(inkPartial.contains {
            if case let .previewDrawing(spec) = $0.operation { return spec.kind == .ink && spec.points.count == 2 }
            return false
        })
        let inkMore = parser.feed("200,140 ")
        XCTAssertTrue(inkMore.contains {
            if case let .previewDrawing(spec) = $0.operation { return spec.kind == .ink && spec.points.count == 3 }
            return false
        })
        _ = parser.feed("\n")

        // 4. Live streaming `done "..."` character deltas before \n!
        let d1 = parser.feed("done \"Hi ")
        XCTAssertTrue(d1.contains { $0.operation == .begin(commandType: "done") })
        let d2 = parser.feed("there!\"\n")
        let streamedChars = (d1 + d2).compactMap { upd -> String? in
            if case let .delta(s) = upd.operation { return s }
            return nil
        }.joined()
        XCTAssertEqual(streamedChars, "Hi there!")
        XCTAssertTrue(d2.contains { $0.operation == .ready(.done(summary: "Hi there!")) })

        // 5. Fastest mode uses effort:none on Turn 1 for plain-text DSL models
        XCTAssertEqual(SpeedTier.fastest.planningReasoningEffort, .none)
    }

    func testInklingNativeDesktopToolPayload() throws {
        // Inkling 2 Small on Cerebras attaches `desktop_actions` tool + upgrades `effort:none` -> `low` + `reasoning_format:parsed`
        let inklingCfg = EngineConfiguration(provider: .cerebras, apiKey: "test-key", model: "inkling-2-small")
        XCTAssertTrue(inklingCfg.usesNativeDesktopTool)
        let inklingEngine = CerebrasEngine(configuration: inklingCfg)
        let req = try inklingEngine.buildRequest(
            messages: [["role": "user", "content": "hi"]],
            cacheKey: "k1",
            reasoningEffort: .none,
            includeDesktopTool: true
        )
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(req.httpBody)) as? [String: Any])
        XCTAssertEqual(json["reasoning_effort"] as? String, "low")
        XCTAssertEqual(json["reasoning_format"] as? String, "parsed")
        let tools = try XCTUnwrap(json["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.count, 1)
        let fn = try XCTUnwrap(tools.first?["function"] as? [String: Any])
        XCTAssertEqual(fn["name"] as? String, "desktop_actions")

        // Muse supports tools but requires reasoning.
        let orCfg = EngineConfiguration(provider: .openRouter, apiKey: "test-key", model: "meta/muse-ember-1.1")
        XCTAssertTrue(orCfg.usesNativeDesktopTool)
        let orEngine = CerebrasEngine(configuration: orCfg)
        let orReq = try orEngine.buildRequest(
            messages: [["role": "user", "content": "hi"]],
            cacheKey: "k2",
            reasoningEffort: .none,
            includeDesktopTool: true
        )
        let orJson = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(orReq.httpBody)) as? [String: Any])
        XCTAssertNotNil(orJson["tools"])
        XCTAssertEqual((orJson["reasoning"] as? [String:String])?["effort"], "minimal")
    }

    func testModularSystemPromptKeepsDefaultCompactAndClipsMemoryOnLineBoundaries() throws {
        let normalCaps = PromptCapabilities.detect(goal: "Erstelle die Entra App im Browser", gameplay: false, hasActiveDrawings: false, displayCount: 1)
        XCTAssertFalse(normalCaps.includeGameplay)
        XCTAssertFalse(normalCaps.includeDrawings)
        XCTAssertFalse(normalCaps.includeMultiMonitor)
        XCTAssertTrue(normalCaps.includeResearch)

        let normalPrompt = SystemPromptBuilder.build(
            pictureSize: CGSize(width: 1080, height: 700),
            cursorSpeed: .balanced,
            memoryPreamble: "",
            customInstructions: "",
            usesNativeDesktopTool: true,
            capabilities: normalCaps
        )
        XCTAssertLessThan(normalPrompt.count, 7500)
        XCTAssertFalse(normalPrompt.contains("GAMEPLAY & TIMING RULES"))
        XCTAssertFalse(normalPrompt.contains("DRAWING RULES"))
        XCTAssertFalse(normalPrompt.contains("MULTI-MONITOR"))
        XCTAssertTrue(normalPrompt.contains("research_then"))

        let gameCaps = PromptCapabilities.detect(goal: "Spiele Slopqwop bis 100m", gameplay: true, hasActiveDrawings: false, displayCount: 2)
        XCTAssertTrue(gameCaps.includeGameplay)
        XCTAssertTrue(gameCaps.includeMultiMonitor)
        let gamePrompt = SystemPromptBuilder.build(
            pictureSize: CGSize(width: 1080, height: 700),
            cursorSpeed: .balanced,
            memoryPreamble: "",
            customInstructions: "",
            usesNativeDesktopTool: true,
            capabilities: gameCaps
        )
        XCTAssertTrue(gamePrompt.contains("GAMEPLAY & TIMING RULES"))
        XCTAssertTrue(gamePrompt.contains("MULTI-MONITOR"))
        XCTAssertTrue(gamePrompt.contains("practice CYCLES"))

        let drawCaps = PromptCapabilities.detect(goal: "Zeichne einen grünen Kreis um den Button", gameplay: false, hasActiveDrawings: false, displayCount: 1)
        XCTAssertTrue(drawCaps.includeDrawings)
        let drawPrompt = SystemPromptBuilder.build(
            pictureSize: CGSize(width: 1080, height: 700),
            cursorSpeed: .balanced,
            memoryPreamble: "",
            customInstructions: "",
            usesNativeDesktopTool: true,
            capabilities: drawCaps
        )
        XCTAssertTrue(drawPrompt.contains("DRAWING RULES"))
        XCTAssertTrue(drawPrompt.contains("edit_drawing"))

        // Verify memory preamble clips cleanly on line boundaries (never mid-word)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("use-clip-\(UUID().uuidString).sqlite3")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = try SQLiteMemoryStore(databaseURL: tmp)
        let lines = (1...30).map { "- Preference item number \($0) with a complete sentence that should never be cut mid-word." }
        _ = store.execute(.write(path: "preferences.md", content: lines.joined(separator: "\n")))
        let preamble = store.buildMemoryPreamble()
        let lastLine = preamble.split(separator: "\n").last.map(String.init) ?? ""
        XCTAssertTrue(lastLine.hasSuffix("mid-word."), "Expected clean line boundary, got: \(lastLine)")
    }
}

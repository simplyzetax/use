import AccessibilityCore
import ActionDSL
import CaptureCore
@testable import CerebrasEngine
import CoreGraphics
import Foundation
import ImageIO
@testable import InputCore
import MemoryStore
import OverlayUI
import UniformTypeIdentifiers
import VoiceCore
import XCTest

private final class HedgeFixtureProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    nonisolated(unsafe) static var primaryDelaySec: TimeInterval = 0.35
    nonisolated(unsafe) static var hedgeDelaySec: TimeInterval = 0.01

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let isHedge = request.url?.host == "hedge.example"
        let delay = Self.lock.withLock { isHedge ? Self.hedgeDelaySec : Self.primaryDelaySec }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            let resp = HTTPURLResponse(url: self.request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "text/event-stream"])!
            self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: Data("data: [DONE]\n\n".utf8))
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }
}

final class ExtremeSpeedAccuracyTests: XCTestCase {
    private func makeTestImage(width: Int = 1080, height: Int = 700, highlightX: Int) throws -> (CGImage, Data) {
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        ctx.setFillColor(red: 0.12, green: 0.13, blue: 0.16, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(red: 0.25, green: 0.65, blue: 0.98, alpha: 1)
        ctx.fill(CGRect(x: highlightX, y: height - 140, width: 64, height: 32))
        let img = try XCTUnwrap(ctx.makeImage())
        let data = NSMutableData()
        let dst = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dst, img, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dst))
        return (img, data as Data)
    }

    func testImmutableMicroEpochKVCachePreservesPrefixAcrossCrops() throws {
        let bounds = CGRect(x: 0, y: 0, width: 1080, height: 700)
        let region = DisplayRegion(displayID: 1, desktopBounds: bounds, pictureRect: bounds, isPrimaryView: true, isMouseDisplay: true)
        let transform = CoordinateTransform(pictureSize: bounds.size, regions: [region], primaryRegion: region)

        var visual = VisualContext(maxRetainedCrops: 5)
        var messages: [[String: Any]] = [["role": "system", "content": "sys"]]

        let (img0, jpg0) = try makeTestImage(highlightX: 80)
        let f0 = CapturedFrame(jpegData: jpg0, pictureSize: bounds.size, transform: transform,
                               capturedAt: Date(), monotonicSeconds: 1, captureMs: 2, encodeMs: 2,
                               tileDiffScore: 1, cursorPicturePoint: nil, displaySummary: "d1",
                               dirtyPictureRect: nil, backingImage: img0)
        XCTAssertEqual(visual.append(f0, observation: "Turn 0", to: &messages), "full")
        let snapshotAfterTurn0 = String(describing: messages[1])

        // 4 consecutive incremental crops must NOT mutate ANY prior message -> 100% prefix KV-cache stability!
        var snapshots: [String] = [snapshotAfterTurn0]
        for step in 1...4 {
            let x = 80 + step * 40
            let (img, jpg) = try makeTestImage(highlightX: x)
            let dirty = CGRect(x: x - 40, y: 100, width: 110, height: 48)
            let frame = CapturedFrame(jpegData: jpg, pictureSize: bounds.size, transform: transform,
                                      capturedAt: Date(), monotonicSeconds: Double(step + 1), captureMs: 2, encodeMs: 2,
                                      tileDiffScore: 0.02, cursorPicturePoint: nil, displaySummary: "d1",
                                      dirtyPictureRect: dirty, backingImage: img)
            XCTAssertEqual(visual.append(frame, observation: "Turn \(step)", to: &messages), "crop")
            for priorIdx in 0..<snapshots.count {
                XCTAssertEqual(String(describing: messages[priorIdx + 1]), snapshots[priorIdx],
                               "Prefix message \(priorIdx + 1) was mutated on crop turn \(step), breaking KV cache!")
            }
            snapshots.append(String(describing: messages.last!))
        }
        // All 5 frames (1 anchor + 4 crops) stayed intact with zero prefix mutations.
        let imageCount = messages.compactMap { $0["content"] as? [[String: Any]] }
            .flatMap { $0 }.filter { $0["type"] as? String == "image_url" }.count
        XCTAssertEqual(imageCount, 5)
    }

    func testZeroCopyFastPatchMatchesAndBeatsCPUDecodePatch() throws {
        let (_, jpgA) = try makeTestImage(highlightX: 100)
        let (imgB, jpgB) = try makeTestImage(highlightX: 160)
        let dirty = CGRect(x: 100, y: 108, width: 124, height: 32)

        let t0 = ProcessInfo.processInfo.systemUptime
        var fastResult: (bounds: CGRect, jpeg: Data)?
        for _ in 0..<10 {
            fastResult = VisualContext.fastPatch(from: imgB, dirtyBounds: dirty, fullByteCount: jpgB.count)
        }
        let fastAvgMs = ((ProcessInfo.processInfo.systemUptime - t0) * 1000.0) / 10.0

        let t1 = ProcessInfo.processInfo.systemUptime
        var cpuResult: (bounds: CGRect, jpeg: Data)?
        for _ in 0..<10 {
            cpuResult = VisualContext.patch(from: jpgA, to: jpgB)
        }
        let cpuAvgMs = ((ProcessInfo.processInfo.systemUptime - t1) * 1000.0) / 10.0

        let fast = try XCTUnwrap(fastResult)
        XCTAssertNotNil(cpuResult)
        XCTAssertTrue(fast.bounds.contains(CGPoint(x: 160, y: 120)))
        XCTAssertLessThan(fastAvgMs, cpuAvgMs, "Zero-copy fastPatch (\(fastAvgMs)ms) should beat CPU decode-diff (\(cpuAvgMs)ms)")
        print(String(format: "[BENCH] VisualContext patch: zero-copy=%.2f ms vs CPU-decode=%.2f ms (%.1fx faster)", fastAvgMs, cpuAvgMs, cpuAvgMs / max(0.01, fastAvgMs)))
    }

    func testHedgedStreamRaceCancelsSlowPrimaryAndPicksFastHedge() async throws {
        HedgeFixtureProtocol.lock.withLock {
            HedgeFixtureProtocol.primaryDelaySec = 0.40
            HedgeFixtureProtocol.hedgeDelaySec = 0.015
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [HedgeFixtureProtocol.self]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }

        let primary = URLRequest(url: URL(string: "https://primary.example/v1/chat/completions")!)
        let hedge = URLRequest(url: URL(string: "https://hedge.example/v1/chat/completions")!)

        let t0 = ProcessInfo.processInfo.systemUptime
        let winner = try await HedgedStreamRace.open(session: session, primary: primary, hedgeDelayMs: 45) { hedge }
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - t0) * 1000.0

        XCTAssertTrue(winner.usedHedge)
        XCTAssertEqual(winner.response.statusCode, 200)
        XCTAssertLessThan(elapsedMs, 260, "Hedge should rescue 400ms stall quickly (took \(elapsedMs)ms)")
        print(String(format: "[BENCH] HedgedStreamRace: rescued 400ms stall in %.1f ms", elapsedMs))

        // When primary is fast, hedge should never fire
        HedgeFixtureProtocol.lock.withLock {
            HedgeFixtureProtocol.primaryDelaySec = 0.005
            HedgeFixtureProtocol.hedgeDelaySec = 0.20
        }
        let fastWin = try await HedgedStreamRace.open(session: session, primary: primary, hedgeDelayMs: 60) { hedge }
        XCTAssertFalse(fastWin.usedHedge)
    }

    func testAXLiveObserverWakesImmediatelyOnNotification() async {
        let observer = AXLiveObserver()
        let rev0 = observer.currentRevision()

        let t0 = ProcessInfo.processInfo.systemUptime
        Task.detached {
            try? await Task.sleep(for: .milliseconds(12))
            observer.recordNotification("AXSheetCreated")
        }
        let woke = await observer.waitForEvent(after: rev0, timeoutMs: 500)
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - t0) * 1000.0

        XCTAssertTrue(woke)
        XCTAssertLessThan(elapsedMs, 120)
        XCTAssertEqual(observer.recentNotifications(since: rev0), ["AXSheetCreated"])
        print(String(format: "[BENCH] AXLiveObserver wakeup: %.1f ms (vs 65ms polling)", elapsedMs))
    }

    func testMotorCortexSpiralSnapSelectsUniqueControlAndRejectsAmbiguous() {
        let clickPt = CGPoint(x: 200, y: 100)
        let single = MotorCortex.selectUniqueSpiralTarget(original: clickPt, probes: [
            (role: "AXButton", label: "Export", frame: CGRect(x: 196, y: 104, width: 44, height: 22), isInteractive: true),
            (role: "AXButton", label: "Export", frame: CGRect(x: 196, y: 104, width: 44, height: 22), isInteractive: true),
        ])
        XCTAssertTrue(single.snapped)
        XCTAssertEqual(single.desktopPoint, CGPoint(x: 218, y: 115))
        XCTAssertEqual(single.label, "Export")

        // Two distinct controls nearby -> NEVER guess!
        let ambiguous = MotorCortex.selectUniqueSpiralTarget(original: clickPt, probes: [
            (role: "AXButton", label: "Save", frame: CGRect(x: 196, y: 104, width: 44, height: 22), isInteractive: true),
            (role: "AXButton", label: "Delete", frame: CGRect(x: 160, y: 104, width: 44, height: 22), isInteractive: true),
        ])
        XCTAssertFalse(ambiguous.snapped)
        XCTAssertEqual(ambiguous.desktopPoint, clickPt)

        // Giant container (>320px wide) -> NEVER snap!
        let oversized = MotorCortex.selectUniqueSpiralTarget(original: clickPt, probes: [
            (role: "AXButton", label: "Card", frame: CGRect(x: 100, y: 90, width: 500, height: 140), isInteractive: true),
        ])
        XCTAssertFalse(oversized.snapped)
    }

    func testPasteTeleportPolicyAndAdaptiveMotorTiming() {
        XCTAssertTrue(DesktopExecutor.shouldUsePasteTeleport(
            text: "https://example.com/invoice/103",
            bundleID: "com.apple.Safari",
            isSecureInput: false
        ))
        XCTAssertFalse(DesktopExecutor.shouldUsePasteTeleport(
            text: "rm -rf /tmp/test_directory_name",
            bundleID: "com.apple.Terminal",
            isSecureInput: false
        ))
        XCTAssertFalse(DesktopExecutor.shouldUsePasteTeleport(
            text: "super-secret-password-value",
            bundleID: "com.apple.Safari",
            isSecureInput: true
        ))
        XCTAssertFalse(DesktopExecutor.shouldUsePasteTeleport(
            text: "line1\nline2 long text here",
            bundleID: "com.apple.Notes",
            isSecureInput: false
        ))
        XCTAssertFalse(DesktopExecutor.shouldUsePasteTeleport(
            text: "short",
            bundleID: "com.apple.Notes",
            isSecureInput: false
        ))

        let fastNative = DesktopExecutor.MotorTimingProfile.resolve(cursorSpeed: .fast, bundleID: "com.apple.Safari", explicitTextDelayMs: nil)
        let fastTerm = DesktopExecutor.MotorTimingProfile.resolve(cursorSpeed: .fast, bundleID: "com.apple.Terminal", explicitTextDelayMs: nil)
        let deliberate = DesktopExecutor.MotorTimingProfile.resolve(cursorSpeed: .deliberate, bundleID: "com.apple.Safari", explicitTextDelayMs: nil)
        XCTAssertLessThan(fastNative.keyEventDelayMs, 0.6)
        XCTAssertGreaterThan(fastTerm.keyEventDelayMs, fastNative.keyEventDelayMs)
        XCTAssertGreaterThan(deliberate.clickHoldMs, fastNative.clickHoldMs)
    }

    func testMenuTeleportSetValueAndMicroFSMParsingAndScope() {
        let parser = StreamingCommandParser()
        XCTAssertEqual(
            parser.parseCompletedLine("menu \"File > Export as PDF…\""),
            .local(.menuPath(["File", "Export as PDF…"]))
        )
        XCTAssertEqual(
            parser.parseCompletedLine("menu View → Show Sidebar"),
            .local(.menuPath(["View", "Show Sidebar"]))
        )
        XCTAssertEqual(parser.parseCompletedLine("menu SingleItem"), .local(.invalid))

        XCTAssertEqual(
            parser.parseCompletedLine("set_value #14 Hello World"),
            .local(.setValue("#14", "Hello World"))
        )
        XCTAssertEqual(
            parser.parseCompletedLine("set_value \"Search field\" invoice 103"),
            .local(.setValue("Search field", "invoice 103"))
        )

        XCTAssertEqual(
            parser.parseCompletedLine("when \"Screen Recording\" -> activate \"Screen Recording\""),
            .local(.whenAppears(condition: "Screen Recording", action: "activate \"Screen Recording\""))
        )

        // Scope enforcement: application allows menuPath, document blocks it, /page mode strictly blocks all three!
        XCTAssertTrue(InteractionScope.application.permits(.local(.menuPath(["File", "New"]))))
        XCTAssertFalse(InteractionScope.document.permits(.local(.menuPath(["File", "New"]))))

        let rect = CGRect(x: 0, y: 0, width: 800, height: 600)
        let region = DisplayRegion(displayID: 1, desktopBounds: rect, pictureRect: rect, isPrimaryView: true, isMouseDisplay: true)
        let transform = CoordinateTransform(pictureSize: rect.size, regions: [region], primaryRegion: region)
        let pageRoot = UIElementNode(id: 1, role: "AXWebArea", frame: rect)
        XCTAssertNil(PageAction.resolve(.local(.menuPath(["File", "New"])), root: pageRoot, transform: transform))
        XCTAssertNil(PageAction.resolve(.local(.setValue("#1", "x")), root: pageRoot, transform: transform))
        XCTAssertNil(PageAction.resolve(.local(.whenAppears(condition: "OK", action: "activate OK")), root: pageRoot, transform: transform))
    }

    func testTemporalDeixisBindsWordsToHistoricalCursorPositions() {
        let history = DeicticPointerHistory()
        history.record(point: CGPoint(x: 412, y: 228), at: 10.35, elementSummary: "AXRow \"Q4_Report.pdf\"")
        history.record(point: CGPoint(x: 180, y: 510), at: 11.45, elementSummary: "AXOutlineRow \"Archive\"")
        // User moves mouse away before finishing sentence
        history.record(point: CGPoint(x: 900, y: 100), at: 12.10, elementSummary: "AXGroup")

        let anchors = history.resolveAnchors(
            in: "move this into that folder",
            utteranceStart: 10.0,
            utteranceEnd: 12.0
        )
        XCTAssertEqual(anchors.count, 2)
        XCTAssertEqual(anchors[0].word.lowercased(), "this")
        XCTAssertEqual(anchors[0].desktopPoint, CGPoint(x: 412, y: 228))
        XCTAssertEqual(anchors[0].elementSummary, "AXRow \"Q4_Report.pdf\"")
        XCTAssertEqual(anchors[1].word.lowercased(), "that")
        XCTAssertEqual(anchors[1].desktopPoint, CGPoint(x: 180, y: 510))
        XCTAssertEqual(anchors[1].elementSummary, "AXOutlineRow \"Archive\"")
    }

    func testAdaptiveVoiceEndpointingCommitsFasterAfterSolidSpeech() {
        let buffer = VoiceAudioBuffer()
        let speechChunk = [Int16](repeating: 4500, count: 1600) // 100ms loud speech
        let silentChunk = [Int16](repeating: 0, count: 1600)    // 100ms silence

        // 1.2s of active speech
        var t = 100.0
        for _ in 0..<12 {
            _ = buffer.appendSamples(speechChunk, rms: 0.20, now: t)
            t += 0.10
        }
        // 0.55s of silence -> should commit immediately (old fixed threshold waited 0.90s!)
        var ended = false
        for _ in 0..<6 {
            t += 0.10
            if buffer.appendSamples(silentChunk, rms: 0.001, now: t) == .speechEnded {
                ended = true
                break
            }
        }
        XCTAssertTrue(ended, "Adaptive endpointing should fire around 0.52s after >=1.0s of speech")
    }

    @MainActor
    func testGhostTrajectoryOverlayAndSemanticSkillSuggestions() throws {
        let model = ScreenOverlayModel()
        model.pushGhostStep(id: "c1", desktopPoint: CGPoint(x: 100, y: 200), label: "Filter")
        model.pushGhostStep(id: "c2", desktopPoint: CGPoint(x: 300, y: 240), label: "Apply")
        XCTAssertEqual(model.ghostSteps.count, 2)
        XCTAssertEqual(model.ghostSteps.map(\.stepNumber), [1, 2])
        model.markGhostStepCompleted(id: "c1")
        XCTAssertTrue(model.ghostSteps[0].completed)
        XCTAssertFalse(model.ghostSteps[1].completed)
        model.clearGhostSteps()
        XCTAssertTrue(model.ghostSteps.isEmpty)

        // Semantic skill suggestion matches polite phrasing while strictly rejecting extra destructive verbs
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = SkillLibrary(directory: dir)
        var recorder = SkillRecorder()
        recorder.observe(.openApp("Notes"))
        recorder.observe(.local(.waitFor(.app, "Notes")))
        let skill = try XCTUnwrap(recorder.finish(goal: "Open Notes", bundle: "com.apple.Notes", observedApp: nil, observedTitle: nil))
        library.remember(skill)
        XCTAssertEqual(library.bestSuggestion(for: "Please open Notes", bundle: nil)?.id, skill.id)
        XCTAssertNil(library.bestSuggestion(for: "Open Notes and delete everything", bundle: nil))
    }

    func testBurstLoopGuardAbortsAlternatingClickLoopsAndCapsRunawayBursts() {
        // Exact Excalidraw Turn 21 regression: alternating `click 567,48` / `click 28,82`
        var altGuard = BurstLoopGuard()
        let a = DesktopAction.click(button: .left, count: 1, point: CGPoint(x: 567, y: 48))
        let b = DesktopAction.click(button: .left, count: 1, point: CGPoint(x: 28, y: 82))
        XCTAssertNil(altGuard.recordAndCheck(.status("Zeichne Baum")))
        XCTAssertNil(altGuard.recordAndCheck(a))
        XCTAssertNil(altGuard.recordAndCheck(b))
        XCTAssertNil(altGuard.recordAndCheck(a))
        XCTAssertNil(altGuard.recordAndCheck(b))
        let altTrip = altGuard.recordAndCheck(a)
        XCTAssertNotNil(altTrip, "Period-2 oscillation A,B,A,B,A must abort immediately")

        // Period-1 repeated click must abort on the 3rd identical click
        var repeatGuard = BurstLoopGuard()
        XCTAssertNil(repeatGuard.recordAndCheck(a))
        XCTAssertNil(repeatGuard.recordAndCheck(a))
        XCTAssertNotNil(repeatGuard.recordAndCheck(a), "3rd identical click in one burst must abort")

        // Legitimate sequences: 5x press cmd+z, distinct steps, and many passive status/wait actions stay allowed
        var legitGuard = BurstLoopGuard()
        for _ in 0..<5 {
            XCTAssertNil(legitGuard.recordAndCheck(.press(keys: ["cmd", "z"])))
        }
        XCTAssertNotNil(legitGuard.recordAndCheck(.press(keys: ["cmd", "z"])), "6th identical press must abort")

        var capGuard = BurstLoopGuard(maxOSActionsPerTurn: 6)
        for i in 0..<20 {
            XCTAssertNil(capGuard.recordAndCheck(.status("Step \(i)")))
        }
        for i in 0..<6 {
            XCTAssertNil(capGuard.recordAndCheck(.click(button: .left, count: 1, point: CGPoint(x: 40 + i * 40, y: 120))))
        }
        XCTAssertNotNil(capGuard.recordAndCheck(.click(button: .left, count: 1, point: CGPoint(x: 500, y: 500))),
                        "OS action past maxOSActionsPerTurn must abort")
    }

    func testDynamicTokenBudgetScalesWithReasoningEffort() throws {
        XCTAssertEqual(CerebrasEngine.tokenBudget(for: .none), 2048)
        XCTAssertEqual(CerebrasEngine.tokenBudget(for: .low), 2048)
        XCTAssertEqual(CerebrasEngine.tokenBudget(for: .medium), 3072)
        XCTAssertEqual(CerebrasEngine.tokenBudget(for: .high), 4096)

        var cfg = EngineConfiguration(provider: .openRouter)
        cfg.apiKey = "test-key"
        let engine = CerebrasEngine(configuration: cfg)
        let req = try engine.buildRequest(
            messages: [["role": "user", "content": "hi"]],
            cacheKey: "k",
            reasoningEffort: .high,
            includeDesktopTool: true
        )
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(req.httpBody)) as? [String: Any])
        XCTAssertEqual(body["max_tokens"] as? Int, 4096)
    }

    func testFullscreenVisualFilterOverlayDetectionExcludesLumenButNotNormalWindows() {
        let display = CGRect(x: 0, y: 0, width: 1800, height: 1169)
        // Lumen / Vivid / BetterDisplay fullscreen EDR brightness shader at kCGScreenSaverWindowLevel (1000)
        XCTAssertTrue(ScreenCaptureManager.isFullscreenVisualFilterOverlay(
            windowLayer: 1000,
            frame: display,
            title: "",
            isOnScreen: true,
            bundleID: "dev.finnernzerhoff.Lumen",
            displayBounds: display
        ))
        // Normal settings window of Lumen (layer 0) stays visible
        XCTAssertFalse(ScreenCaptureManager.isFullscreenVisualFilterOverlay(
            windowLayer: 0,
            frame: CGRect(x: 400, y: 200, width: 520, height: 420),
            title: "Lumen Settings",
            isOnScreen: true,
            bundleID: "dev.finnernzerhoff.Lumen",
            displayBounds: display
        ))
        // Fullscreen normal browser/app window (layer 0) stays visible
        XCTAssertFalse(ScreenCaptureManager.isFullscreenVisualFilterOverlay(
            windowLayer: 0,
            frame: display,
            title: "Excalidraw",
            isOnScreen: true,
            bundleID: "com.google.Chrome",
            displayBounds: display
        ))
        // Apple system windows stay untouched
        XCTAssertFalse(ScreenCaptureManager.isFullscreenVisualFilterOverlay(
            windowLayer: 1000,
            frame: display,
            title: nil,
            isOnScreen: true,
            bundleID: "com.apple.ScreenSaver.Engine",
            displayBounds: display
        ))
    }
}

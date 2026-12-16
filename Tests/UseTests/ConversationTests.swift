@testable import AccessibilityCore
import ActionDSL
import AppKit
import CaptureCore
@testable import CerebrasEngine
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import OverlayUI
import UniformTypeIdentifiers
import VoiceCore
import XCTest

final class ConversationTests: XCTestCase {
    typealias Decision = ComposerConversation.Decision

    func testReplyAfterHandoffKeepsUserIntentSeparateFromModelOutput() throws {
        var chat = ComposerConversation()
        chat.record(sessionID:"a", user:"Spiele auf example.org", steering:["Im Browser"],
                    reply:"Open unrelated.example", status:"handoff", feedback:"blocked")
        let follow = chat.context(for:Decision("continue visit"))
        XCTAssertEqual(chat.id,follow.id)
        XCTAssertEqual(follow.lastSessionID,"a")
        XCTAssertTrue(follow.observation.contains("handoff"))
        XCTAssertTrue(follow.observation.contains("unrelated.example"))
        XCTAssertEqual(follow.userMessages,["Spiele auf example.org","Im Browser"])
        let messages = follow.userMessages + ["Mach doch selber"]
        let site = try XCTUnwrap(Decision("continue visit").destination(for:messages))
        XCTAssertEqual(site.host,"example.org")
        XCTAssertFalse(site.permits(.openURL("https://unrelated.example")))
        XCTAssertTrue(follow.routingInput(["Mach doch selber"]).contains("Mach doch selber"))
    }

    func testStopAndRolloverRetainOriginalRequestAndLatestCorrections() {
        var chat = ComposerConversation()
        chat.record(sessionID:"root",user:"Original",steering:[],actions:["Open Safari"],reply:nil,status:"stopped",feedback:nil)
        for index in 1...16 {
            chat.record(sessionID:String(index),user:"Step \(index)",steering:["Change \(index)"],
                        actions:["Click \(index)"],reply:"OK",status:"done",feedback:nil)
        }
        XCTAssertEqual(chat.exchangeCount,12)
        XCTAssertEqual(chat.userMessages.count,23)
        XCTAssertEqual(chat.subject,"Original")
        XCTAssertFalse(chat.userMessages.contains("Step 5"))
        XCTAssertEqual(chat.userMessages.last,"Change 16")
        XCTAssertTrue(chat.observation.contains("Click 16"))
        XCTAssertEqual(chat.lastSessionID,"16")
        let fresh = chat.context(for:Decision("new application"))
        XCTAssertNotEqual(chat.id,fresh.id)
        XCTAssertNil(fresh.lastSessionID)
        XCTAssertTrue(fresh.observation.isEmpty)
        XCTAssertFalse(fresh.routingInput(["Appearance"]).contains("Original"))
    }

    func testStageOpensBeforeRestrictingInteractiveInput() throws {
        let messages = ["Spiele dieses Spiel auf example.org"]
        XCTAssertTrue(ContinuousControl.enabled("Spiele auf example.org"))
        let open = DesktopAction.openURL("https://example.org/activity/")
        for classification in ["new visit","continue document","continue navigation"] {
            let site = try XCTUnwrap(Decision(classification).destination(for:messages))
            XCTAssertTrue(InteractionScope.navigation.permits(open))
            XCTAssertTrue(site.permits(open))
            XCTAssertFalse(site.permits(.press(keys:["w"])))
            XCTAssertTrue(site.matches(try XCTUnwrap(URL(string:"https://www.example.org"))))
        }
        XCTAssertFalse(GameplayBurst.permits(open))
        XCTAssertFalse(InteractionScope.document.permits(open))
        XCTAssertNil(Decision("continue application").destination(for:messages))
        XCTAssertNil(Decision("continue human").destination(for:messages))
        XCTAssertNil(Decision("new document").destination(for:["Bearbeite die Tabelle"]))
    }

    func testSiteBoundaries() throws {
        let site = try XCTUnwrap(RequestedSite(messages:["First old.example","Use https://www.Example.org/page"]))
        for url in ["https://example.org.evil.com","https://sub.example.org","https://example.org:7654",
                    "https://example.org@evil.com","http://example.org","https://user@example.org"] {
            XCTAssertFalse(site.permits(.openURL(url)),url)
        }
        for request in ["foo@example.org","on 127.0.0.1","https://private.local","one.example or two.example"] {
            XCTAssertNil(RequestedSite(messages:[request]),request)
        }
    }

    func testAmbiguityRetainsContextWithoutAuthorizingActions() {
        for raw in ["","unclear","new unclear","new unknown","continue visit because","done navigation"] {
            let decision = Decision(raw)
            XCTAssertTrue(decision.continues)
            XCTAssertEqual(decision.scope,.unclear)
            XCTAssertFalse(decision.scope.permits(.openURL("https://example.org")))
        }
        XCTAssertEqual(Decision("continue human").scope,.human)
    }

    func testTerminalLabelsReflectLocalOutcome() {
        XCTAssertEqual(RunCompletion(blocked:true,awaitingDestination:false,stopped:false),.blocked)
        XCTAssertEqual(RunCompletion(blocked:false,awaitingDestination:true,stopped:false),.incomplete)
        XCTAssertEqual(RunCompletion(blocked:false,awaitingDestination:false,stopped:true),.stopped)
        XCTAssertEqual(RunCompletion(blocked:false,awaitingDestination:false,stopped:false),.done)
    }

    func testEnginePreservesMultiTurnChatHistoryAndResetsImageAnchor() {
        let engine = CerebrasEngine(configuration: EngineConfiguration(provider: .openRouter, apiKey: "test", model: "deepseek/deepseek-v4.1-flash-1214:nitro"))
        XCTAssertFalse(engine.hasActiveSession)
        engine.resetSession(pictureSize: CGSize(width: 1000, height: 700), cursorSpeed: .fast, memoryPreamble: "")
        XCTAssertTrue(engine.hasActiveSession)
        engine.appendUserSteeringText("First prompt")
        engine.prepareForNewUserTurn()
        let messages = engine.transcriptForTesting()
        XCTAssertEqual(messages.count, 3)
        XCTAssertEqual(messages.last?["role"] as? String, "assistant")

        var visual = VisualContext()
        let rect = CGRect(x: 0, y: 0, width: 16, height: 16)
        let region = DisplayRegion(displayID: 1, desktopBounds: rect, pictureRect: rect, isPrimaryView: true, isMouseDisplay: true)
        let frame1 = CapturedFrame(jpegData: Data([1, 2, 3]), pictureSize: rect.size, transform: .init(pictureSize: rect.size, regions: [region], primaryRegion: region), capturedAt: Date(), monotonicSeconds: 1, captureMs: 0, encodeMs: 0, tileDiffScore: 0, cursorPicturePoint: nil, displaySummary: "d1")
        let frame2 = CapturedFrame(jpegData: Data([1, 2, 3]), pictureSize: rect.size, transform: .init(pictureSize: rect.size, regions: [region], primaryRegion: region), capturedAt: Date(), monotonicSeconds: 2, captureMs: 0, encodeMs: 0, tileDiffScore: 0, cursorPicturePoint: nil, displaySummary: "d1")
        var history: [[String: Any]] = [["role": "system", "content": "sys"]]
        XCTAssertEqual(visual.append(frame1, observation: "Turn 1", to: &history), "full")
        history.append(["role": "assistant", "content": "done \"ok\""])
        visual.resetAnchor()
        XCTAssertEqual(visual.append(frame2, observation: "Turn 2", to: &history), "full")
        let images = history.compactMap { $0["content"] as? [[String: Any]] }.flatMap { $0 }.filter { ($0["type"] as? String) == "image_url" }
        XCTAssertEqual(images.count, 1)
    }

    func testAXSummaryTagsAppVsPageGenericallyForAnyWebHost() {
        let appBtn = UIElementNode(id: 2, role: "AXButton", title: "New Tab", frame: CGRect(x: 10, y: 10, width: 40, height: 24))
        let pageBtn = UIElementNode(id: 5, role: "AXButton", title: "Dark Mode", frame: CGRect(x: 800, y: 80, width: 40, height: 24))
        let web = UIElementNode(id: 3, role: "AXWebArea", url: "https://example.org", frame: CGRect(x: 0, y: 50, width: 1000, height: 700), children: [pageBtn])
        let window = UIElementNode(id: 1, role: "AXWindow", frame: CGRect(x: 0, y: 0, width: 1000, height: 750), children: [appBtn, web])
        let snap = AccessibilitySnapshot(appName: "AnyBrowser", bundleID: "com.example.browser", windowTitle: "Example", isSecureInputActive: false, selectedText: nil, focusedElementSummary: nil, root: window, captureMs: 1)
        let summary = snap.renderInteractiveSummary(transform: nil)
        XCTAssertTrue(summary.contains("#2 [app] Button \"New Tab\""))
        XCTAssertTrue(summary.contains("#5 [page] Button \"Dark Mode\""))

        let nativeWindow = UIElementNode(id: 1, role: "AXWindow", frame: CGRect(x: 0, y: 0, width: 1000, height: 750), children: [appBtn])
        let nativeSnap = AccessibilitySnapshot(appName: "Notes", bundleID: "com.apple.Notes", windowTitle: "Notes", isSecureInputActive: false, selectedText: nil, focusedElementSummary: nil, root: nativeWindow, captureMs: 1)
        let nativeSummary = nativeSnap.renderInteractiveSummary(transform: nil)
        XCTAssertFalse(nativeSummary.contains("[app]"))
        XCTAssertTrue(nativeSummary.contains("#2 Button \"New Tab\""))
    }

    func testControlOnOffStatesAndExactBurstRepeatDetection() {
        let titleOn = UIElementNode(id: 10, role: "AXCheckBox", title: "Title", value: "1", frame: CGRect(x: 900, y: 220, width: 60, height: 20))
        let altOff = UIElementNode(id: 11, role: "AXCheckBox", title: "Alternating Row Color", value: "0", frame: CGRect(x: 900, y: 510, width: 120, height: 20))
        let formatOn = UIElementNode(id: 12, role: "AXRadioButton", title: "Format", value: "1", frame: CGRect(x: 1000, y: 40, width: 50, height: 24))
        let window1 = UIElementNode(id: 1, role: "AXWindow", frame: CGRect(x: 0, y: 0, width: 1080, height: 700), children: [titleOn, altOff, formatOn])
        let snap1 = AccessibilitySnapshot(appName: "Numbers", bundleID: "com.apple.Numbers", windowTitle: "Sheet", isSecureInputActive: false, selectedText: nil, focusedElementSummary: nil, root: window1, captureMs: 1)
        let summary1 = snap1.renderInteractiveSummary(transform: nil)
        XCTAssertTrue(summary1.contains("#10 CheckBox [on] \"Title\""))
        XCTAssertTrue(summary1.contains("#11 CheckBox [off] \"Alternating Row Color\""))
        XCTAssertTrue(summary1.contains("#12 RadioButton [on] \"Format\""))

        var feedback = ActionFeedback()
        _ = feedback.observe(window: "Numbers/Sheet", controls: summary1, revision: 1)
        feedback.record(.click(button: .left, count: 1, point: CGPoint(x: 951, y: 519)))

        let altOn = UIElementNode(id: 11, role: "AXCheckBox", title: "Alternating Row Color", value: "1", frame: CGRect(x: 900, y: 510, width: 120, height: 20))
        let window2 = UIElementNode(id: 1, role: "AXWindow", frame: CGRect(x: 0, y: 0, width: 1080, height: 700), children: [titleOn, altOn, formatOn])
        let summary2 = AccessibilitySnapshot(appName: "Numbers", bundleID: "com.apple.Numbers", windowTitle: "Sheet", isSecureInputActive: false, selectedText: nil, focusedElementSummary: nil, root: window2, captureMs: 1).renderInteractiveSummary(transform: nil)
        let afterToggle = feedback.observe(window: "Numbers/Sheet", controls: summary2, revision: 1)
        XCTAssertTrue(afterToggle.contains("Appeared: [on] Alternating Row Color"))
        XCTAssertFalse(afterToggle.contains("Same window and control labels."))

        // Repeating the exact same action immediately triggers loop warning
        feedback.record(.click(button: .left, count: 1, point: CGPoint(x: 951, y: 519)))
        let afterRepeat = feedback.observe(window: "Numbers/Sheet", controls: summary2, revision: 1)
        XCTAssertTrue(afterRepeat.contains("Possible loop."))

        // TurnRoute escalates on Turn 1 creative prompts and immediately on noChange
        let cfg = EngineConfiguration(provider: .openRouter, model: "deepseek/deepseek-v4.1-flash-1214:nitro")
        XCTAssertEqual(TurnRoute(cfg, turn: 1, failures: 0, loop: false, goal: "Ok, kannst du das bitte besser aussehen lassen?", dialog: false).effort, .low)
        XCTAssertEqual(TurnRoute(cfg, turn: 3, failures: 0, loop: false, goal: "task", dialog: false, noChange: true).effort, .low)
        XCTAssertEqual(TurnRoute(cfg, turn: 3, failures: 0, loop: false, goal: "task", dialog: false, noChange: false).effort, .none)
    }

    func testAtWrappedCoordinatesSimpleQuotedTextAndRepeatedTypingDetection() {
        let parser = StreamingCommandParser()
        XCTAssertEqual(parser.parseCompletedLine("click @(654,51)"), .click(button: .left, count: 1, point: CGPoint(x: 654, y: 51)))
        XCTAssertEqual(parser.parseCompletedLine("click (750,360) double"), .click(button: .left, count: 2, point: CGPoint(x: 750, y: 360)))
        XCTAssertEqual(parser.parseCompletedLine("move @(120,240)"), .move(x: 120, y: 240, relative: false, speed: nil))
        XCTAssertEqual(parser.parseCompletedLine("text \"KI 2026\""), .text("KI 2026"))
        XCTAssertEqual(parser.parseCompletedLine("text He said \"hi\""), .text("He said \"hi\""))
        XCTAssertEqual(parser.parseCompletedLine("text \"a\" and \"b\""), .text("\"a\" and \"b\""))

        var feedback = ActionFeedback()
        _ = feedback.observe(window: "Keynote/Slide", controls: "#1 Button \"Play\" @(10,10)", revision: 1)
        feedback.record(.click(button: .left, count: 2, point: CGPoint(x: 750, y: 360)))
        feedback.record(.text("KI 2026"))
        let first = feedback.observe(window: "Keynote/Slide", controls: "#1 Button \"Play\" @(10,10)", revision: 1)
        XCTAssertFalse(first.contains("Possible loop."))
        XCTAssertFalse(first.contains("KI 2026")) // never echo raw typed text

        // Even with a different click coordinate, typing the exact same text again flags a loop immediately
        feedback.record(.click(button: .left, count: 2, point: CGPoint(x: 760, y: 385)))
        feedback.record(.text("KI 2026"))
        let second = feedback.observe(window: "Keynote/Slide", controls: "#1 Button \"Play\" @(10,10)", revision: 1)
        XCTAssertTrue(second.contains("Possible loop."))
        XCTAssertFalse(second.contains("KI 2026"))
    }

    func testSmartAXWrapperRefinementAndUnreliableComboBoxSuppression() {
        // 1. Tall AXLink wrapping site header + H3 title should report the H3 title center, not empty gap above it!
        let heading = UIElementNode(id: 101, role: "AXHeading", title: "Today's Wordle answer", frame: CGRect(x: 240, y: 170, width: 340, height: 20))
        let tallLink = UIElementNode(id: 100, role: "AXLink", title: "Today's Wordle answer", frame: CGRect(x: 240, y: 135, width: 360, height: 55), children: [heading])
        // 2. Bogus 267px-tall web ComboBox portal with no tight child must suppress poisoned coordinates!
        let badCombo = UIElementNode(id: 102, role: "AXComboBox", title: "Bestehenden Mandanten übernehmen", value: "Mandanten suchen …", frame: CGRect(x: 291, y: 84, width: 465, height: 267))
        // 3. Native browser sidebar AXList tab row should be exposed with exact coordinates!
        let sidebarTab = UIElementNode(id: 103, role: "AXStaticText", title: "The Password Game", frame: CGRect(x: 12, y: 632, width: 120, height: 18))
        let sidebarList = UIElementNode(id: 104, role: "AXList", frame: CGRect(x: 0, y: 80, width: 150, height: 600), children: [sidebarTab])
        let web = UIElementNode(id: 3, role: "AXWebArea", url: "https://example.org", frame: CGRect(x: 150, y: 50, width: 930, height: 650), children: [tallLink, badCombo])
        let window = UIElementNode(id: 1, role: "AXWindow", frame: CGRect(x: 0, y: 0, width: 1080, height: 700), children: [sidebarList, web])
        let snap = AccessibilitySnapshot(appName: "Browser", bundleID: "com.example.browser", windowTitle: "Test", isSecureInputActive: false, selectedText: nil, focusedElementSummary: nil, root: window, captureMs: 1)
        let summary = snap.renderInteractiveSummary(transform: nil)

        XCTAssertTrue(summary.contains("#100 [page] Link \"Today's Wordle answer\" @(410,180)"), summary)
        XCTAssertTrue(summary.contains("#102 [page] ComboBox value=Mandanten suchen … \"Bestehenden Mandanten übernehmen\" [pos unreliable — use click_text]"), summary)
        XCTAssertTrue(summary.contains("#103 [app] TabItem \"The Password Game\" @(72,641)"), summary)
    }

    func testClickTextParsingVisionOCRAndMissedClickLoupe() throws {
        let parser = StreamingCommandParser()
        XCTAssertEqual(parser.parseCompletedLine("click_text \"Show Full Answer\""),
                       .clickText(query: "Show Full Answer", button: .left, count: 1, near: nil))
        XCTAssertEqual(parser.parseCompletedLine("click_text double \"Title\" near 750,360"),
                       .clickText(query: "Title", button: .left, count: 2, near: CGPoint(x: 750, y: 360)))
        XCTAssertEqual(parser.parseCompletedLine("click_text right \"Mandanten suchen\" near @(550,340)"),
                       .clickText(query: "Mandanten suchen", button: .right, count: 1, near: CGPoint(x: 550, y: 340)))

        // Render a crisp 600x400 synthetic UI image with "Show Full Answer" at top-left Y=200 (CG Y=200)
        let w = 600, h = 400
        let ctx = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 26, nil)
        let attrs: [CFString: Any] = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: CGColor(red: 0, green: 0, blue: 0, alpha: 1)]
        let line = CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, "Show Full Answer" as CFString, attrs as CFDictionary)!)
        ctx.textPosition = CGPoint(x: 180, y: 190) // bottom-left y=190 -> top-left y ≈ 200
        CTLineDraw(line, ctx)
        let img = try XCTUnwrap(ctx.makeImage())

        // Verify on-device Vision OCR locates the text accurately
        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        let match = try XCTUnwrap(ScreenCaptureManager.locateText("Show Full Answer", in: img, bounds: bounds))
        XCTAssertTrue(abs(match.desktopPoint.x - 295) < 40, "Unexpected OCR X: \(match.desktopPoint.x)")
        XCTAssertTrue(abs(match.desktopPoint.y - 200) < 25, "Unexpected OCR Y: \(match.desktopPoint.y)")

        // Encode as JPEG and verify missedClickLoupe attaches a 2x magnified crosshair crop
        let jpegData = NSMutableData()
        let dst = try XCTUnwrap(CGImageDestinationCreateWithData(jpegData as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dst, img, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dst))

        let loupe = try XCTUnwrap(VisualContext.missedClickLoupe(in: jpegData as Data, at: CGPoint(x: 295, y: 200), pictureSize: CGSize(width: w, height: h)))
        XCTAssertGreaterThan(loupe.jpeg.count, 500)
        XCTAssertTrue(loupe.bounds.contains(CGPoint(x: 295, y: 200)))

        var visual = VisualContext()
        let region = DisplayRegion(displayID: 1, desktopBounds: bounds, pictureRect: bounds, isPrimaryView: true, isMouseDisplay: true)
        let frame = CapturedFrame(jpegData: jpegData as Data, pictureSize: bounds.size, transform: .init(pictureSize: bounds.size, regions: [region], primaryRegion: region), capturedAt: Date(), monotonicSeconds: 1, captureMs: 0, encodeMs: 0, tileDiffScore: 0, cursorPicturePoint: nil, displaySummary: "d1")
        var messages: [[String: Any]] = [["role": "system", "content": "sys"]]
        _ = visual.append(frame, observation: "Turn 2", to: &messages, missedClick: CGPoint(x: 295, y: 200))
        let content = try XCTUnwrap(messages.last?["content"] as? [[String: Any]])
        let imageItems = content.filter { ($0["type"] as? String) == "image_url" }
        XCTAssertEqual(imageItems.count, 2) // full screen + 2x missed-click loupe
        let text = try XCTUnwrap(content.first?["text"] as? String)
        XCTAssertTrue(text.contains("Auto-zoom (2x)"))
    }

    func testActivityNarratorAndNearestAXTargetLabel() {
        let formatBtn = UIElementNode(id: 50, role: "AXRadioButton", title: "Format", frame: CGRect(x: 995, y: 40, width: 42, height: 22))
        let bigWrapper = UIElementNode(id: 51, role: "AXComboBox", title: "Giant", frame: CGRect(x: 290, y: 80, width: 465, height: 267))
        let root = UIElementNode(id: 1, role: "AXWindow", frame: CGRect(x: 0, y: 0, width: 1080, height: 700), children: [formatBtn, bigWrapper])
        XCTAssertEqual(root.nearestLabel(to: CGPoint(x: 1015, y: 51), transform: nil), "Format")
        XCTAssertNil(root.nearestLabel(to: CGPoint(x: 524, y: 217), transform: nil)) // skips giant unreliable wrapper!

        XCTAssertEqual(ActivityNarrator.describe(.click(button: .left, count: 1, point: CGPoint(x: 1015, y: 51)), targetLabel: "Format", appName: "Numbers").text, "Clicking \"Format\"")
        XCTAssertEqual(ActivityNarrator.describe(.clickText(query: "Mandanten suchen", button: .left, count: 1, near: nil)).text, "Finding & clicking \"Mandanten suchen\"")
        XCTAssertEqual(ActivityNarrator.describe(.press(keys: ["cmd", "shift", "t"])).text, "Pressing ⌘⇧T")
        XCTAssertEqual(ActivityNarrator.describe(.openURL("https://www.neal.fun/password-game/")).text, "Opening neal.fun…")
        XCTAssertTrue(ActivityNarrator.describe(.local(.waitFor(.settled, ""))).isPassiveWait)
        XCTAssertEqual(ActivityNarrator.extractThoughtHeadline(from: "Okay, I see the dialog. Let's click the Format button to style the table."), "Let's click the Format button to style the table")
    }

    func testVoiceIntentStopInterruptAndNonBlockingSteer() {
        // Hard stop words trigger immediately on partial transcript
        for phrase in ["Stop", "Stopp!", "abbrechen", "hör auf", "Cancel", "stop everything"] {
            XCTAssertEqual(VoiceIntent.classifyPartial(phrase), .stop, phrase)
            XCTAssertEqual(VoiceIntent.classifyFinal(phrase), .stop, phrase)
        }
        // Course-correction / pause markers interrupt immediately on partial transcript,
        // then flush as steering once the user finishes their correction!
        for phrase in ["Warte mal, nimm lieber blau", "Nein, den anderen Button", "Nee nicht da", "Wait hold on", "Halt!", "Actually use Safari"] {
            XCTAssertEqual(VoiceIntent.classifyPartial(phrase), .interrupt, phrase)
            XCTAssertEqual(VoiceIntent.classifyFinal(phrase), .steer, phrase)
        }
        // Normal talk-while-working guidance NEVER interrupts mid-sentence!
        for phrase in ["Mach die Tabelle noch ein bisschen breiter", "Nimm lieber blau für die Kopfzeile", "Scroll ein Stück weiter runter", "Open Notes afterwards"] {
            XCTAssertEqual(VoiceIntent.classifyPartial(phrase), .steer, phrase)
            XCTAssertEqual(VoiceIntent.classifyFinal(phrase), .steer, phrase)
        }
    }

    func testAXSnapshotterNeverQueriesOwnProcessPID() {
        let snapshotter = AXSnapshotter()
        let snap = snapshotter.captureSnapshot(for: NSRunningApplication.current)
        XCTAssertNil(snap.root)
        XCTAssertTrue(snapshotter.appMenuTitles(getpid()).isEmpty)
        XCTAssertNil(snapshotter.liveNode(1, pid: getpid()))
    }

    func testVoiceAudioBufferWAVEncodingVADAndSilenceFilter() {
        // 1. Valid 16 kHz 16-bit mono WAV header & size
        let tone: [Int16] = (0..<4_000).map { i in
            Int16(sin(Double(i) * 0.12) * 12_000.0)
        }
        let wav = VoiceAudioBuffer.encodeWAV(samples: tone, sampleRate: 16_000)
        XCTAssertEqual(wav.count, 44 + tone.count * 2)
        XCTAssertEqual(String(decoding: wav[0..<4], as: UTF8.self), "RIFF")
        XCTAssertEqual(String(decoding: wav[8..<12], as: UTF8.self), "WAVE")
        XCTAssertEqual(String(decoding: wav[12..<16], as: UTF8.self), "fmt ")
        XCTAssertEqual(String(decoding: wav[36..<40], as: UTF8.self), "data")
        XCTAssertTrue(VoiceAudioBuffer.hasSpeechEnergy(tone))
        XCTAssertFalse(VoiceAudioBuffer.hasSpeechEnergy([Int16](repeating: 0, count: 4_000)))

        // 2. Resampling 48 kHz -> 16 kHz produces 1/3 frame count
        let src48k: [Float] = (0..<4_800).map { i in sinf(Float(i) * 0.05) * 0.5 }
        let resampled = src48k.withUnsafeBufferPointer { ptr in
            VoiceAudioBuffer.resampleTo16kMono(channelData: ptr.baseAddress!, frameCount: src48k.count, inputSampleRate: 48_000)
        }
        XCTAssertEqual(resampled.count, 1_600)

        // 3. Pre-roll + adaptive VAD: soft desk speech (rms 0.025) triggers speaking,
        // brief 0.65s pause does NOT chop mid-sentence, 0.95s silence emits .speechEnded ONCE.
        let buffer = VoiceAudioBuffer()
        let quietChunk = [Int16](repeating: 10, count: 1_600)
        let speechChunk: [Int16] = (0..<2_000).map { i in Int16(sin(Double(i) * 0.15) * 9_000.0) }
        XCTAssertEqual(buffer.appendSamples(quietChunk, rms: 0.005, now: 10.0), .idle)
        XCTAssertEqual(buffer.appendSamples(speechChunk, rms: 0.025, now: 10.1), .speaking)
        XCTAssertEqual(buffer.appendSamples(speechChunk, rms: 0.030, now: 10.4), .speaking)
        // Brief mid-sentence pause (0.65 s) keeps speaking instead of chopping German/English sentences!
        XCTAssertEqual(buffer.appendSamples(quietChunk, rms: 0.005, now: 11.05), .speaking)
        // Full end-of-utterance pause (0.95 s) emits .speechEnded once
        XCTAssertEqual(buffer.appendSamples(quietChunk, rms: 0.005, now: 11.35), .speechEnded)
        // Subsequent quiet chunk does NOT spam duplicate .speechEnded
        XCTAssertEqual(buffer.appendSamples(quietChunk, rms: 0.005, now: 11.40), .speaking)

        let drained = buffer.drainWAVIfSubstantial()
        XCTAssertNotNil(drained)
        // Includes pre-roll (1600) + 2 speech chunks (4000) + 3 trailing quiet chunks (4800) = 10400 samples
        let expectedBytes = 44 + 10_400 * 2
        XCTAssertEqual(drained?.count, expectedBytes)
        // Draining again when empty returns nil
        XCTAssertNil(buffer.drainWAVIfSubstantial())

        // 4. Pure silence even when marked active is rejected
        buffer.markSpeechDetected(now: 20.0)
        _ = buffer.appendSamples([Int16](repeating: 0, count: 4_000), rms: 0.0, now: 20.3)
        XCTAssertNil(buffer.drainWAVIfSubstantial())
    }

    func testCloudTranscriberBuildRequestDefaultsAndGroqPreference() throws {
        let wav = VoiceAudioBuffer.encodeWAV(samples: [1000, -1000, 1000, -1000])

        let defaultConfig = VoiceTranscriptionConfig(mode: .hybridOpenRouter, model: "", openRouterApiKey: "sk-or-test")
        XCTAssertTrue(defaultConfig.usesCloudSTT)
        XCTAssertEqual(defaultConfig.model, VoiceTranscriptionConfig.defaultModel)
        XCTAssertEqual(defaultConfig.language, .auto)
        let req = try CloudTranscriber.buildRequest(wavData: wav, config: defaultConfig)
        XCTAssertEqual(req.url?.absoluteString, "https://openrouter.ai/api/v1/audio/transcriptions")
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer sk-or-test")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(req.httpBody)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "mistralai/voxtral-mini-transcribe-3-0")
        XCTAssertNil(body["language"])
        let inputAudio = try XCTUnwrap(body["input_audio"] as? [String: Any])
        XCTAssertEqual(inputAudio["format"] as? String, "wav")
        XCTAssertEqual(inputAudio["data"] as? String, wav.base64EncodedString())
        XCTAssertNil(body["provider"])

        // Explicit German language hint passes language: "de"
        let deConfig = VoiceTranscriptionConfig(mode: .hybridOpenRouter, language: .german, openRouterApiKey: "sk-or-test")
        let deReq = try CloudTranscriber.buildRequest(wavData: wav, config: deConfig)
        let deBody = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(deReq.httpBody)) as? [String: Any])
        XCTAssertEqual(deBody["language"] as? String, "de")

        // Whisper v3 turbo prefers Groq for lowest latency
        let whisperConfig = VoiceTranscriptionConfig(mode: .hybridOpenRouter, model: "openai/whisper-large-v3-turbo", openRouterApiKey: "sk-or-test")
        let whisperReq = try CloudTranscriber.buildRequest(wavData: wav, config: whisperConfig)
        let whisperBody = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(whisperReq.httpBody)) as? [String: Any])
        let provider = try XCTUnwrap(whisperBody["provider"] as? [String: Any])
        XCTAssertEqual(provider["order"] as? [String], ["groq"])
        XCTAssertEqual(provider["sort"] as? String, "latency")

        // Offline mode disables cloud STT
        let offlineConfig = VoiceTranscriptionConfig(mode: .appleOnDevice, openRouterApiKey: "sk-or-test")
        XCTAssertFalse(offlineConfig.usesCloudSTT)
    }

    func testClefDecisionRequestParsingAndSemanticAwaitDSL() throws {
        // 1. Semantic await DSL parsing (quoted and explicit `semantic`)
        XCTAssertEqual(LocalCommand.parse("await", "\"Thread finished working\""), .waitFor(.semantic, "Thread finished working"))
        XCTAssertEqual(LocalCommand.parse("await", "semantic \"Search results loaded\""), .waitFor(.semantic, "Search results loaded"))
        XCTAssertEqual(LocalCommand.parse("await", "unknown_token"), .invalid)
        XCTAssertEqual(LocalCommand.parse("await", "\"\""), .invalid)

        let summary = ActivityNarrator.describe(.local(.waitFor(.semantic, "Thread finished working")))
        XCTAssertEqual(summary.text, "Waiting: Thread finished working")
        XCTAssertFalse(summary.isPassiveWait)

        // 2. OpenRouter /api/v1/decisions request schema
        let fakeJpeg = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let req = try ClefDecisionClient.buildRequest(
            stateText: "Test screenshot",
            images: [fakeJpeg],
            questions: [
                "ready": .noul(instructions: "Is it ready?"),
                "state": .choice(instructions: "State?", criteria: ["clear": "Ready", "loading": "Spinner"]),
            ],
            apiKey: "sk-or-clef"
        )
        XCTAssertEqual(req.url?.absoluteString, "https://openrouter.ai/api/v1/decisions")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer sk-or-clef")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(req.httpBody)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "cloudflare/clef-2")
        let state = try XCTUnwrap(body["state"] as? [[String: Any]])
        XCTAssertEqual(state.count, 2)
        let questions = try XCTUnwrap(body["questions"] as? [String: [String: Any]])
        XCTAssertEqual(questions["ready"]?["type"] as? String, "noul")
        XCTAssertEqual(questions["state"]?["type"] as? String, "choice")
        XCTAssertNotNil(questions["state"]?["criteria"])

        // 3. Response parsing matches live OpenRouter Clef 2 format
        let sampleJSON = """
        {"model":"cloudflare/clef-2-20261211","answers":{"condition_met":{"type":"noul","noul":0.89},"blocker":{"type":"choice","choice":"cookie_or_popup","probabilities":{"clear":0.06,"cookie_or_popup":0.91},"confidence":0.84}},"usage":{"input_tokens":1163,"output_tokens":0,"cost":0.00027912}}
        """
        let parsed = try ClefDecisionClient.parseResponse(data: Data(sampleJSON.utf8), latencyMs: 420)
        XCTAssertEqual(parsed.nouls["condition_met"]?.probability ?? 0, 0.89, accuracy: 0.001)
        XCTAssertEqual(parsed.choices["blocker"]?.choice, "cookie_or_popup")
        XCTAssertEqual(parsed.choices["blocker"]?.confidence ?? 0, 0.84, accuracy: 0.001)
        XCTAssertEqual(parsed.costUSD ?? 0, 0.00027912, accuracy: 0.000001)
    }

    @MainActor
    func testCalmActivityBarPreventsFlickerAndKeepsPreviousBreadcrumb() {
        let model = ComposerViewModel()
        model.setActivity(.observing, icon: "eye", text: "Looking at Safari…", step: 1, priority: .low)
        XCTAssertEqual(model.liveActivity?.text, "Looking at Safari…")
        XCTAssertNil(model.previousActivity)

        // High-priority real action shows immediately (since observing is low-priority boilerplate, no junk breadcrumb)
        model.setActivity(.acting, icon: "cursorarrow.click", text: "Clicking \"Search\"", step: 1, priority: .high)
        XCTAssertEqual(model.liveActivity?.text, "Clicking \"Search\"")
        XCTAssertNil(model.previousActivity)

        // Immediate low-priority "Checking Safari…" boilerplate MUST NOT overwrite the readable real action!
        model.setActivity(.observing, icon: "eye", text: "Checking Safari…", step: 2, priority: .low)
        XCTAssertEqual(model.liveActivity?.text, "Clicking \"Search\"")
        XCTAssertEqual(model.liveActivity?.step, 2)

        // High-priority reflex glides the completed real action into `previousActivity` breadcrumb!
        model.setActivity(.reflex, icon: "bolt.fill", text: "Popup / cookie banner detected", step: 2, priority: .high)
        XCTAssertEqual(model.liveActivity?.text, "Popup / cookie banner detected")
        XCTAssertEqual(model.previousActivity, "Clicking \"Search\"")

        model.resetActivityTrail()
        XCTAssertNil(model.liveActivity)
        XCTAssertNil(model.previousActivity)
    }
}

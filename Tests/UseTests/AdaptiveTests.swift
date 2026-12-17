import ActionDSL
import CaptureCore
@testable import CerebrasEngine
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

final class AdaptiveTests: XCTestCase {
    func testChannelChangeBoundToLastUserQuestion() throws {
        let prompt = "Gibt es gute, schnelle KI Modelle von OpenAI, zum Beispiel in Ultrafast Modus oder so?"
        let request = "Dann schau doch im Browser nach"
        guard case let .search(scope) = BrowserFollowUp.resolve(request, previous: prompt, age: 7) else {
            return XCTFail("Missed direct follow-up")
        }
        XCTAssertEqual(scope.subject, prompt)
        XCTAssertEqual(scope.query, String(prompt.dropLast()))
        XCTAssertTrue(scope.matches(title: scope.query + " - Google Suche", values: []))
        XCTAssertTrue(scope.matches(title:nil, values:[scope.url.absoluteString]))
        XCTAssertFalse(scope.matches(title:"Unrelated application", values:[]))
        XCTAssertTrue(scope.permits(.openURL(scope.url.absoluteString), launching:true))
        XCTAssertFalse(scope.permits(.openURL("https://example.com/other"), launching:true))
        for action in [DesktopAction.vfs(.historyRecent(limit:8)), .openApp("Other"), .text("unrelated"), .press(keys:["return"]), .openURL(scope.url.absoluteString)] {
            XCTAssertFalse(scope.permits(action, launching:false))
        }
        XCTAssertTrue(scope.permits(.done(summary:"OK"),launching:false))
        for prior in [nil, "Was ist das?", "Wer hat mir auf Slack geschrieben?", "Open Notes", "Was ist mein Passwort?"] {
            XCTAssertEqual(BrowserFollowUp.resolve(request,previous:prior,age:1),.clarify)
        }
        XCTAssertEqual(BrowserFollowUp.resolve(request,previous:prompt,age:301),.clarify)
        XCTAssertEqual(BrowserFollowUp.resolve("Such im Browser nach Fahrrädern",previous:prompt,age:1),.independent)
    }

    func testProductResearchUsesOnlyUserWordsAndGuardsFailure() {
        var scope = ResearchScope()
        let goal = "Schau mal bitte nach dem besten, günstigen DDR5-Ram, den es im Moment gibt"
        XCTAssertEqual(scope.approvedQuery("günstigster DDR5 RAM Preisvergleich aktuell Deutschland 2026",requests:[goal]),"DDR5 Ram")
        scope.lookupFailed()
        XCTAssertFalse(scope.permits(.openURL("https://example.org")))
        XCTAssertFalse(scope.permits(.text("private")))
        XCTAssertTrue(scope.permits(.done(summary:"Lookup failed")))
        XCTAssertNil(scope.approvedQuery("Flyer günstig", requests:["Finde günstige Flyer in Slack"]))
        scope.userSteered()
        XCTAssertTrue(scope.permits(.openApp("Safari")))
    }

    func testMarkupCannotBecomeAnswerOrArbitraryAction() {
        let parser = StreamingCommandParser()
        XCTAssertEqual(parser.parseCompletedLine("<target>click 855,160</target>"),.click(button:.left,count:1,point:CGPoint(x:855,y:160)))
        for text in ["<target>click</target>", "<target>press return</target>", "<target>click 45,67</target> text data"] {
            XCTAssertTrue(StreamingCommandParser.containsToolMarkup(text))
            XCTAssertNil(parser.parseCompletedLine(text))
        }
        XCTAssertTrue(StreamingCommandParser.containsToolMarkup("<\u{200B}｜DSML｜ calls>"))
        var stream = NativeCommandStream()
        XCTAssertEqual(stream.feed(#"{"commands":["done \"A\npress return\""]}"#), [#"done "A\npress return""#])
    }

    func testReasoningAndNativeRouting() throws {
        for (model, expected) in [("deepseek/deepseek-v4.1-flash-1214:nitro","none"),
                                  ("thinkingmachines/inkling-2-small","minimal"),
                                  ("meta/muse-ember-1.1","minimal"),
                                  ("anthropic/claude-haiku-5.5","none")] {
            let config = EngineConfiguration(provider:.openRouter, apiKey:"test", model:model)
            XCTAssertTrue(config.usesNativeDesktopTool)
            let request = try CerebrasEngine(configuration:config).buildRequest(messages:[], cacheKey:"test",reasoningEffort:.none,includeDesktopTool:true)
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String:Any])
            XCTAssertNotNil(body["tools"])
            XCTAssertEqual(body["tool_choice"] as? String,"required")
            XCTAssertEqual((body["reasoning"] as? [String:String])?["effort"],expected)
        }
        var config = EngineConfiguration(provider:.openRouter,model:"unlisted")
        XCTAssertFalse(config.usesNativeDesktopTool)
        config.desktopProtocol = .native
        XCTAssertTrue(config.usesNativeDesktopTool)
        config.desktopProtocol = .text
        XCTAssertFalse(config.usesNativeDesktopTool)
    }

    func testEscalateAndReturnWithoutBypassingPinnedProvider() {
        var config = EngineConfiguration(provider:.openRouter)
        func route(_ failures: Int, loop: Bool = false) -> TurnRoute {
            TurnRoute(config,turn:5,failures:failures,loop:loop,goal:"task",dialog:false)
        }
        XCTAssertEqual(route(0).effort,.none)
        XCTAssertEqual(route(1).effort,.low)
        XCTAssertEqual(route(0,loop:true).effort,.high)
        XCTAssertEqual(route(2).effort,.high)
        XCTAssertEqual(route(3).model,config.recoveryModel)
        XCTAssertEqual(route(0).model,config.model)
        config.openRouterRouting = .customOnly
        XCTAssertEqual(route(3).model,config.model)
        config.openRouterRouting = .autoLatency
        config.automaticRouting = false
        XCTAssertEqual(route(3).model,config.model)
        XCTAssertEqual(route(3).effort,.none)
        config.automaticRouting = true
        let gameRoute = TurnRoute(config, turn: 4, failures: 0, loop: false, goal: "Spiele Spiel", dialog: false, gameplay: true)
        XCTAssertEqual(gameRoute.effort, .medium)
        XCTAssertEqual(gameRoute.reason, "gameplay")
    }

    func testSwitchModelPreservesHistoryAndForcesFullFrame() throws {
        let base = EngineConfiguration(provider: .openRouter, apiKey: "test", model: "thinkingmachines/inkling-2-small:nitro")
        let engine = CerebrasEngine(configuration: base)
        engine.resetSession(pictureSize: CGSize(width: 1080, height: 700), cursorSpeed: .balanced, memoryPreamble: "")
        engine.appendUserSteeringText("Hold Q then add O")
        XCTAssertEqual(engine.messageCount, 2)

        var recovery = base
        recovery.model = "anthropic/claude-haiku-5.5"
        engine.switchModel(to: recovery)
        XCTAssertEqual(engine.configuration.model, "anthropic/claude-haiku-5.5")
        XCTAssertEqual(engine.messageCount, 2)
        let transcript = engine.transcriptForTesting()
        XCTAssertTrue(String(describing: transcript).contains("Hold Q then add O"))
    }

    func testLocalIntentAndSpeculation() throws {
        let goal = "Öffne Notes und suche nach Listen"
        let action = try XCTUnwrap(LocalIntent.command(goal,installed:{$0 == "Notes"},uniqueControl:{_ in false}))
        XCTAssertEqual(action,.openApp("Notes"))
        XCTAssertFalse(LocalIntent.standalone(action,goal:goal))
        XCTAssertTrue(LocalIntent.standalone(action,goal:"Öffne Notes"))
        XCTAssertNil(LocalIntent.command("Klicke auf Ding",installed:{_ in false},uniqueControl:{_ in false}))
        XCTAssertNil(PredictedControl("tab Delete",goal:goal))
        XCTAssertNil(PredictedControl("text Notes",goal:goal))
        let candidate = try XCTUnwrap(PredictedControl("focus Search",goal:goal))
        XCTAssertEqual(candidate.verifiedAction(role:"AXTextField",matches:1,sameDestination:true,sameRevision:true,secure:false),.local(.focus("Search")))
        for invalid in 0..<5 {
            XCTAssertNil(candidate.verifiedAction(role:invalid == 0 ? "AXButton" : "AXTextField",matches:invalid == 1 ? 2 : 1,
                sameDestination:invalid != 2,sameRevision:invalid != 3,secure:invalid == 4))
        }
    }

    func testMotionLearnsResponsiveControlAndRejectsRepeatedStaticInput() throws {
        XCTAssertTrue(ContinuousControl.enabled("try playing this game please"))
        XCTAssertFalse(ContinuousControl.enabled("Explain playing this game"))
        XCTAssertFalse(ContinuousControl.enabled("Stop playing this game"))
        XCTAssertFalse(ContinuousControl.enabled("Play this song"))
        var motion = MotionFeedback(), still = MotionFeedback()
        let width = MotionFeedback.width
        let grid = (0..<(width * MotionFeedback.height)).map { UInt8(truncatingIfNeeded: ($0 &* 131 &* $0) >> 6) }
        for shift in 0...5 {
            still.observe(grid)
            motion.observe(grid.indices.map { $0 >= shift ? grid[$0-shift] : 0 })
        }
        XCTAssertEqual(still.signal,"mostly static")
        XCTAssertTrue(motion.signal.contains("right"),motion.signal)
        var control = ContinuousControl()
        let probe = try XCTUnwrap(control.probe("j"))
        control.record(probe,motion:motion)
        XCTAssertEqual(control.probe("j")?.rhythm.cycles,2)
        control.record(probe,motion:still)
        control.record(probe,motion:still)
        XCTAssertNil(control.probe("j"))
        XCTAssertNotNil(control.probe("k"))
    }

    func testNumericCalibrationRejectsAmbiguousReadingsAndEstimatesCorrection() throws {
        var readings = ControlReadouts()
        let plan = try XCTUnwrap(PracticePlan("1 k:1000"))
        XCTAssertFalse(readings.observe(["Offset: 4 px", "Offset: 7 px"]).contains("offset"))
        _ = readings.observe(["Horizontal error: 120 px • Distance: 15 m"])
        readings.record(plan)
        let result = readings.observe(["Horizontal error: −30 px • Distance: 15 m"])
        XCTAssertTrue(result.contains("overshot"),result)
        XCTAssertTrue(result.contains("200 ms opposite direction"),result)
        readings.record(plan)
        XCTAssertTrue(readings.observe(["Horizontal error: 0 px"]).contains("centered"))
        XCTAssertFalse(readings.observe(["Horizontal error: 130 px"]).contains("→ 130.0"))
    }

    @MainActor
    func testContinuousPhasesDoNotRetapAndStopWithinPhase() async throws {
        var events = [String]()
        let short = try XCTUnwrap(Rhythm("3 j:35"))
        try await short.play(shouldStop:{false},send:{events.append(($1 ? "+" : "-") + $0)})
        XCTAssertEqual(events,["+j","-j"])
        events.removeAll()
        let long = try XCTUnwrap(Rhythm("2 k:1500"))
        let start = ContinuousClock.now
        try await long.play(shouldStop:{start.duration(to:.now) > .milliseconds(90)},send:{events.append(($1 ? "+" : "-") + $0)})
        XCTAssertLessThan(start.duration(to:.now),.milliseconds(400))
        XCTAssertEqual(events,["+k","-k"])
    }

    func testCropLocationAndHistoryAfterLongStaticRun() throws {
        let bounds = CGRect(x:0,y:0,width:960,height:600)
        let region = DisplayRegion(displayID:1,desktopBounds:bounds,pictureRect:bounds,isPrimaryView:true,isMouseDisplay:true)
        func frame(_ x: Int, display: String = "one") throws -> CapturedFrame {
            let context = try XCTUnwrap(CGContext(data:nil,width:960,height:600,bitsPerComponent:8,bytesPerRow:3840,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(gray:0,alpha:1)
            context.fill(bounds)
            context.setFillColor(gray:1,alpha:1)
            context.fill(CGRect(x:x,y:490,width:28,height:20))
            let data = NSMutableData()
            let dst = try XCTUnwrap(CGImageDestinationCreateWithData(data,UTType.jpeg.identifier as CFString,1,nil))
            CGImageDestinationAddImage(dst,try XCTUnwrap(context.makeImage()),nil)
            XCTAssertTrue(CGImageDestinationFinalize(dst))
            return CapturedFrame(jpegData:data as Data,pictureSize:bounds.size,transform:.init(pictureSize:bounds.size,regions:[region],primaryRegion:region),capturedAt:Date(),monotonicSeconds:1,captureMs:0,encodeMs:0,tileDiffScore:0,cursorPicturePoint:nil,displaySummary:display)
        }
        let first = try frame(100), second = try frame(140)
        let patch = try XCTUnwrap(VisualContext.patch(from:first.jpegData,to:second.jpegData))
        XCTAssertTrue(patch.bounds.contains(CGPoint(x:150,y:100)))
        XCTAssertFalse(patch.bounds.contains(CGPoint(x:150,y:500)))
        var visual = VisualContext(), messages: [[String:Any]] = [["role":"system","content":"instructions"]]
        func count() -> Int {
            messages.compactMap { $0["content"] as? [[String:Any]] }.flatMap { $0 }.filter { $0["type"] as? String == "image_url" }.count
        }
        XCTAssertEqual(visual.append(first,observation:"User goal: goal\nFrame time: 1",to:&messages),"full")
        XCTAssertEqual(visual.append(second,observation:"Frame time: 2",to:&messages),"crop")
        for _ in 0..<12 {
            XCTAssertEqual(visual.append(second,observation:"Frame time: 3",to:&messages),"unchanged")
            XCTAssertEqual(count(),2)
        }
        XCTAssertEqual(visual.append(try frame(180),observation:"Frame time: 4",to:&messages),"crop")
        XCTAssertEqual(count(),2)
        XCTAssertEqual(visual.append(try frame(180,display:"two"),observation:"Frame time: 5",to:&messages),"full")
        XCTAssertEqual(count(),1)
        XCTAssertTrue(String(describing: messages).contains("User goal: goal"))
    }
}

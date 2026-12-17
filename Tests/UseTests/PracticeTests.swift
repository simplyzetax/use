import ActionDSL
import Foundation
import XCTest

final class PracticeTests: XCTestCase {
    func testStreamingRequiresACompletePlan() throws {
        let parser = StreamingCommandParser()
        XCTAssertTrue(parser.feed("practice 5 d:90 d+f:").isEmpty)
        let events = parser.feed("110 f:70 -:50 | until Review | score points\n")
        let plan = try XCTUnwrap(PracticePlan("5 d:90 d+f:110 f:70 -:50 | until Review | score points"))
        XCTAssertEqual(events.last?.operation, .ready(.rhythm(plan, adapt: true)))
        XCTAssertEqual(parser.parseCompletedLine("release d"), .releaseKey("d"))
        XCTAssertEqual(parser.parseCompletedLine("release"), .release)
        XCTAssertEqual(PracticePlan(plan.specification), plan)
        for raw in ["0 a:40", "65 a:30", "1 a:0", "1 a+a:80", "1 -:150", "1 ctrl+d:120",
                    "3 return:80", "1 a+:200", "64 a:1500", "1 t:50 | repeat 100", "3 t:50 | until "] {
            XCTAssertNil(PracticePlan(raw), raw)
        }
    }

    func testTrialScoringIsConservative() throws {
        let plan = try XCTUnwrap(PracticePlan("3 left:200 -:90 | score kg | until Summary"))
        XCTAssertEqual(plan.evaluate(["3,5", "kg", "88 kg max", "4 kg/s"]).value, 3.5)
        XCTAssertEqual(plan.evaluate(["kg: 15"]).value, 15)
        XCTAssertTrue(plan.evaluate(["Show SUMMARY"]).stop)
        XCTAssertNil(plan.evaluate(["4 kg","6 kg"]).value)
        XCTAssertNil(plan.evaluate(["6 kg/s", "12 kg capacity", "best 300 kg"]).value)
    }

    func testFeedbackSearchAdaptsToBestMeasuredAttempt() throws {
        var history = PracticeHistory()
        let plan = try XCTUnwrap(PracticePlan("10 space:100 -:100 | score Points"))
        XCTAssertEqual(history.next(for: plan), plan)
        history.record(plan, peak: 9, outcome: "ended")
        let faster = history.next(for: plan)
        XCTAssertEqual(faster.rhythm.phases.first?.ms, 85)
        history.record(faster, peak: 3, outcome: "ended")
        let slower = history.next(for: plan)
        XCTAssertEqual(slower.rhythm.phases.first?.ms, 115)
        history.record(slower, peak: 18, outcome: "ended")
        XCTAssertTrue(history.summary.contains("Highest observed Points: 18"))
        XCTAssertEqual(history.next(for: plan).rhythm.phases.first?.ms, 97)
        let other = try XCTUnwrap(PracticePlan("10 u:100 -:100 | score Points"))
        XCTAssertEqual(history.next(for: other), other)
    }

    func testUIFeedbackTracksLoopsWithoutConfusingHumanInput() {
        var feedback = ActionFeedback()
        let buttons = "#1 Button \"Open\" @(12,40)"
        let next = "#2 Button \"Close\" @(55,55)"
        XCTAssertTrue(feedback.observe(window: "w", controls: buttons, revision: 1).isEmpty)
        feedback.record(.press(keys: ["space"]))
        XCTAssertTrue(feedback.observe(window: "w", controls: next, revision: 1).contains("Appeared: Close"))
        feedback.record(.press(keys: ["escape"]))
        XCTAssertTrue(feedback.observe(window: "w", controls: buttons, revision: 1).contains("Possible loop"))
        feedback.record(.text("private value"))
        XCTAssertTrue(feedback.observe(window: "w", controls: next, revision: 2).isEmpty)
        XCTAssertTrue(PracticePlan.changedScene(from: ["A","B","C","D"], to: ["D","E","F"]))
        XCTAssertFalse(PracticePlan.changedScene(from: ["A","B","C","D"], to: ["A","B","C","E"]))
    }

    func testGameplayTrialRestartCyclesAreNotFlaggedAsLoops() throws {
        var feedback = ActionFeedback()
        let play = "#1 Button \"Restart\" @(950,305)\n#2 Button \"Pause\" @(980,305)"
        let over = "#3 Button \"TRY AGAIN R\" @(593,463)\n#4 Button \"MENU\" @(658,543)"
        let modal = "#5 Button \"Close\" @(674,352)"

        XCTAssertTrue(feedback.observe(window: "game", controls: play, revision: 1, gameplay: true).isEmpty)

        // Trial 1 -> Game Over -> Restart -> Play
        feedback.record(.rhythm(try XCTUnwrap(PracticePlan("10 q:120 w:120 | score M")), adapt: true))
        XCTAssertFalse(feedback.observe(window: "game", controls: over, revision: 1, gameplay: true).contains("Possible loop"))
        feedback.record(.press(keys: ["r"]))
        XCTAssertFalse(feedback.observe(window: "game", controls: play, revision: 1, gameplay: true).contains("Possible loop"))

        // Trial 2 (different timing) -> Game Over -> Restart again -> Play (still NOT a loop!)
        feedback.record(.rhythm(try XCTUnwrap(PracticePlan("10 q:102 w:102 | score M")), adapt: true))
        XCTAssertFalse(feedback.observe(window: "game", controls: over, revision: 1, gameplay: true).contains("Possible loop"))
        feedback.record(.press(keys: ["r"]))
        XCTAssertFalse(feedback.observe(window: "game", controls: play, revision: 1, gameplay: true).contains("Possible loop"))

        // Repeating the EXACT same failed trial IS still caught as a loop
        feedback.record(.rhythm(try XCTUnwrap(PracticePlan("10 q:102 w:102 | score M")), adapt: true))
        XCTAssertTrue(feedback.observe(window: "game", controls: over, revision: 1, gameplay: true).contains("Possible loop"))

        // Non-trial UI toggle (over -> modal -> over) IS still caught as a loop
        feedback.record(.press(keys: ["h"]))
        XCTAssertFalse(feedback.observe(window: "game", controls: modal, revision: 1, gameplay: true).contains("Possible loop"))
        feedback.record(.press(keys: ["escape"]))
        XCTAssertTrue(feedback.observe(window: "game", controls: over, revision: 1, gameplay: true).contains("Possible loop"))
    }

    func testPracticeSummaryNudgesWhenKeySequenceStalls() throws {
        var history = PracticeHistory()
        for ms in [120, 150, 180] {
            let plan = try XCTUnwrap(PracticePlan("10 q:\(ms) w:\(ms) o:\(ms) p:\(ms) | score M"))
            history.record(plan, peak: 1.1, outcome: "controls replaced")
        }
        XCTAssertTrue(history.summary.contains("Same key sequence (q → w → o → p) stalled across 3 trials"))

        // Changing to overlapping chords clears the sequence stall warning
        let overlap = try XCTUnwrap(PracticePlan("10 q:90 q+o:80 o:70 w:90 w+p:80 p:70 | score M"))
        history.record(overlap, peak: 12.5, outcome: "controls replaced")
        XCTAssertFalse(history.summary.contains("Same key sequence"))
    }

    @MainActor
    func testCancelMidPhaseReleasesImmediately() async throws {
        let rhythm = try XCTUnwrap(Rhythm("2 u+i:1400"))
        var events = [String]()
        let (ready, signal) = AsyncStream<Void>.makeStream()
        let task = Task { @MainActor in
            try await rhythm.play(shouldStop: { false }, send: { key, down in
                events.append((down ? "+" : "-") + key)
                if key == "i" && down { signal.yield(()) }
            })
        }
        for await _ in ready { break }
        signal.finish()
        task.cancel()
        do {
            try await task.value
            XCTFail("Cancelled run continued")
        } catch is CancellationError {}
        XCTAssertEqual(events, ["+u","+i","-u","-i"])
    }

    func testSafety() throws {
        XCTAssertTrue(PracticePlan.permitted(by: "Play the game"))
        XCTAssertTrue(PracticePlan.permitted(by: "Übe diese Tastenfolge"))
        XCTAssertFalse(PracticePlan.permitted(by: "Don't play it"))
        XCTAssertFalse(PracticePlan.permitted(by: "Describe this page"))
        // Multi-turn follow-up after a critique containing "nicht" must stay permitted
        XCTAssertTrue(PracticePlan.permitted(in: [
            "Spiel das Spiel Slopqwop bitte bis 100 Meter.",
            "Du bist nicht weitergekommen.",
            "Nochmal probieren.",
        ]))
        XCTAssertTrue(ContinuousControl.enabled(in: [
            "Spiel das Spiel Slopqwop bitte bis 100 Meter.",
            "Du bist nicht weitergekommen.",
            "Nochmal probieren.",
        ]))
        // Explicit stop/prohibition in a later turn still blocks immediately
        XCTAssertFalse(PracticePlan.permitted(in: [
            "Spiel das Spiel Slopqwop bitte bis 100 Meter.",
            "Stopp, spiel nicht weiter.",
        ]))
        XCTAssertFalse(PracticePlan.permitted(in: [
            "Spiel das Spiel Slopqwop bitte bis 100 Meter.",
            "Hör auf damit.",
        ]))
        let action = DesktopAction.rhythm(try XCTUnwrap(PracticePlan("1 u:200")), adapt: true)
        for context in [SafetyGuardrails.Context(isSecureInputActive: true), .init(frontmostBundleID: "com.apple.Terminal")] {
            guard case .block = SafetyGuardrails().evaluate(action, context: context).decision else {
                return XCTFail("Unsafe trial allowed")
            }
        }
    }

    @MainActor
    func testOverlappingPhasesUseIndependentReleases() async throws {
        let rhythm = try XCTUnwrap(Rhythm("2 d:30 d+f:30 f:30 -:30"))
        var events = [String]()
        let start = ContinuousClock.now
        try await rhythm.play(shouldStop: { false }, send: { events.append(($1 ? "+" : "-") + $0) })
        XCTAssertEqual(events, ["+d","+f","-d","-f","+d","+f","-d","-f"])
        XCTAssertGreaterThanOrEqual(start.duration(to: .now), .milliseconds(230))
    }

    @MainActor
    func testStopAndErrorReleaseOnlyOwnedKeys() async throws {
        let rhythm = try XCTUnwrap(Rhythm("4 a:25 a+b:25 b:30"))
        var events = [String]()
        try await rhythm.play(shouldStop: { events.count >= 2 }, send: { events.append(($1 ? "+" : "-") + $0) })
        XCTAssertEqual(events, ["+a","+b","-a","-b"])
        events.removeAll()
        do {
            try await rhythm.play(shouldStop: { false }, send: { key, down in
                if key == "b" { throw CancellationError() }
                events.append((down ? "+" : "-") + key)
            })
            XCTFail("Expected failure")
        } catch is CancellationError {}
        XCTAssertEqual(events, ["+a","-a"])
    }
}

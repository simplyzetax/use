@testable import CaptureCore
import CerebrasEngine
import AccessibilityCore
import ActionDSL
import Foundation
import XCTest

final class AgentRegressionTests: XCTestCase {
    private func commands(_ parts: [String]) -> [DesktopAction] {
        let parser = StreamingCommandParser()
        return (parts.flatMap { parser.feed($0) } + parser.finish()).compactMap {
            if case let .ready(action) = $0.operation { return action }
            return nil
        }
    }

    func testStreamingAtEveryBoundary() {
        let corpus: [(String, [DesktopAction])] = [
            ("text \"Grüße aus Köln\"", [.text("Grüße aus Köln")]),
            ("text He said \"hi\"", [.text("He said \"hi\"")]),
            ("text \"a\" and \"b\"", [.text("\"a\" and \"b\"")]),
            ("text  a  ", [.text(" a  ")]),
            ("text 🧑‍💻", [.text("🧑‍💻")]),
            ("click @(124, 350)", [.click(button: .left, count: 1, point: CGPoint(x: 124, y: 350))]),
            ("move 100, 200", [.move(x: 100, y: 200, relative: false, speed: nil)]),
            ("click_text \"Save as\" near 150, 34", [.clickText(query: "Save as", button: .left, count: 1, near: CGPoint(x: 150, y: 34))]),
            ("done \"OK\"", [.done(summary: "OK")])
        ]
        for (line, actions) in corpus {
            for eol in ["\n", "\r\n"] {
                let program = line + eol + "press return" + eol + "done"
                let expected = actions + [.press(keys: ["return"]), .done(summary: "")]
                let characters = Array(program.unicodeScalars)
                let bad = (0...characters.count).filter { offset in
                    let prefix = String(String.UnicodeScalarView(characters[..<offset]))
                    let rest = String(String.UnicodeScalarView(characters[offset...]))
                    return commands([prefix, rest]) != expected
                }
                XCTAssertTrue(bad.isEmpty, "\(line), separator \(eol.debugDescription): \(bad.count) bad splits")
            }
        }
    }

    func testMalformedPointerInputCannotBecomeCursorClick() {
        for line in ["click nope", "click 100", "click 10,,20", "click 1,2 3,4", "click 1,2 now",
                     "click nan,0", "click 20,inf", "click 1e99,2", "move nan,1", "move 0,1 inf",
                     "scroll ,", "scroll 99999999999", "scroll 30,typo", "scroll 20 bad", "drag 10,20 nonsense", "drag 1,2 3,4 5,6"] {
            let actions = commands([line])
            XCTAssertEqual(actions, [.local(.invalid)], line)
        }
    }

    func testDifferentFieldValuesAndAdvancingPagesAreProgress() {
        var feedback = ActionFeedback()
        for value in ["one", "two", "three"] {
            let result = feedback.observe(window: "Editor", controls: "#1 Field \"Title\"", revision: 1)
            XCTAssertFalse(result.contains("Possible loop."), result)
            feedback.record(.text(value))
        }
        var paging = ActionFeedback()
        for page in 1...8 {
            let result = paging.observe(window: "Page \(page)", controls: "#1 Button \"Next\"", revision: 1)
            XCTAssertFalse(result.contains("Possible loop."), result)
            paging.record(.local(.press("Next")))
        }
    }
}

extension AgentRegressionTests {
    func testAppResolution() {
        for name in ["Editor", "T3 Code", "Kalender", "Bild 2"] {
            func app(_ suffix: String) -> URL { URL(fileURLWithPath: "/Applications/\(name)\(suffix).app") }
            let other = [app(" Helper"), app(" Pro"), app(" 2"), app(" (Beta) Helper")]
            XCTAssertNil(AppDestination.resolve(name, installed: other))
            for variant in [" (Beta)", " (Alpha)", " (Preview)"] {
                let paths = other + [app(variant)]
                XCTAssertEqual(AppDestination.resolve(name.lowercased(), installed: paths), app(variant))
                XCTAssertEqual(AppDestination.resolve(name, installed: paths + [app("")]), app(""))
                XCTAssertNil(AppDestination.resolve(name, installed: paths + [URL(fileURLWithPath: "/Other/\(name) (Beta).app")]))
            }
        }
    }

    func testDestinationsAndSplitWindows() throws {
        for host in ["example.org", "games.example.org", "example.net:8443"] {
            for path in ["", "/play", "/play/puzzle", "/a%2Fb"] {
                let raw = "https://\(host)\(path)"
                let destination = try XCTUnwrap(NavigationTarget(XCTUnwrap(URL(string: raw))))
                let frame = UIElementNode(id: 3, role: "AXWebArea", url: "https://other.example")
                let page = UIElementNode(id: 2, role: "AXWebArea", url: raw, children: [frame])
                let window = UIElementNode(id: 1, role: "AXWindow", children: [page])
                XCTAssertTrue(destination.matches(window.uniqueWebDocumentURL))
                XCTAssertTrue(destination.matches(raw + "/"))
                XCTAssertTrue(destination.matches("https://www.\(host)\(path)"))
                for wrong in ["http://\(host)\(path)", raw + "/other", "https://name@\(host)\(path)",
                              "https://other.example/\(host)\(path)", "https://\(host)/login?next=\(path)"] {
                    XCTAssertFalse(destination.matches(wrong), wrong)
                }
                let split = UIElementNode(id: 4, role: "AXWindow", children: [page, frame])
                XCTAssertFalse(destination.matches(split.uniqueWebDocumentURL))
            }
        }
        let query = try XCTUnwrap(NavigationTarget(XCTUnwrap(URL(string: "https://example.org/search?q=sun#result"))))
        XCTAssertFalse(query.matches("https://example.org/search?q=rain#result"))
        XCTAssertFalse(query.matches("https://example.org/search?q=sun"))
        XCTAssertTrue(query.matches("https://example.org:443/search?q=sun#result"))
    }

    func testCompletionRequiresRecovery() {
        for refused in [true, false] {
            for retry in [DesktopAction.openApp("Notes"), .local(.press("Retry")), .text("new"), .press(keys: ["return"])] {
                var evidence = RunEvidence()
                evidence.record(inputs: [retry], failure: true, refused: refused, research: false)
                for inputs in [[], [.move(x: 1, y: 1, relative: false, speed: nil)], [.release], [.releaseKey("q")]] as [[DesktopAction]] {
                    evidence.record(inputs: inputs, failure: false, refused: false, research: false)
                    XCTAssertEqual(evidence.completion(), refused ? .blocked : .unverified)
                }
                evidence.record(inputs: [retry], failure: false, refused: false, research: false)
                XCTAssertEqual(evidence.completion(), .done)
                XCTAssertEqual(evidence.completion(stopped: true), .stopped)
                XCTAssertEqual(evidence.completion(awaitingDestination: true), .incomplete)
            }
        }
    }

    func testGeneratedControlMatrix() {
        let labels = ["Übersicht", "Save as…", "Open", "Project 12", "調整", "Почта", "Inbox", "Änderungen", "Go", "Format"]
        for (index, label) in labels.enumerated() {
            for verb in ["Click", "Klicke auf", "Klick auf", "Focus", "Fokussiere"] {
                for quotes in [("", ""), ("\"", "\""), ("„", "“")] {
                    for count in 0...2 {
                        let goal = "\(verb) \(quotes.0)\(label)\(quotes.1)"
                        let root = UIElementNode(id: 1, role: "AXWindow", children:
                            (0..<count).map { UIElementNode(id: 2 + $0, role: "AXButton", title: label) } +
                            [UIElementNode(id: 9, role: "AXButton", title: labels[(index + 1) % labels.count])])
                        let action = LocalIntent.command(goal, installed: { _ in false }, uniqueControl: { root.matches($0).count == 1 })
                        let expected: DesktopAction = .local(verb.hasPrefix("Fo") ? .focus(label) : .press(label))
                        XCTAssertEqual(action, count == 1 ? expected : nil, goal)
                    }
                }
            }
        }
    }
}

extension AgentRegressionTests {
    func testRetryHistoryDoesNotAuthorizeUnrelatedTimedInput() {
        for goal in ["Spiele das Spiel bis 100 Meter", "Play this game", "Practice timed keys"] {
            var chat = ComposerConversation()
            chat.record(sessionID: "1", user: goal, steering: ["Du bist nicht weitergekommen."],
                        reply: nil, status: "stopped", feedback: nil)
            for retry in ["Nochmal probieren.", "Try again!", "Weiter", "Please continue", "Versuche es erneut"] {
                let requests = chat.practiceRequests(current: [retry])
                XCTAssertTrue(PracticePlan.permitted(in: requests), retry)
                for stop in ["Hör auf", "Stopp", "Don't", "Keine Tasten", "Nicht mehr", "Pause", "No more input"] {
                    XCTAssertFalse(PracticePlan.permitted(in: chat.practiceRequests(current: [retry, stop])), stop)
                }
                chat.record(sessionID: retry, user: retry, steering: [], reply: nil, status: "stopped", feedback: nil)
            }
            for other in ["Öffne Mail", "Weiter mit der Tabelle", "Try again in Notes", "Play this song", "Spiele Musik"] {
                XCTAssertFalse(PracticePlan.permitted(in: chat.practiceRequests(current: [other])), other)
            }
            chat.record(sessionID: "other", user: "Öffne Mail", steering: [], reply: "play game", status: "done", feedback: nil)
            XCTAssertFalse(PracticePlan.permitted(in: chat.practiceRequests(current: ["Weiter"])))
        }
    }
}

extension AgentRegressionTests {
    func testNativePayloadKeyIsExact() {
        for invalid in ["com mands", " commands", "commands ", "comm\tands", "commandsExtra"] {
            var stream = NativeCommandStream()
            XCTAssertTrue(stream.feed("{\"\(invalid)\":[\"click 10,20\"]}").isEmpty, invalid)
        }
    }

    func testNativePayloadMatrix() throws {
        for label in ["Änderung", "保存", "Zoë", "👨‍💻", "a\\b", "He said \"hi\"", "one, two", "München", "🗂️", "123"] {
            for target in ["#1", "#22", "#333", "Search", "Suche", "Title", "Project 12", "入力", "Titel", "⌘"] {
                let lines = ["focus \(target)", "text \(label)", "press return", "done \"OK\""]
                let expected: [DesktopAction] = [.local(.focus(target)), .text(label), .press(keys: ["return"]), .done(summary: "OK")]
                for format in [JSONEncoder.OutputFormatting.prettyPrinted, .sortedKeys] {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = format
                    let json = String(decoding: try encoder.encode(["commands": lines]), as: UTF8.self)
                    for width in [1, 2, 3, 5, 8, 13, 21, 34, 55, 89] {
                        var stream = NativeCommandStream()
                        var chunks = [String]()
                        var rest = json[...]
                        while !rest.isEmpty {
                            let part = rest.prefix(width)
                            chunks += stream.feed(String(part))
                            rest = rest[part.endIndex...]
                        }
                        XCTAssertEqual(chunks, lines)
                        XCTAssertEqual(commands(chunks.map { $0 + "\n" }), expected)
                    }
                }
            }
        }
    }
}

extension AgentRegressionTests {
    func testPointerBoundariesAcrossDisplayLayouts() {
        for width in [800, 1280, 1920, 2560, 3840] {
            let frame = CGRect(x: 0, y: 0, width: width, height: 600)
            let main = DisplayRegion(displayID: 1, desktopBounds: frame.offsetBy(dx: -frame.width, dy: 80),
                                     pictureRect: frame, isPrimaryView: true, isMouseDisplay: true)
            let thumb = DisplayRegion(displayID: 2, desktopBounds: frame, pictureRect: CGRect(x: 20, y: 620, width: 120, height: 80),
                                      isPrimaryView: false, isMouseDisplay: false)
            let transform = CoordinateTransform(pictureSize: CGSize(width: width, height: 720), regions: [main, thumb], primaryRegion: main)
            for x in [-1, 0, 30, width - 1, width, width + 10] {
                for y in [-1, 0, 599, 600, 610, 645, 719, 720] {
                    let p = CGPoint(x: x, y: y)
                    let valid = x >= 0 && x < width && y >= 0 && y < 600
                    let peek = x == 30 && y == 645
                    XCTAssertEqual(transform.acceptsPointer(.click(button: .left, count: 1, point: p)), valid || peek)
                    XCTAssertEqual(transform.acceptsPointer(.drag(from: .zero, to: p, button: .left, speed: nil)), valid)
                    XCTAssertEqual(transform.acceptsPointer(.scroll(dy: 200, dx: 0, point: p)), valid)
                    XCTAssertEqual(transform.acceptsPointer(.clickText(query: "OK", button: .left, count: 1, near: p)), valid)
                }
            }
        }
    }
}

extension AgentRegressionTests {
    @MainActor
    func testLateVisionResultCannotBecomeAnAction() async {
        let signal = DispatchSemaphore(value: 0)
        let late = await VisionDeadline.read(timeout: .milliseconds(30)) {
            _ = signal.wait(timeout: .now() + 1)
            return "late click"
        }
        signal.signal()
        XCTAssertNil(late)
        let fresh = await VisionDeadline.read { "fresh" }
        XCTAssertEqual(fresh, "fresh")
        let cancelled = Task {
            await VisionDeadline.read {
                _ = signal.wait(timeout: .now() + 1)
                return "cancelled click"
            }
        }
        cancelled.cancel()
        let result = await cancelled.value
        signal.signal()
        XCTAssertNil(result)
    }

    func testArrivalFeedbackRequiresANewWindowWithoutControls() {
        var feedback = ActionFeedback()
        _ = feedback.observe(window: "Schedule", controls: "#1 Button \"Friday\"", revision: 1)
        feedback.record(.local(.press("Friday")))
        let result = feedback.observe(window: "Friday", controls: "", revision: 1)
        XCTAssertTrue(result.contains("window title"))
        XCTAssertTrue(result.contains("Missing controls do not establish"))
        feedback.record(.local(.press("Next")))
        XCTAssertFalse(feedback.observe(window: "Saturday", controls: "#2 Button \"Save\"", revision: 1).contains("finish with done"))
    }
}

extension AgentRegressionTests {
    func testMissingLabelsAreNotEvidenceOfAMissedClick() {
        var feedback = ActionFeedback()
        _ = feedback.observe(window: "Canvas", controls: "", revision: 1)
        feedback.record(.click(button: .left, count: 1, point: CGPoint(x: 10, y: 22)))
        let result = feedback.observe(window: "Canvas", controls: "", revision: 1)
        XCTAssertFalse(result.contains("Same window and control labels."))
        XCTAssertTrue(result.contains("newest image"))
    }
}

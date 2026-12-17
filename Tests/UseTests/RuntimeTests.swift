import AccessibilityCore
import ActionDSL
import CerebrasEngine
import CaptureCore
import Foundation
import AppKit
@testable import InputCore
import MemoryStore
import XCTest

final class RuntimeTests: XCTestCase {
    @MainActor
    func testNoChangeDoesNotVerifyAndStopCancelsAwait() async throws {
        let manager = ScreenCaptureManager()
        let before = manager.baseline()
        let result = try await manager.waitForUISettle(since: before, maxWaitMs: 30)
        XCTAssertFalse(result)
        let task = Task { try await manager.waitForUISettle(since: before, maxWaitMs: 5000) }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled wait should abort")
        } catch is CancellationError {}
    }

    func testColumnFiltersHiddenAndEditableData() {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let frame = CGRect(x: 30, y: 30, width: 250, height: 18)
        let window = UIElementNode(id: 1, role: "AXWindow", children: [
            .init(id: 2, role: "AXStaticText", value: "30 EUR", frame: frame),
            .init(id: 3, role: "AXTextField", value: "not a row", frame: frame),
            .init(id: 4, role: "AXLink", title: "offscreen", frame: frame.offsetBy(dx: 800, dy: 0))
        ])
        XCTAssertEqual(window.columnCandidates(in: bounds).map(\.id), [2])
    }

    func testNativeCommandEveryChunkBoundary() throws {
        let commands = ["open_app Notes", "await element Übersicht", #"done "OK 👋""#, "text a\\b"]
        let json = String(decoding: try JSONEncoder().encode(["commands": commands]), as: UTF8.self)
        for i in 0...json.count {
            var parser = NativeCommandStream()
            let first = parser.feed(String(json.prefix(i)))
            let second = parser.feed(String(json.dropFirst(i)))
            XCTAssertEqual(first + second, commands)
        }
    }

    func testCommitOnlyAfterStringAndDelimiter() {
        var parser = NativeCommandStream()
        XCTAssertEqual(parser.feed(#"{"commands":["open_app Notes""#), [])
        XCTAssertEqual(parser.feed(#", "text \u00"#), ["open_app Notes"])
        XCTAssertEqual(parser.feed(#"fc","done \"Ok\""]}"#), ["text ü", #"done "Ok""#])
        XCTAssertEqual(parser.feed("}"), [])
    }

    func testRejectNestedOrMultilineInputs() {
        for input in [#"{"other":{"commands":["click"]}}"#, #"{"commands":["text a\npress return"]}"#, #"{"commands":["click"oops]}"#] {
            var parser = NativeCommandStream()
            XCTAssertTrue(parser.feed(input).isEmpty)
        }
    }

    func testSemanticCommands() {
        let parser = StreamingCommandParser()
        XCTAssertEqual(parser.parseCompletedLine("activate #12"), .local(.press("#12")))
        XCTAssertEqual(parser.parseCompletedLine("click #4"), .local(.press("#4")))
        XCTAssertEqual(parser.parseCompletedLine("await focused \"New title\""), .local(.waitFor(.focused,"New title")))
        XCTAssertEqual(parser.parseCompletedLine("await changed"), .local(.waitFor(.changed,"")))
        XCTAssertEqual(parser.parseCompletedLine("await element"), .local(.invalid))
        XCTAssertEqual(parser.parseCompletedLine("pin #12 | 42 €"), .local(.pin("#12","42 €")))
        XCTAssertEqual(parser.parseCompletedLine("wait 1500"), .wait(milliseconds: 1500))
    }

    func testBranchNestingDoesNotResolveInactiveTargets() {
        var stack = BranchStack()
        XCTAssertTrue(stack.handle(.ifExists("missing")) { _ in false })
        XCTAssertFalse(stack.active)
        XCTAssertTrue(stack.handle(.ifExists("ignored")) { _ in XCTFail(); return true })
        XCTAssertTrue(stack.handle(.otherwise) { _ in true })
        XCTAssertFalse(stack.active)
        XCTAssertTrue(stack.handle(.endIf) { _ in true })
        XCTAssertTrue(stack.handle(.otherwise) { _ in true })
        XCTAssertFalse(stack.handle(.otherwise) { _ in true })
        XCTAssertTrue(stack.active)
        XCTAssertTrue(stack.handle(.endIf) { _ in true })
        XCTAssertTrue(stack.balanced)
        XCTAssertFalse(stack.handle(.otherwise) { _ in true })
    }

    func testIdentityAndAmbiguity() {
        let tree = UIElementNode(id: 1, role: "AXWindow", children: [
            .init(id: 2, role: "AXButton", title: "Open"),
            .init(id: 3, role: "AXButton", title: "Open"),
            .init(id: 4, role: "AXButton", title: "Open", isEnabled: false)
        ])
        XCTAssertEqual(tree.matches("open").map(\.id), [2,3])
        XCTAssertEqual(tree.matches("#3").map(\.id), [3])
        XCTAssertEqual(tree.matches("#4"), [])
    }

    func testOverlappingStagesDoNotDoubleCount() {
        let value = TurnTelemetry(turnIndex: 1, captureMs: 20, encodeMs: 5, jpegKilobytes: 22,
            ttftMs: 610, decodeMs: 200, executionMs: 180, outputTokens: 5, promptTokens: 1,
            cachedTokens: 0, reasoningEffort: .low, wallMs: 840)
        XCTAssertEqual(value.totalGlassToActionMs, 840)
    }

    @MainActor
    func testComposerRoutingKeepsOnlyTaggedEvents() async throws {
        let target = ComposerDestination(pid: 123, window: 99999,
            bounds: CGRect(x: -800, y: -70, width: 650, height: 480), primaryHeight: 900)
        let point = CGPoint(x: -770, y: -50)
        XCTAssertEqual(target.templatePoint(point), CGPoint(x: 30, y: 880))
        XCTAssertNil(try ComposerDestination.behind(nil, at: point))
        let event = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown,
                                           mouseCursorPosition: point, mouseButton: .right))
        XCTAssertThrowsError(try target.directed(event, at: point))
        event.flags = .maskShift
        event.setIntegerValueField(.eventSourceUserData, value: SyntheticEventTag.magicUserData)
        event.setIntegerValueField(.mouseEventClickState, value: 2)
        let directed = try target.directed(event, at: point)
        XCTAssertEqual(directed.type, .rightMouseDown)
        XCTAssertTrue(directed.flags.contains(.maskShift))
        XCTAssertEqual(directed.getIntegerValueField(.mouseEventClickState), 2)
        XCTAssertEqual(directed.getIntegerValueField(.eventSourceUserData), SyntheticEventTag.magicUserData)
        XCTAssertEqual(directed.getIntegerValueField(.mouseEventWindowUnderMousePointer), 99999)
    }

    func testResearchCommandsAndScope() {
        let parser = StreamingCommandParser()
        XCTAssertEqual(parser.parseCompletedLine("research \"Hotels in Barcelona\""),
                       .research(query: "Hotels in Barcelona", resume: false))
        XCTAssertEqual(parser.parseCompletedLine("research_then https://example.org"),
                       .research(query: "https://example.org", resume: true))
        XCTAssertNil(parser.parseCompletedLine("research"))
        var scope = ResearchScope()
        let request = ["Recherchiere Hotels in Barcelona und erstelle eine Liste"]
        XCTAssertFalse(scope.authorize("Hotels in Madrid", requests: request))
        XCTAssertFalse(scope.authorize("Hotels in Barcelona", requests: request + ["Bitte nicht online suchen"]))
        XCTAssertFalse(scope.authorize("Barcelona", requests: ["Suche in Mail nach Barcelona"]))
        XCTAssertFalse(scope.authorize("https://example.org", requests: ["Lies https://example.org/secret"]))
        XCTAssertFalse(scope.authorize("https://example.org/?token=x", requests: ["Read https://example.org/?token=x"]))
        XCTAssertTrue(scope.authorize("Hotels in Barcelona", requests: request))
        XCTAssertFalse(scope.authorize("Hotels in Barcelona", requests: request))
        XCTAssertTrue(scope.authorize("https://example.org", requests: ["Lies https://example.org"]))
        XCTAssertTrue(scope.authorize("Swift", requests: ["Search the web for Swift"]))
        XCTAssertFalse(scope.authorize("Paris", requests: ["Look up Paris"]))

        // Explicit possessive research may ground product/device names from non-PII memory facts,
        // while client/location/PII memory lines remain strictly blocked.
        let memory = [
            "- User owns a Dyson V11 (model SV17) vacuum cleaner — relevant for future filter/accessory searches.",
            "- Notara GmbH is one of the user's Mandanten (clients): HRB 23226, Amtsgericht Münster.",
            "- User's home location is 53474 Bad Neuenahr-Ahrweiler.",
        ]
        var memScope = ResearchScope()
        let filterReq = ["Recherchiere die 3 aktuell günstigsten kompatiblen Ersatzfilter für meinen Staubsauger und speichere die Datei."]
        XCTAssertEqual(memScope.approvedQuery("Dyson V11 SV17 Ersatzfilter", requests: filterReq, memoryFacts: memory), "Dyson V11 SV17 Ersatzfilter")
        XCTAssertNil(memScope.approvedQuery("Notara GmbH Ersatzfilter", requests: filterReq, memoryFacts: memory))
        XCTAssertNil(memScope.approvedQuery("53474 Bad Neuenahr", requests: filterReq, memoryFacts: memory))
        // Without possessive phrasing, memory words are not added
        var noPossScope = ResearchScope()
        XCTAssertNil(noPossScope.approvedQuery("Dyson V11 SV17 Ersatzfilter", requests: ["Recherchiere günstige Ersatzfilter"], memoryFacts: memory))
    }

    func testWebPoliciesAndLinkExtraction() throws {
        for raw in ["file:///tmp/file", "http://example.org", "https://user:pass@host.org", "https://127.0.0.1",
                    "https://[::1]/", "https://abc.local", "https://localhost", "https://foo.org:8443"] {
            XCTAssertFalse(ResearchURL.accepts(try XCTUnwrap(URL(string: raw))), raw)
        }
        let raw = "https://duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.org%2Fa"
        XCTAssertEqual(ResearchURL.result(raw)?.absoluteString, "https://example.org/a")
        XCTAssertTrue(ResearchURL.accepts(ResearchURL.search("a & b")))
    }

    func testUnverifiedAndSensitiveStepsAreNeverReplayable() {
        for action in [DesktopAction.text("secret"), .research(query: "Swift", resume: true), .click(button: .left, count: 1, point: .zero),
                       .openURL("https://example.com/?token=private"), .local(.press("Save"))] {
            var recorder = SkillRecorder()
            recorder.observe(action, resolvedLabel: "Save")
            XCTAssertNil(recorder.finish(goal: "Test", bundle: "app", observedApp: nil, observedTitle: nil))
        }
    }

    @MainActor
    func testPersistVerifyAndForgetSkill() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var recorder = SkillRecorder()
        recorder.observe(.openApp("Notes"))
        recorder.observe(.local(.waitFor(.app, "Notes")))
        let skill = try XCTUnwrap(recorder.finish(goal: "Open Notes", bundle: "test", observedApp: nil, observedTitle: nil))
        let library = SkillLibrary(directory: folder)
        library.remember(skill)
        library.remember(pattern: "{name}_v2")
        library.record(skill.id, success: false)
        let loaded = SkillLibrary(directory: folder)
        XCTAssertEqual(loaded.skills.first?.failures, 1)
        XCTAssertEqual(loaded.patterns, ["{name}_v2"])
        XCTAssertTrue(skill.matches("open NOTES", bundle: "other"))
        XCTAssertFalse(skill.matches("open NOTES and delete", bundle: "other"))
        loaded.clear()
        XCTAssertTrue(SkillLibrary(directory: folder).skills.isEmpty)
    }

    func testInvoiceFieldAmbiguity() {
        let fields = FillFile.invoiceFields("Firma: Example GmbH\nRechnungsdatum: 12.02.2026\nGesamtbetrag: 22,90 €")
        XCTAssertEqual(fields, ["company":"Example GmbH", "invoiceDate":"12.02.2026","amount":"22,90"])
        XCTAssertNil(FillFile.invoiceFields("Total: 10.00\nTotal: 20.00")["amount"])
    }

    private func makeFolder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        return dir
    }

    private func sample(_ folder: URL) throws -> [FillFile] {
        try ["Alpha.txt", "Bravo.txt"].map {
            let path = folder.appendingPathComponent($0)
            try Data($0.utf8).write(to: path)
            return try FillFile(path)
        }
    }

    func testDemoRenamePreviewApplyUndo() throws {
        let dir = try makeFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let files = try sample(dir)
        let pattern = files[0].infer(example: "Final-Alpha-01")
        XCTAssertEqual(pattern, "Final-{name}-{n}")
        let batch = try RenameBatch(files: files, pattern: pattern)
        XCTAssertEqual(batch.moves.map(\.to.lastPathComponent), ["Final-Alpha-01.txt","Final-Bravo-02.txt"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].url.path))
        let undo = try batch.apply()
        XCTAssertFalse(FileManager.default.fileExists(atPath: files[0].url.path))
        _ = try undo.apply()
        XCTAssertEqual(try Data(contentsOf: files[1].url), Data("Bravo.txt".utf8))
    }

    func testFinderRenameKeepsUserExampleUntouched() throws {
        let dir = try makeFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let files = try sample(dir)
        let reference = try XCTUnwrap(RenameExample(files[0]))
        let example = dir.appendingPathComponent("Archive-Alpha-01.txt")
        try FileManager.default.moveItem(at: files[0].url, to: example)
        let found = try XCTUnwrap(reference.currentURL)
        XCTAssertEqual(found.lastPathComponent, example.lastPathComponent)
        let pattern = try files[0].learnedRename(at: found)
        let batch = try RenameBatch(files: files, pattern: pattern, hasExample: true)
        XCTAssertEqual(batch.moves.map(\.to.lastPathComponent), ["Archive-Bravo-02.txt"])
        let undo = try batch.apply()
        _ = try undo.apply()
        XCTAssertTrue(FileManager.default.fileExists(atPath: example.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[1].url.path))
    }

    func testNoOverwriteAndStalePreview() throws {
        let dir = try makeFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let files = try sample(dir)
        for pattern in ["../escape", "same", "Bravo", "{missing}", ".hidden"] {
            XCTAssertThrowsError(try RenameBatch(files: files, pattern: pattern))
        }
        let batch = try RenameBatch(files: files, pattern: "New-{n}")
        try Data("changed".utf8).write(to: files[1].url)
        XCTAssertThrowsError(try batch.apply())
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[0].url.path))
    }
}

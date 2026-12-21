import AccessibilityCore
import ActionDSL
import AppKit
import CaptureCore
import CerebrasEngine
import WebKit

/// Opt-in subscription run. Only the helper's nonpersistent WKWebView creates pixels.
/// The helper interprets a closed vocabulary of DOM changes. No OS input backend.
@MainActor
enum LabRun {
    enum Failure: Error { case fixture, scope, limit, incomplete }
    struct Input: Codable, Sendable {
        let op: String
        var x = 0, y = 0, delta = 0
        var text = ""
    }

    static func serve(_ web: WKWebView) {
        DispatchQueue.global().async {
            while let line = readLine(), let input = try? JSONDecoder().decode(Input.self, from: Data(line.utf8)) {
                Task { @MainActor in
                    do {
                        let script = """
                        const item = document.elementFromPoint(x,y)
                        const field = document.getElementById('reference')
                        if (op === 'click') item?.click()
                        if (op === 'focus' || (op === 'click' && item === field)) item?.focus()
                        if (op === 'select' && document.activeElement === field) field.select()
                        if (op === 'text' && document.activeElement === field)
                            field.setRangeText(text, field.selectionStart, field.selectionEnd, 'end')
                        if (op === 'scroll') (item?.closest('#stack') || window).scrollBy(0, delta)
                        return document.getElementById('log').innerText
                        """
                        let log = try await web.callAsyncJavaScript(script, arguments: [
                            "op":input.op,"x":input.x,"y":input.y,"text":input.text,"delta":input.delta
                        ], in: nil, contentWorld: .page) as? String ?? ""
                        try await Task.sleep(for: .milliseconds(120))
                        let image = try await web.takeSnapshot(configuration: nil)
                        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data:tiff),
                              let jpg = rep.representation(using: .jpeg, properties:[.compressionFactor:0.92])
                        else { exit(2) }
                        let packet = try JSONEncoder().encode(Reply(image: jpg, log: log, width: rep.pixelsWide, height: rep.pixelsHigh))
                        FileHandle.standardOutput.write(packet + Data([10]))
                    } catch { exit(2) }
                }
            }
            exit(0)
        }
    }

    private struct Reply: Codable, Sendable {
        let image: Data
        let log: String
        let width, height: Int
    }

    private static func exchange(_ input: Input, request: FileHandle, response: FileHandle) async throws -> Reply {
        try await Task.detached {
            try request.write(contentsOf: JSONEncoder().encode(input) + Data([10]))
            var data = Data()
            while data.count < 4_000_000 {
                let part = response.availableData
                guard !part.isEmpty else { throw Failure.fixture }
                data.append(part)
                if data.last == 10 { return try JSONDecoder().decode(Reply.self, from: data) }
            }
            throw Failure.fixture
        }.value
    }

    static func run(provider: ProviderPreset) async throws {
        guard provider.subscription != nil, AXIsProcessTrusted() else { throw Failure.fixture }
        let goal = try String(contentsOfFile: "Evals/Astra-Harness-Prompt.txt", encoding: .utf8)
        let child = Process(), request = Pipe(), response = Pipe()
        child.executableURL = Bundle.main.executableURL
        child.arguments = ["ax-page-fixture", "--simulate"]
        child.standardInput = request
        child.standardOutput = response
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        let graph = AXSnapshotter()
        let engine = CerebrasEngine(configuration: .init(provider:provider))
        var inspect = false
        var history = PageProgress()
        let pid = child.processIdentifier
        try await Task.sleep(for: .seconds(1))
        guard let app = NSRunningApplication(processIdentifier: pid) else { throw Failure.fixture }
        for turn in 1...25 {
            guard child.isRunning else { throw Failure.fixture }
            let packet = try await exchange(Input(op:"observe"), request:request.fileHandleForWriting, response:response.fileHandleForReading)
            var snap = graph.captureSnapshot(for:app, raw:true)
            for _ in 0..<24 where snap.root?.webDocument == nil {
                try await Task.sleep(for:.milliseconds(120))
                snap = graph.captureSnapshot(for:app, raw:true)
            }
            guard snap.windowTitle == "PrivateFixture", let display = snap.root?.frame,
                  let page = snap.pageOnly(in:display), let root = page.root, let rect = root.frame,
                  abs(rect.width - 780) <= 1, abs(rect.height - 660) <= 1 else { throw Failure.scope }
            let size = CGSize(width:packet.width,height:packet.height)
            let region = DisplayRegion(displayID:1,desktopBounds:rect,pictureRect:CGRect(origin:.zero,size:size),
                                        isPrimaryView:true,isMouseDisplay:true)
            let transform = CoordinateTransform(pictureSize:size,regions:[region],primaryRegion:region)
            let frame = CapturedFrame(jpegData:packet.image,pictureSize:size,transform:transform,capturedAt:Date(),
                monotonicSeconds:0,captureMs:0,encodeMs:0,tileDiffScore:0,cursorPicturePoint:nil,displaySummary:"Page")
            if turn == 1 { engine.resetSession(pictureSize:size,cursorSpeed:.fast,memoryPreamble:"") }
            var obs = (turn == 1 ? "User goal: " + goal + "\n" : "") + "Frame time: \(turn) | Picture: \(packet.width)x\(packet.height)\n"
            obs += "Visible page only. Use explicit scroll coordinates. Clickable UI elements:\n" + page.renderInteractiveSummary(transform:transform)
            if inspect { obs += "\n" + page.renderCompact(transform:transform) + "\n" + (await frame.inspectionText(in:rect)) }
            obs += history.record(root, turn:turn, transform:transform)
            inspect = false
            guard !obs.contains("PrivateFixture") else { throw Failure.scope }
            let result = try await engine.streamNextTurn(observationText: obs,frame:frame,reasoningEffort:.high,onTokenChunk:{_ in})
            let parser = StreamingCommandParser()
            var note = [String]()
            print("Turn \(turn): " + result.rawAssistantText.prefix(150))
            fflush(stdout)
            if let feedback = result.harnessFeedback { print("Feedback: " + feedback) }
            burst: for update in parser.feed(result.rawAssistantText) + parser.finish() {
                guard case let .ready(action) = update.operation else { continue }
                if case .done = action {
                    print("Events:\n" + packet.log)
                    print("Report:\n" + result.rawAssistantText)
                    let invoice = ["Ausgewählt 103", "Geladen 103 · 94,60 €"]
                    let rest = ["Details · Projekt Süd", "Vorschau · März-17", "Vorschau · April-17", "November · Kennung 343"]
                    let events = packet.log.split(separator: "\n").map(String.init)
                    // The prompt permits skipping the second click if it is ambiguous.
                    let sequences: [[String]] = [invoice + invoice + rest, invoice + rest]
                    let valid = sequences.contains { sequence in
                        let numbered: [String] = sequence.enumerated().map { index, event in
                            "\(index + 1) · \(event)"
                        }
                        return numbered == events
                    }
                    guard valid else { throw Failure.incomplete }
                    return
                }
                if case .stop = action { throw Failure.incomplete }
                guard let resolved = PageAction.resolve(action, root:root, transform:transform) else {
                    note.append("Blocked by page scope. Use visible targets and explicit coordinates.")
                    break
                }
                func at(_ point: CGPoint, _ op: String) -> Input {
                    Input(op:op,x:Int(point.x-rect.minX),y:Int(point.y-rect.minY))
                }
                var input: Input
                switch resolved {
                case .observeChange:
                    let change = try await graph.waitForPageChange(from:root, in:app, display:display)
                    guard change != .identityLost else { throw Failure.scope }
                    note.append(change.note)
                    inspect = true
                    break burst
                case .passive:
                    if case .inspect = action { inspect = true; break burst }
                    if case .local(.waitFor) = action { try await Task.sleep(for:.seconds(2)) }
                    continue
                case .control(let target, let focus):
                    guard let bounds = graph.liveNode(target.id,pid:pid,expected:target)?.frame else {
                        note.append("Target changed. Observe again."); break burst
                    }
                    input = at(CGPoint(x:bounds.midX,y:bounds.midY), focus ? "focus" : "click")
                case .pointer(let point):
                    input = at(point,"click")
                    if case .scroll(let dy,_,_) = action {
                        input = at(point,"scroll")
                        input.delta = -Int(max(-1200,min(1200,dy)))
                    }
                case .editing:
                    switch action {
                    case let .text(value): input = Input(op:"text",text:String(value.prefix(60)))
                    case .press(["cmd","a"]), .press(["command","a"]): input = Input(op:"select")
                    default: input = Input(op:"text")
                    }
                }
                let after = try await exchange(input,request:request.fileHandleForWriting,response:response.fileHandleForReading)
                guard !after.log.contains("Fehlaktion") else { throw Failure.incomplete }
                note.append("Dispatched " + input.op + ". Verify the next screen.")
            }
            engine.completeToolTurn(events:[],note:note.joined(separator:" "))
        }
        throw Failure.limit
    }
}

import ActionDSL
import AppKit
import CaptureCore
import CerebrasEngine
import Foundation

/// A reproducible first-action benchmark. Only generated fixture pixels and
/// prompts leave the machine. None of the returned commands are executed.
enum ModelCheck {
    private struct Fixture {
        let label: String
        let prompt: String
        let image: CapturedFrame
        let expected: CGRect
    }

    @MainActor private static func fixture(_ n: Int) throws -> Fixture {
        let groups = [
            ["Archive","Drafts","Sent","Inbox","Promotions","Spam","All mail","Flagged","Unread","Trash"],
            ["Audio","Battery","Display","General","Network","Mouse","Keyboard","Focus","Appearance","Wallpaper"],
            ["Berichte","Übersicht","Planung","Verträge","Kontakte","Projekte","Anfragen","Abrechnung","Aufgaben","Termine"],
            ["Chart","Text","Shape","Table","Comment","Media","Line","Formula","Image","Header"],
            ["Monday","Wednesday","Saturday","Sunday","Tuesday","Friday","Thursday","Today","Tomorrow","Yesterday"]
        ]
        let row = n / 10, index = n % 10, labels = groups[row]
        let title = ["Mail","Settings","Büro","Insert","Calendar"][row]
        let (frame, boxes) = try render(title: title, labels: labels, variant: index, row: row)
        let instruction = row == 2 ? "Klicke einmal auf" : "Click once on"
        return Fixture(label: labels[index], prompt: "User goal: \(instruction) \(labels[index]).\nPicture: 960x600. No accessibility labels available.", image:frame, expected:boxes[index])
    }

    @MainActor static func render(title: String, labels: [String], variant: Int, row: Int) throws -> (CapturedFrame, [CGRect]) {
        let size = CGSize(width: 960, height: 600)
        let bounds = CGRect(origin: .zero, size: size)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 960, pixelsHigh: 600, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { throw CaptureError.encodingFailed }
        let dark = variant % 2 == 0
        let columns = [1,2,3,5,4][row]
        let height = [37,55,50,45,42][row]
        var boxes = Array(repeating: CGRect.zero, count: labels.count)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.translateBy(x: 0, y: size.height)
        context.cgContext.scaleBy(x: 1, y: -1)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context.cgContext, flipped: true)
        (dark ? NSColor.black : NSColor.white).setFill()
        bounds.fill()
        let ink = dark ? NSColor.white : NSColor.black
        let font = NSFont.systemFont(ofSize: 16)
        let attributes: [NSAttributedString.Key:Any] = [.font: font, .foregroundColor: ink]
        (title as NSString).draw(at: CGPoint(x: 38,y: 30), withAttributes: attributes)
        for k in 0..<labels.count {
            let item = (k + variant * 3 + row) % labels.count
            let box = CGRect(x: 36 + k % columns * (890 / columns), y: 80 + k / columns * (height + 10),
                             width: min(320, 890 / columns - 14), height: height)
            (dark ? NSColor.darkGray : NSColor(white: 0.90, alpha: 1)).setFill()
            NSBezierPath(roundedRect: box, xRadius: 7, yRadius: 7).fill()
            (labels[item] as NSString).draw(at: CGPoint(x: box.minX+12,y: box.midY-10), withAttributes: attributes)
            boxes[item] = box
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let jpeg = rep.representation(using:.jpeg,properties:[.compressionFactor:0.80]) else { throw CaptureError.encodingFailed }
        let region = DisplayRegion(displayID:1,desktopBounds:bounds,pictureRect:bounds,isPrimaryView:true,isMouseDisplay:true)
        let frame = CapturedFrame(jpegData:jpeg,pictureSize:size,
            transform:.init(pictureSize:size,regions:[region],primaryRegion:region),capturedAt:Date(),
            monotonicSeconds:ProcessInfo.processInfo.systemUptime,captureMs:0,encodeMs:0,tileDiffScore:0,
            cursorPicturePoint:nil,displaySummary:"test")
        return (frame, boxes)
    }

    /// Score actual Vision results against layout rectangles computed before
    /// drawing. No expected positions are passed to the OCR matcher.
    @MainActor static func checkOCR() async throws -> Bool {
        var missed = [Int]()
        for index in 0..<50 {
            let item = try fixture(index)
            guard let image = NSBitmapImageRep(data: item.image.jpegData)?.cgImage else { throw CaptureError.encodingFailed }
            let bounds = CGRect(origin: .zero, size: item.image.pictureSize)
            let label = item.label
            let result = await Task.detached { ScreenCaptureManager.locateText(label, in: image, bounds: bounds) }.value
            if result.map({ item.expected.contains($0.desktopPoint) }) != true { missed.append(index) }
        }
        print("Vision OCR: \(50 - missed.count)/50 on generated screens. Missed fixture indices: \(missed)")
        let conflicts = [
            ("Open", "Reopen"), ("Save", "Saved"), ("Project 1", "Project 12"),
            ("Archive", "Unarchive"), ("Enable", "Enabled"), ("Send", "Resend")
        ]
        var wrong = 0
        for (query, other) in conflicts {
            let (frame, boxes) = try render(title: "Test", labels: [query, other, query], variant: 0, row: 0)
            guard let image = NSBitmapImageRep(data: frame.jpegData)?.cgImage else { throw CaptureError.encodingFailed }
            let bounds = CGRect(origin: .zero, size: frame.pictureSize)
            let hint = CGPoint(x: boxes[2].minX + 30, y: boxes[2].midY)
            let correct = await Task.detached {
                let duplicate = ScreenCaptureManager.locateText(query, in: image, bounds: bounds)
                let resolved = ScreenCaptureManager.locateText(query, in: image, bounds: bounds, near: hint)
                return duplicate == nil && resolved.map { boxes[2].contains($0.desktopPoint) } == true
            }.value
            if !correct { wrong += 1 }
            let (partial, _) = try render(title: "Test", labels: [other], variant: 0, row: 0)
            guard let single = NSBitmapImageRep(data: partial.jpegData)?.cgImage else { throw CaptureError.encodingFailed }
            if await Task.detached(operation: {
                ScreenCaptureManager.locateText(query, in: single, bounds: bounds)
            }).value != nil { wrong += 1 }
        }
        print("Ambiguous and partial labels: \(2 * conflicts.count - wrong)/\(2 * conflicts.count)")
        return missed.isEmpty && wrong == 0
    }

    private final class FirstClick: @unchecked Sendable {
        private let lock = NSLock()
        private let parser = StreamingCommandParser()
        private var click: (CGPoint?, Double)?
        func receive(_ chunk: String, start: Double) {
            lock.withLock {
                for update in parser.feed(chunk) where click == nil {
                    guard case .ready(let action) = update.operation else { continue }
                    switch action {
                    case .status, .move: continue
                    case .click(.left, 1, let pt): click = (pt, (ProcessInfo.processInfo.systemUptime-start)*1000)
                    default: click = (nil, 0)
                    }
                }
            }
        }
        func latency(in rect: CGRect) -> Double? {
            lock.withLock { guard let (point, ms) = click, let point, rect.contains(point) else { return nil }; return ms }
        }
    }

    /// Two synthetic turns, no real notes, screenshots, web requests from
    /// the model, or desktop execution. Only the OpenRouter transport is live.
    @MainActor static func parallelCheck(_ args: [String]) async throws -> Bool {
        guard let model = args.first, !model.hasPrefix("--"),
              args.count == 1 || (args.count == 2 && args[1] == "--saved-key") else {
            print("parallel-check MODEL [--saved-key]")
            return false
        }
        let saved = args.count == 2 ? UserDefaults(suiteName: "ai.t3.use")?.string(forKey: "use.openRouterApiKey") : nil
        guard let key = saved ?? ProcessInfo.processInfo.environment["OPENROUTER_API_KEY"], !key.isEmpty else {
            throw EngineError.missingAPIKey(.openRouter)
        }
        await ModelCatalog.shared.warm()
        let config = await ModelCatalog.shared.resolved(.init(provider: .openRouter, apiKey: key, model: model))
        guard config.supportsParallelReads else { print("Parallel tool support unavailable."); return false }
        let engine = CerebrasEngine(configuration: config)
        let image = try fixture(0).image
        engine.resetSession(pictureSize: image.pictureSize, cursorSpeed: .fast, memoryPreamble: "")
        let tools: Set<ReadTool> = [.inspect, .memory]
        let first = try await engine.streamNextTurn(observationText: """
            User goal: Synthetic test. In your first response call inspect_ui and read_memory(path: "preferences.md") together,
            exactly once each. No desktop actions. The results contain two synthetic test codes.
            On the next turn return done with only the UI code, a space, then the preferences code.
            """, frame: image, reasoningEffort: .low, readTools: tools, onTokenChunk: { _ in })
        print("First turn · \(first.readCalls.count) calls · USD \(first.billedUSD.map { String($0) } ?? "unknown")")
        guard first.readCalls.count == 2,
              Set(first.readCalls.map(\.operation)) == [.inspect, .memory("preferences.md")] else { return false }
        let ui = String(UUID().uuidString.prefix(6)), preference = String(UUID().uuidString.prefix(6))
        var scope = ResearchScope()
        let plan = ParallelReads.authorize(first.readCalls, scope:&scope, requests:["Inspect the UI and read preferences.md"])
        guard plan == first.readCalls else { return false }
        let results = try await ParallelReads.run(plan) { operation in
            if operation == .inspect { return "UI code: " + ui }
            return "Preferences code: " + preference
        }
        engine.completeToolTurn(events: [], note: nil, reads: results)
        let second = try await engine.streamNextTurn(observationText: "Same synthetic fixture. Report the two codes now.",
            frame: image, reasoningEffort: .low, readTools: tools, onTokenChunk: { _ in })
        print("Second turn · USD \(second.billedUSD.map { String($0) } ?? "unknown")")
        guard second.readCalls.isEmpty, !second.rawAssistantText.contains(where: \.isNewline),
              case .done(let answer) = StreamingCommandParser().parseCompletedLine(second.rawAssistantText),
              answer == ui + " " + preference else { return false }
        print("Verified two native calls and correct answer from separate results.")
        return true
    }

    @MainActor static func run(_ args: [String]) async throws {
        guard args.count >= 2, let count = Int(args[0]), (1...50).contains(count) else {
            print("model-check COUNT(1-50) MODEL [MODEL ...] [--saved-key]"); return
        }
        let saved = args.contains("--saved-key") ? UserDefaults(suiteName: "ai.t3.use")?.string(forKey: "use.openRouterApiKey") : nil
        guard let key = saved ?? ProcessInfo.processInfo.environment["OPENROUTER_API_KEY"], !key.isEmpty else {
            throw EngineError.missingAPIKey(.openRouter)
        }
        await ModelCatalog.shared.warm()
        let models = args.dropFirst().filter { $0 != "--saved-key" }
        for i in 0..<count {
            let test = try fixture((i * 13) % 50)
            for name in models {
                let config = await ModelCatalog.shared.resolved(.init(provider:.openRouter, apiKey:key, model:name))
                let engine = CerebrasEngine(configuration:config)
                engine.resetSession(pictureSize:test.image.pictureSize,cursorSpeed:.fast,memoryPreamble:"")
                let start = ProcessInfo.processInfo.systemUptime
                let first = FirstClick()
                do {
                    let result = try await engine.streamNextTurn(observationText:test.prompt,frame:test.image,
                        reasoningEffort:.none,onTokenChunk:{ first.receive($0, start:start) })
                    first.receive("\n", start:start)
                    let time = first.latency(in:test.expected)
                    print("\(i+1)\t\(name)\t\(time.map { String(Int($0)) } ?? "miss")\t\(Int(result.ttftMs))\t\(result.billedUSD.map { String($0) } ?? "-")\t\(result.providerName ?? "-")\t\(result.rawAssistantText.prefix(80).replacingOccurrences(of:"\n",with:" "))")
                } catch {
                    print("\(i+1)\t\(name)\terror\t-\t-\t-\t\(error.localizedDescription.prefix(150))")
                }
                fflush(stdout)
            }
        }
    }
}

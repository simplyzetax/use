import ActionDSL
import AppKit
import CaptureCore
import CerebrasEngine
import Foundation

/// A reproducible first-action benchmark. Only generated fixture pixels and
/// prompts leave the machine. None of the returned commands are executed.
enum ModelCheck {
    private struct Fixture {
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
        let size = CGSize(width: 960, height: 600)
        let bounds = CGRect(origin: .zero, size: size)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 960, pixelsHigh: 600, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { throw CaptureError.encodingFailed }
        let dark = n % 2 == 0
        let columns = [1,2,3,5,4][row]
        let height = [37,55,50,45,42][row]
        var expected = CGRect.zero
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
        (["Mail","Settings","Büro","Insert","Calendar"][row] as NSString).draw(at: CGPoint(x: 38,y: 30), withAttributes: attributes)
        for k in 0..<labels.count {
            let item = (k + index * 3 + row) % labels.count
            let box = CGRect(x: 36 + k % columns * (890 / columns), y: 80 + k / columns * (height + 10),
                             width: min(320, 890 / columns - 14), height: height)
            (dark ? NSColor.darkGray : NSColor(white: 0.90, alpha: 1)).setFill()
            NSBezierPath(roundedRect: box, xRadius: 7, yRadius: 7).fill()
            (labels[item] as NSString).draw(at: CGPoint(x: box.minX+12,y: box.midY-10), withAttributes: attributes)
            if item == index { expected = box }
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let jpeg = rep.representation(using:.jpeg,properties:[.compressionFactor:0.80]) else { throw CaptureError.encodingFailed }
        let region = DisplayRegion(displayID:1,desktopBounds:bounds,pictureRect:bounds,isPrimaryView:true,isMouseDisplay:true)
        let frame = CapturedFrame(jpegData:jpeg,pictureSize:size,
            transform:.init(pictureSize:size,regions:[region],primaryRegion:region),capturedAt:Date(),
            monotonicSeconds:ProcessInfo.processInfo.systemUptime,captureMs:0,encodeMs:0,tileDiffScore:0,
            cursorPicturePoint:nil,displaySummary:"test")
        let instruction = row == 2 ? "Klicke einmal auf" : "Click once on"
        return Fixture(prompt: "User goal: \(instruction) \(labels[index]).\nPicture: 960x600. No accessibility labels available.", image:frame, expected:expected)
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

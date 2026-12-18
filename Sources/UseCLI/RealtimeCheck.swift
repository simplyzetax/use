import Foundation
import AVFoundation

/// Closed synthetic test. No capture, microphone, disk inputs from the user,
/// model-selected tools, desktop dispatch, audio playback or retry loop.
@MainActor
enum RealtimeCheck {
    enum Model: String {
        case gemini = "google/gemini-live-1"
        case duplex = "google/gemini-live-duplex-1"
        case realtime = "openai/gpt-realtime-2.1"
        case voice = "openai/gpt-live-1.2"
    }
    enum Failure: Error { case arguments, keyMissing, speech, protocolError }
    enum Scenario: String, CaseIterable {
        case invoice, correction, shortcut
        var labels: [String] {
            switch self {
            case .invoice: ["Invoice 1030    28", "Invoice 130    61", "Invoice 103    47"]
            case .correction: ["April    39", "Mai    77", "März    18"]
            case .shortcut: ["Editor    42", "Keyboard    93", "Mouse    70"]
            }
        }
        var expected: String {
            switch self { case .invoice: "47"; case .correction: "39"; case .shortcut: "93" }
        }
        var text: String {
            switch self {
            case .invoice: "Which two digit code is next to invoice one hundred and three? Report that code using the tool."
            case .correction: "Nimm März. Nein, ich meinte April. Melde den zweistelligen Code neben dem richtigen Monat mit dem Werkzeug."
            case .shortcut: "In Preferences I need the shortcuts for editing. Report the two digit code of the most relevant category using the tool."
            }
        }
    }

    private static func speech(_ text: String, german: Bool) throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        proc.arguments = ["-v", german ? "Anna" : "Samantha", "-o", url.path, "--data-format=LEI16@24000", text]
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { throw Failure.speech }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        guard file.length > 0, file.length < 24000 * 12, file.processingFormat.sampleRate == 24000,
              let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))
        else { throw Failure.speech }
        try file.read(into: pcm)
        guard let channel = pcm.int16ChannelData else { throw Failure.speech }
        return Data(bytes: channel[0], count: Int(pcm.frameLength) * 2)
    }

    private static func send(_ event: [String: Any], to socket: URLSessionWebSocketTask) async throws {
        let json = try JSONSerialization.data(withJSONObject: event)
        try await socket.send(.string(String(decoding: json, as: UTF8.self)))
    }

    private static func start(_ model: Model, socket: URLSessionWebSocketTask) async throws {
        let format: [String: Any] = ["type": "audio/pcm", "rate": 24000]
        if model == .voice {
            try await send(["type": "session.start", "session": [
                "model": "gpt-live-1.2", "instructions": "Wait for the spoken request. Answer with only the requested color in English.",
                "audio": ["format": format, "output": ["voice": "marin"]]]], to: socket)
            return
        }
        let function: [String: Any] = ["type": "function", "name": "report_selection",
            "description": "Report the selected two-digit code from the picture. No action is executed.",
            "parameters": ["type": "object", "properties": ["code": ["type": "string"]], "required": ["code"]]]
        try await send(["type": "session.update", "session": [
            "type": "realtime", "instructions": "Listen to the complete user request, including any correction. Use the picture. Call report_selection once with the two digits as a string. Do not speak.",
            "output_modalities": ["audio"], "audio": ["input": ["format": format]],
            "tools": [function], "tool_choice": "auto"]], to: socket)
    }

    private static func stream(_ speech: Data, image: String, model: Model, socket: URLSessionWebSocketTask) async throws {
        if model == .gemini || model == .realtime {
            try await send(["type": "conversation.item.create", "item": [
                "type": "message", "role": "user", "content": [["type": "input_image", "image_url": "data:image/jpeg;base64," + image]]
            ]], to: socket)
        }
        let event = model == .voice ? "session.input_audio.append" : "input_audio_buffer.append"
        let clock = ContinuousClock()
        let start = clock.now
        // 100 ms PCM chunks, leading silence for the first image, trailing silence for VAD.
        for i in 0..<185 {
            try await clock.sleep(until: start.advanced(by: .milliseconds(i * 100)))
            if model == .duplex && i % 10 == 0 {
                try await send(["type": "input_video_buffer.append", "video": image], to: socket)
            }
            var audio = Data(count: 4800)
            let offset = (i - 5) * 4800
            if offset >= 0, offset < speech.count {
                let end = min(offset + 4800, speech.count)
                audio.replaceSubrange(0..<(end-offset), with: speech[offset..<end])
            }
            try await send(["type": event, "audio": audio.base64EncodedString()], to: socket)
        }
    }

    /// Calls in interrupted responses are discarded, including correct guesses.
    private struct Judge {
        private var pending = [String: String]()
        mutating func receive(_ event: [String: Any], expected: String) -> String? {
            switch event["type"] as? String {
            case "response.function_call_arguments.done":
                guard let id = event["response_id"] as? String, !id.isEmpty,
                      event["name"] as? String == "report_selection", let raw = event["arguments"] as? String,
                      let args = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
                      args.count == 1, let code = args["code"] as? String,
                      pending[id] == nil else { return "invalid-call" }
                pending[id] = code
            case "response.done":
                guard let response = event["response"] as? [String: Any], let id = response["id"] as? String,
                      let code = pending.removeValue(forKey: id), response["status"] as? String == "completed"
                else { return nil }
                return code == expected ? "pass" : "wrong-selection"
            default: break
            }
            return nil
        }

        static func voice(_ text: String) -> Bool {
            text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
                .lowercased() == "purple"
        }

        static func check() -> Bool {
            var judge = Judge()
            func call(_ code: String) -> String? {
                judge.receive(["type": "response.function_call_arguments.done", "response_id": "a",
                               "name": "report_selection", "arguments": "{\"code\":\"\(code)\"}"], expected: "47")
            }
            func finish(_ id: String, _ status: String) -> String? {
                judge.receive(["type": "response.done", "response": ["id": id, "status": status]], expected: "47")
            }
            return call("47") == nil && finish("b", "completed") == nil &&
                finish("a", "cancelled") == nil && finish("a", "completed") == nil &&
                call("28") == nil && finish("a", "completed") == "wrong-selection" &&
                call("47") == nil && finish("a", "completed") == "pass" &&
                call("47") == nil && call("28") == "invalid-call" &&
                voice("Purple.") && !voice("not purple") && !voice("purple then green")
        }
    }

    private static func fixtures(_ path: String) throws {
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        var manifest = [[String: String]]()
        for task in Scenario.allCases {
            let (frame, _) = try ModelCheck.render(title: "Test", labels: task.labels, variant: 0, row: 0)
            let file = task.rawValue + ".jpg"
            try frame.jpegData.write(to: directory.appendingPathComponent(file), options: .withoutOverwriting)
            let question = task.text.replacingOccurrences(of: " using the tool", with: "")
                .replacingOccurrences(of: " mit dem Werkzeug", with: "")
            manifest.append(["image": file, "prompt": question + " Reply with two digits only.", "expected": task.expected])
        }
        try JSONEncoder().encode(manifest).write(to: directory.appendingPathComponent("cases.json"), options: .withoutOverwriting)
    }

    static func run(_ args: [String]) async throws -> Bool {
        if args == ["--self-test"] {
            guard Judge.check() else { return false }
            print("Realtime judge passed offline checks.")
            return true
        }
        if args.count == 2, args[0] == "--fixtures" {
            try fixtures(args[1])
            return true
        }
        guard (args.count == 2 || (args.count == 3 && args[2] == "--saved-key")),
              let model = Model(rawValue: args[0]), let task = Scenario(rawValue: args[1]),
              model != .voice || task == .correction else { throw Failure.arguments }
        let key = args.count == 3 ? UserDefaults(suiteName: "ai.t3.use")?.string(forKey: "use.openRouterApiKey")
            : ProcessInfo.processInfo.environment["OPENROUTER_API_KEY"]
        guard let key, !key.isEmpty else { throw Failure.keyMissing }
        let utterance = model == .voice ? "Remember the color green. Actually, change it to purple. What is the final color?" : task.text
        let audio = try speech(utterance, german: model != .voice && task == .correction)
        let (frame, _) = try ModelCheck.render(title: "Test", labels: task.labels, variant: 0, row: 0)
        let session = URLSession(configuration: .ephemeral)
        var request = URLRequest(url: URL(string: "wss://openrouter.ai/api/alpha/realtime?model=" + model.rawValue)!)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = 1_048_576
        let startTime = ProcessInfo.processInfo.systemUptime
        let deadline = Task {
            try await Task.sleep(for: .seconds(22))
            socket.cancel(with: .goingAway, reason: nil)
        }
        var sender: Task<Void, Never>?
        defer {
            deadline.cancel()
            sender?.cancel()
            socket.cancel(with: .normalClosure, reason: nil)
            session.invalidateAndCancel()
        }
        socket.resume()
        var judge = Judge()
        var transcript = ""
        var events = Set<String>()
        func report(_ verdict: String) -> Bool {
            let elapsed = Int(1000 * (ProcessInfo.processInfo.systemUptime - startTime))
            print("\(model.rawValue)\t\(task.rawValue)\t\(verdict)\t\(elapsed)ms")
            if verdict != "pass" { print("Events: " + events.sorted().joined(separator: ", ")) }
            return verdict == "pass"
        }
        do {
            try await start(model, socket: socket)
            for _ in 0..<2000 {
                let message = try await socket.receive()
                let data: Data
                switch message {
                case .string(let s): data = Data(s.utf8)
                case .data(let d): data = d
                @unknown default: throw Failure.protocolError
                }
                guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let type = object["type"] as? String else { throw Failure.protocolError }
                if type.count < 64, type.allSatisfy({ $0.isLetter || "._".contains($0) }) { events.insert(type) }
                if type == "error" {
                    let code = (object["error"] as? [String: Any])?["code"] as? String ?? "unknown"
                    return report("error-" + code.prefix(50).filter { $0.isLetter || $0 == "_" })
                }
                if sender == nil, type == "session.updated" || type == "session.started" {
                    sender = Task {
                        do { try await stream(audio, image: frame.jpegData.base64EncodedString(), model: model, socket: socket) }
                        catch { socket.cancel(with: .goingAway, reason: nil) }
                    }
                }
                if model != .voice, let verdict = judge.receive(object, expected: task.expected) {
                    return report(verdict)
                }
                if model == .voice, type.contains("output"), type.contains("transcript") {
                    if type.hasSuffix(".delta") { transcript += object["delta"] as? String ?? "" }
                    if type.hasSuffix(".done") {
                        return report(Judge.voice(object["transcript"] as? String ?? transcript) ? "pass" : "wrong-color")
                    }
                }
            }
            return report("event-limit")
        } catch {
            if let code = (socket.response as? HTTPURLResponse)?.statusCode, code != 101 { return report("http-\(code)") }
            return report("closed-\(socket.closeCode.rawValue)-\((error as NSError).code)")
        }
    }
}

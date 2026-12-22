@preconcurrency import AVFoundation
import Foundation

public enum VoiceEngineMode: String, CaseIterable, Codable, Sendable {
    case hybridOpenRouter = "hybrid_openrouter"
    case appleOnDevice = "apple_on_device"

    public var displayName: String {
        switch self {
        case .hybridOpenRouter: return "OpenRouter Hybrid (Fast & Accurate)"
        case .appleOnDevice: return "Apple On-Device (Offline)"
        }
    }
}

public enum VoiceLanguage: String, CaseIterable, Codable, Sendable {
    case auto = "auto"
    case german = "de"
    case english = "en"

    public var displayName: String {
        switch self {
        case .auto: return "Auto (Deutsch & English)"
        case .german: return "Deutsch"
        case .english: return "English"
        }
    }

    public var apiLanguageCode: String? {
        switch self {
        case .auto: return nil
        case .german: return "de"
        case .english: return "en"
        }
    }

    public var speechLocaleIdentifier: String? {
        switch self {
        case .auto: return nil
        case .german: return "de-DE"
        case .english: return "en-US"
        }
    }
}

public struct VoiceTranscriptionConfig: Equatable, Sendable {
    public static let defaultModel = "mistralai/voxtral-mini-transcribe-3-0"

    public static let suggestedModels: [String] = [
        "mistralai/voxtral-mini-transcribe-3-0",
        "microsoft/mai-transcribe-2.5",
        "openai/whisper-large-v3-turbo",
        "openai/gpt-transcribe",
        "elevenlabs/scribe-v2",
        "mistralai/voxtral-small-transcribe-3-0",
    ]

    public var mode: VoiceEngineMode
    public var model: String
    public var language: VoiceLanguage
    public var openRouterApiKey: String

    public init(
        mode: VoiceEngineMode = .hybridOpenRouter,
        model: String = Self.defaultModel,
        language: VoiceLanguage = .auto,
        openRouterApiKey: String = ""
    ) {
        self.mode = mode
        self.model = model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Self.defaultModel : model
        self.language = language
        self.openRouterApiKey = openRouterApiKey
    }

    public var usesCloudSTT: Bool {
        mode == .hybridOpenRouter && !openRouterApiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// Thread-safe 16 kHz mono PCM utterance recorder with 600 ms pre-roll ring buffer and language-agnostic adaptive energy VAD.
/// Keeps the last ~600 ms while idle so soft first syllables in any language (DE/EN/etc.) are never clipped!
public final class VoiceAudioBuffer: @unchecked Sendable {
    public static let targetSampleRate = 16_000
    private let lock = NSLock()
    private let preRollCapacity = 9_600 // 600 ms at 16 kHz
    private let maxUtteranceSamples = 16_000 * 30 // 30 s cap

    private var preRoll: [Int16] = []
    private var recording: [Int16] = []
    private var activeSpeech = false
    private var speechEndEmitted = false
    private var noiseFloor: Float = 0.008
    private var lastVoiceUptime: Double = 0
    private var speechStartUptime: Double = 0

    /// Returns `(speechStartUptime, lastVoiceUptime)` for temporal deictic alignment.
    public func currentSpeechWindow() -> (start: Double, end: Double)? {
        lock.lock()
        defer { lock.unlock() }
        guard speechStartUptime > 0, lastVoiceUptime >= speechStartUptime else { return nil }
        return (speechStartUptime, lastVoiceUptime)
    }

    public init() {}

    public func reset() {
        lock.lock()
        preRoll.removeAll(keepingCapacity: true)
        recording.removeAll(keepingCapacity: true)
        activeSpeech = false
        speechEndEmitted = false
        noiseFloor = 0.008
        lastVoiceUptime = 0
        speechStartUptime = 0
        lock.unlock()
    }

    public enum VADEvent: Equatable, Sendable {
        case idle
        case speaking
        case speechEnded
    }

    /// Appends raw audio from AVAudioEngine, resamples to 16 kHz mono Int16, and tracks adaptive VAD state.
    public func append(buffer: AVAudioPCMBuffer, rms: Float, now: Double = ProcessInfo.processInfo.systemUptime) -> VADEvent {
        guard let channelData = buffer.floatChannelData?[0] else { return .idle }
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return .idle }
        let inRate = buffer.format.sampleRate
        guard inRate > 0 else { return .idle }

        let resampled = Self.resampleTo16kMono(channelData: channelData, frameCount: frameCount, inputSampleRate: inRate)
        return appendSamples(resampled, rms: rms, now: now)
    }

    /// Direct sample overload for unit testing without an AVAudioPCMBuffer.
    public func appendSamples(_ samples: [Int16], rms: Float, now: Double = ProcessInfo.processInfo.systemUptime) -> VADEvent {
        lock.lock()
        defer { lock.unlock() }

        let startThreshold = max(Float(0.018), noiseFloor * 2.5)
        let holdThreshold = max(Float(0.012), noiseFloor * 1.8)

        if !activeSpeech {
            preRoll.append(contentsOf: samples)
            if preRoll.count > preRollCapacity {
                preRoll.removeFirst(preRoll.count - preRollCapacity)
            }
            if rms >= startThreshold {
                activeSpeech = true
                speechEndEmitted = false
                speechStartUptime = now
                lastVoiceUptime = now
                recording = preRoll
                preRoll.removeAll(keepingCapacity: true)
                return .speaking
            }
            // Slowly adapt ambient noise floor while quiet so both quiet rooms and noisy rooms work smoothly
            let clampedQuiet = min(rms, 0.045)
            noiseFloor = max(0.003, min(0.040, noiseFloor * 0.94 + clampedQuiet * 0.06))
            return .idle
        } else {
            if recording.count < maxUtteranceSamples {
                let remaining = maxUtteranceSamples - recording.count
                recording.append(contentsOf: samples.prefix(remaining))
            }
            if rms >= holdThreshold {
                lastVoiceUptime = now
                speechEndEmitted = false
                return .speaking
            }
            let silenceDuration = now - lastVoiceUptime
            let spokenDuration = lastVoiceUptime - speechStartUptime
            let hitLengthCap = recording.count >= maxUtteranceSamples
            // Adaptive fast endpointing: after a solid >=1.0s spoken clause, commit at 0.52s of silence
            // (cuts ~380ms dead air vs fixed 0.90s); shorter utterances keep a 0.78s grace pause.
            let silenceCutoff: Double = spokenDuration >= 1.0 ? 0.52 : 0.78
            if !speechEndEmitted && (hitLengthCap || (silenceDuration >= silenceCutoff && spokenDuration >= 0.22)) {
                speechEndEmitted = true
                return .speechEnded
            }
            // Discard ultra-short transient clicks/taps (< 0.22 s) that went silent for > 0.70 s
            if silenceDuration >= 0.70 && spokenDuration < 0.22 {
                recording.removeAll(keepingCapacity: true)
                activeSpeech = false
                speechEndEmitted = false
                return .idle
            }
            return .speaking
        }
    }

    public func isActivelySpeaking(now: Double = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeSpeech && (now - lastVoiceUptime) < 0.80
    }

    /// Marks speech active externally (e.g. when local Apple Speech emits a partial transcript).
    public func markSpeechDetected(now: Double = ProcessInfo.processInfo.systemUptime) {
        lock.lock()
        defer { lock.unlock() }
        if !activeSpeech {
            activeSpeech = true
            speechEndEmitted = false
            speechStartUptime = now
            lastVoiceUptime = now
            recording = preRoll
            preRoll.removeAll(keepingCapacity: true)
        } else {
            lastVoiceUptime = now
            speechEndEmitted = false
        }
    }

    /// Drains the current utterance as a 16 kHz 16-bit mono WAV if it contains real speech energy.
    public func drainWAVIfSubstantial() -> Data? {
        lock.lock()
        let samples = recording
        recording.removeAll(keepingCapacity: true)
        preRoll.removeAll(keepingCapacity: true)
        activeSpeech = false
        speechEndEmitted = false
        lastVoiceUptime = 0
        speechStartUptime = 0
        lock.unlock()

        // Require at least 0.22 s of audio (~3520 samples) and non-trivial speech energy
        guard samples.count >= 3_520, Self.hasSpeechEnergy(samples) else { return nil }
        return Self.encodeWAV(samples: samples, sampleRate: Self.targetSampleRate)
    }

    public static func resampleTo16kMono(channelData: UnsafePointer<Float>, frameCount: Int, inputSampleRate: Double) -> [Int16] {
        let ratio = inputSampleRate / Double(targetSampleRate)
        let outCount = max(1, Int(Double(frameCount) / ratio))
        var out = [Int16](repeating: 0, count: outCount)
        for i in 0..<outCount {
            let srcPos = Double(i) * ratio
            let idx = min(frameCount - 1, Int(srcPos))
            let nextIdx = min(frameCount - 1, idx + 1)
            let frac = Float(srcPos - Double(idx))
            let sample = channelData[idx] * (1.0 - frac) + channelData[nextIdx] * frac
            let clamped = max(-1.0, min(1.0, sample))
            out[i] = Int16(clamped * 32767.0)
        }
        return out
    }

    public static func hasSpeechEnergy(_ samples: [Int16]) -> Bool {
        guard !samples.isEmpty else { return false }
        var sumSq: Double = 0
        var peak: Int32 = 0
        for s in samples {
            let v = Int32(s)
            let a = abs(v)
            if a > peak { peak = a }
            sumSq += Double(v) * Double(v)
        }
        let rms = sqrt(sumSq / Double(samples.count)) / 32768.0
        return peak >= 160 && rms >= 0.0018
    }

    public static func encodeWAV(samples: [Int16], sampleRate: Int = targetSampleRate) -> Data {
        let dataByteCount = samples.count * MemoryLayout<Int16>.size
        var data = Data(capacity: 44 + dataByteCount)

        func appendASCII(_ s: String) { data.append(contentsOf: s.utf8) }
        func appendLE32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendLE16(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        appendASCII("RIFF")
        appendLE32(UInt32(36 + dataByteCount))
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendLE32(16) // PCM chunk size
        appendLE16(1)  // PCM format
        appendLE16(1)  // Mono
        appendLE32(UInt32(sampleRate))
        appendLE32(UInt32(sampleRate * 2)) // Byte rate (16-bit mono)
        appendLE16(2)  // Block align
        appendLE16(16) // Bits per sample
        appendASCII("data")
        appendLE32(UInt32(dataByteCount))
        samples.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress {
                let raw = UnsafeRawBufferPointer(start: base, count: dataByteCount)
                data.append(contentsOf: raw)
            }
        }
        return data
    }
}

/// Persistent HTTP/2 client for OpenRouter's unified `/api/v1/audio/transcriptions` STT endpoint.
public final class CloudTranscriber: @unchecked Sendable {
    public static let endpointURL = URL(string: "https://openrouter.ai/api/v1/audio/transcriptions")!
    private let session: URLSession

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.default
            cfg.httpMaximumConnectionsPerHost = 2
            cfg.timeoutIntervalForRequest = 12
            cfg.timeoutIntervalForResource = 20
            cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: cfg)
        }
    }

    /// Pre-warms TCP + TLS/HTTP2 connection to OpenRouter when Live Voice turns on.
    public func prewarm() {
        var req = URLRequest(url: Self.endpointURL)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 3
        session.dataTask(with: req) { _, _, _ in }.resume()
    }

    public static func buildRequest(wavData: Data, config: VoiceTranscriptionConfig) throws -> URLRequest {
        let model = config.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? VoiceTranscriptionConfig.defaultModel
            : config.model.trimmingCharacters(in: .whitespacesAndNewlines)

        var body: [String: Any] = [
            "model": model,
            "input_audio": [
                "data": wavData.base64EncodedString(),
                "format": "wav",
            ],
            "response_format": "json",
        ]
        if let lang = config.language.apiLanguageCode {
            body["language"] = lang
        }
        if model.lowercased().contains("whisper-large-v3") {
            body["provider"] = ["order": ["groq"], "sort": "latency"]
        }

        var req = URLRequest(url: endpointURL)
        req.httpMethod = "POST"
        req.setValue("Bearer \(config.openRouterApiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("https://t3.codes/use", forHTTPHeaderField: "HTTP-Referer")
        req.setValue("Use macOS Agent", forHTTPHeaderField: "X-Title")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return req
    }

    public func transcribe(wavData: Data, config: VoiceTranscriptionConfig) async throws -> String {
        guard config.usesCloudSTT else { return "" }
        let request = try Self.buildRequest(wavData: wavData, config: config)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let snippet = String(decoding: data.prefix(200), as: UTF8.self)
            throw NSError(domain: "CloudTranscriber", code: code, userInfo: [NSLocalizedDescriptionKey: "STT HTTP \(code): \(snippet)"])
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = obj["text"] as? String else {
            return ""
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

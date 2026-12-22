@preconcurrency import AVFoundation
import Foundation
@preconcurrency import Speech

/// Classifies live spoken phrases for Skydive-style voice interaction:
/// - `.stop`: immediate hard stop ("stop", "stopp", "abbrechen", "hör auf")
/// - `.interrupt`: course-correction / pause mid-action ("warte", "halt", "nein", "nee", "nicht", "wait", "hold on")
/// - `.steer`: non-blocking guidance while the agent keeps working in parallel
public enum VoiceIntent: Equatable, Sendable {
    case stop
    case interrupt
    case steer

    private static let exactStopPhrases: Set<String> = [
        "stop", "stopp", "stop everything", "cancel", "abbrechen", "hör auf", "aufhören",
        "stopp alles", "alles stoppen", "beenden", "stop it", "abort",
    ]

    private static let interruptPrefixes: [String] = [
        "stopp ", "stop ", "warte", "wart mal", "moment", "halt", "pause",
        "nein", "nee", "ne,", "nicht ", "falsch", "anders", "nochmal",
        "wait", "hold on", "no,", "no ", "don't", "dont", "wrong", "actually",
    ]

    public static func normalize(_ raw: String) -> String {
        raw.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    }

    /// Evaluated on live partial transcripts so hard stops and course-corrections
    /// fire in <150 ms without pausing the agent on ordinary talk-while-working speech.
    public static func classifyPartial(_ raw: String) -> VoiceIntent {
        let norm = normalize(raw)
        guard !norm.isEmpty else { return .steer }
        if exactStopPhrases.contains(norm) { return .stop }
        let trimmedLower = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in interruptPrefixes {
            if norm == prefix.trimmingCharacters(in: .whitespacesAndNewlines) ||
                norm.hasPrefix(prefix) || trimmedLower.hasPrefix(prefix) {
                return .interrupt
            }
        }
        return .steer
    }

    /// Evaluated when an utterance finishes after silence endpointing.
    public static func classifyFinal(_ raw: String) -> VoiceIntent {
        let norm = normalize(raw)
        if exactStopPhrases.contains(norm) { return .stop }
        return .steer
    }
}

/// Thread-safe holder allowing seamless speech-request rollover without stopping AVAudioEngine.
private final class VoiceRequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?

    func set(_ newRequest: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock()
        request = newRequest
        lock.unlock()
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let current = request
        lock.unlock()
        current?.append(buffer)
    }
}

/// Nonisolated Swift 6 bridge for TCC / CoreAudio / Speech callbacks.
/// Defining these outside `@MainActor` prevents Swift 6 from inserting `dispatch_assert_queue(main)`
/// traps when macOS invokes TCC, CoreAudio, or Speech callbacks on background/real-time threads.
private enum VoiceBridge {
    static func requestMicPermission() async -> Bool {
        await withCheckedContinuation { cont in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                cont.resume(returning: granted)
            }
        }
    }

    static func requestSpeechPermission() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status)
            }
        }
    }

    static func installTap(
        on inputNode: AVAudioInputNode,
        format: AVAudioFormat,
        box: VoiceRequestBox,
        audioBuffer: VoiceAudioBuffer,
        onAudioTick: @escaping @Sendable (Float, VoiceAudioBuffer.VADEvent) -> Void
    ) {
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            box.append(buffer)
            let rms = computeRMS(buffer: buffer)
            let vad = audioBuffer.append(buffer: buffer, rms: rms)
            onAudioTick(rms, vad)
        }
    }

    static func startRecognition(
        recognizer: SFSpeechRecognizer,
        request: SFSpeechAudioBufferRecognitionRequest,
        onResult: @escaping @Sendable (String?, Bool, Error?) -> Void
    ) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            onResult(text, isFinal, error)
        }
    }

    static func computeRMS(buffer: AVAudioPCMBuffer) -> Float {
        guard let channelData = buffer.floatChannelData?[0] else { return 0 }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<count {
            let s = channelData[i]
            sum += s * s
        }
        return min(1.0, sqrt(sum / Float(count)) * 5.5)
    }
}

/// Skydive-style silent, continuous hands-free voice controller:
/// - Streams microphone audio continuously via AVAudioEngine with live RMS metering & 16 kHz PCM pre-roll buffer
/// - Hybrid mode (default when OpenRouter key is configured):
///   - Local Apple Speech provides instant <150 ms live preview + immediate "Stopp!" / "Warte!" barge-in
///   - On utterance end (~0.6 s silence), sends the exact 16 kHz WAV clip to OpenRouter `/api/v1/audio/transcriptions`
///     (default `mistralai/voxtral-mini-transcribe-3-0`, ~300–450 ms, ZDR, top DE+EN accuracy)
///   - Local energy VAD also captures utterances even if macOS Speech locale doesn't recognize the language
///   - Graceful fallback to local Apple transcript if offline or without an OpenRouter key
/// - Completely silent (no TTS, no audio beeps) — all agent feedback appears on screen
@MainActor
public final class VoiceController: ObservableObject {
    @Published public private(set) var isListening: Bool = false
    @Published public private(set) var isSpeaking: Bool = false
    @Published public private(set) var isTranscribing: Bool = false
    @Published public private(set) var liveTranscript: String = ""
    @Published public private(set) var lastSentUtterance: String?
    @Published public private(set) var audioLevel: Float = 0.0
    @Published public private(set) var lastError: String?

    public var transcriptionConfig = VoiceTranscriptionConfig() {
        didSet {
            if isListening, oldValue != transcriptionConfig {
                if transcriptionConfig.usesCloudSTT {
                    cloudTranscriber.prewarm()
                }
                liveTranscript = ""
                if speechAuthorized {
                    beginRecognitionSegment()
                }
            }
        }
    }

    /// Fired immediately on partial stop words ("stop", "stopp", "abbrechen")
    public var onVoiceStop: (() -> Void)?
    /// Fired immediately on partial correction/pause words ("warte", "nein", "halt", "wait")
    public var onVoiceInterrupt: ((String) -> Void)?
    /// Legacy alias kept for compatibility — no longer fires on random background noise.
    public var onBargeInDetected: (() -> Void)?
    public var onPartialTranscript: ((String) -> Void)?
    public var onFinalUtterance: ((String) -> Void)?
    /// Fired alongside `onFinalUtterance` with the acoustic speech window `(startUptime, endUptime)` for temporal deixis.
    public var onFinalUtteranceWindow: ((String, Double, Double) -> Void)?

    private var audioEngine = AVAudioEngine()
    private let requestBox = VoiceRequestBox()
    private let audioBuffer = VoiceAudioBuffer()
    private let cloudTranscriber = CloudTranscriber()
    private var speechAuthorized = false
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var taskGeneration = UUID()
    private var endpointTimer: Timer?
    private var rolloverTimer: Timer?
    private var clearSentTimer: Timer?
    private var activeCloudJobs = 0
    private var interruptFiredForUtterance: Bool = false
    private var stopFiredForUtterance: Bool = false

    public init() {}

    /// Picks the Apple Speech recognizer matching the configured language.
    /// In Cloud Hybrid mode, only uses strictly on-device Apple Speech (never streams audio to Apple servers).
    private func resolveLocalRecognizer() -> (recognizer: SFSpeechRecognizer?, showsPreview: Bool) {
        if let explicitID = transcriptionConfig.language.speechLocaleIdentifier {
            let r = SFSpeechRecognizer(locale: Locale(identifier: explicitID))
            if transcriptionConfig.usesCloudSTT {
                if let r, r.supportsOnDeviceRecognition {
                    return (r, true)
                }
                // Fall back to on-device en-US strictly for silent <150ms "Stop/Stopp" barge-in (no English gibberish in UI)
                let fallback = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
                if let fallback, fallback.supportsOnDeviceRecognition {
                    return (fallback, false)
                }
                return (nil, false)
            }
            return (r ?? SFSpeechRecognizer(locale: Locale.current), true)
        }

        // .auto (Multilingual DE & EN):
        let current = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
        if transcriptionConfig.usesCloudSTT {
            // In multilingual Auto + Cloud STT, Apple's single-language en-US recognizer turns German into English gibberish.
            // Keep it running silently on-device ONLY for instant <150 ms "Stop/Stopp" barge-in!
            if let current, current.supportsOnDeviceRecognition {
                return (current, false)
            }
            return (nil, false)
        }
        return (current, true)
    }

    public func clearError() {
        lastError = nil
    }

    public func requestPermissions() async -> Bool {
        let micGranted = await VoiceBridge.requestMicPermission()
        guard micGranted else { return false }
        let speechStatus = await VoiceBridge.requestSpeechPermission()
        speechAuthorized = (speechStatus == .authorized)
        // Cloud STT only requires microphone access; Apple On-Device requires Speech permission too.
        return speechAuthorized || transcriptionConfig.usesCloudSTT
    }

    public func toggleListening() async {
        if isListening {
            stopListening()
        } else {
            await startListening()
        }
    }

    public func startListening() async {
        guard !isListening else { return }
        let authorized = await requestPermissions()
        guard authorized else {
            lastError = "Enable Microphone & Speech Recognition in System Settings → Privacy & Security."
            return
        }
        let localRec = resolveLocalRecognizer().recognizer
        if !transcriptionConfig.usesCloudSTT, (localRec == nil || localRec?.isAvailable == false) {
            lastError = "Speech recognizer is unavailable on this Mac."
            return
        }

        lastError = nil
        liveTranscript = ""
        lastSentUtterance = nil
        isSpeaking = false
        interruptFiredForUtterance = false
        stopFiredForUtterance = false
        audioBuffer.reset()

        if transcriptionConfig.usesCloudSTT {
            cloudTranscriber.prewarm()
        }

        // Recreate engine cleanly in case audio hardware route changed (e.g. AirPods connect/disconnect)
        audioEngine.stop()
        audioEngine.reset()
        audioEngine = AVAudioEngine()

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            lastError = "No active microphone input device found."
            return
        }

        VoiceBridge.installTap(on: inputNode, format: format, box: requestBox, audioBuffer: audioBuffer) { [weak self] rms, vad in
            Task { @MainActor [weak self] in
                guard let self, self.isListening else { return }
                let smoothed = rms > self.audioLevel ? (self.audioLevel * 0.4 + rms * 0.6) : (self.audioLevel * 0.82 + rms * 0.18)
                self.audioLevel = min(1.0, smoothed)
                switch vad {
                case .speaking:
                    if !self.isSpeaking { self.isSpeaking = true }
                case .speechEnded:
                    // Adaptive acoustic VAD detected end of spoken phrase — works identically for German, English, and mixed speech!
                    self.flushCurrentUtterance(rollover: true)
                case .idle:
                    if self.isSpeaking && self.liveTranscript.isEmpty && !self.audioBuffer.isActivelySpeaking() {
                        self.isSpeaking = false
                    }
                }
            }
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            lastError = "Could not start microphone: \(error.localizedDescription)"
            inputNode.removeTap(onBus: 0)
            return
        }

        isListening = true
        if speechAuthorized {
            beginRecognitionSegment()
        }
    }

    public func stopListening() {
        guard isListening else { return }
        endpointTimer?.invalidate()
        endpointTimer = nil
        rolloverTimer?.invalidate()
        rolloverTimer = nil
        clearSentTimer?.invalidate()
        clearSentTimer = nil

        flushCurrentUtterance(rollover: false)

        taskGeneration = UUID()
        requestBox.set(nil)
        audioBuffer.reset()
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionRequest = nil
        recognitionTask = nil
        isListening = false
        isSpeaking = false
        liveTranscript = ""
        audioLevel = 0.0
    }

    /// Starts (or seamlessly swaps in) a fresh SFSpeechRecognitionTask while AVAudioEngine keeps running.
    private func beginRecognitionSegment() {
        rolloverTimer?.invalidate()
        endpointTimer?.invalidate()

        let previousReq = recognitionRequest
        let previousTask = recognitionTask
        previousReq?.endAudio()
        previousTask?.cancel()
        recognitionRequest = nil
        recognitionTask = nil
        requestBox.set(nil)

        let resolved = resolveLocalRecognizer()
        guard isListening, speechAuthorized, let recognizer = resolved.recognizer, recognizer.isAvailable else { return }
        let showsPreview = resolved.showsPreview
        let cloudMode = transcriptionConfig.usesCloudSTT

        let generation = UUID()
        taskGeneration = generation
        interruptFiredForUtterance = false
        stopFiredForUtterance = false

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        recognitionRequest = request
        requestBox.set(request)

        // Proactively roll over before Apple's 60-second recognition task limit!
        rolloverTimer = Timer.scheduledTimer(withTimeInterval: 48.0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isListening, self.taskGeneration == generation else { return }
                if !self.transcriptionConfig.usesCloudSTT && !self.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.flushCurrentUtterance(rollover: true)
                } else {
                    self.beginRecognitionSegment()
                }
            }
        }

        recognitionTask = VoiceBridge.startRecognition(recognizer: recognizer, request: request) { [weak self] rawText, isFinal, error in
            Task { @MainActor [weak self] in
                guard let self, self.isListening, self.taskGeneration == generation else { return }
                if let rawText {
                    let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        self.handlePartialIntent(text, allowInterrupt: showsPreview)
                        if showsPreview && text != self.liveTranscript {
                            self.liveTranscript = text
                            self.isSpeaking = true
                            self.audioBuffer.markSpeechDetected()
                            self.onPartialTranscript?(text)
                            // In Cloud Hybrid mode, acoustic VAD owns endpointing so single-language Apple Speech
                            // NEVER chops German or mixed-language sentences in half!
                            if !cloudMode {
                                self.scheduleEndpointFlush()
                            }
                        }
                    }
                    if isFinal {
                        if cloudMode {
                            self.beginRecognitionSegment()
                        } else {
                            self.flushCurrentUtterance(rollover: true)
                        }
                        return
                    }
                }
                if let error {
                    let nsErr = error as NSError
                    // Recover seamlessly from normal Apple Speech timeouts / no-speech (1110) / session limits (203/209/301)
                    let recoverable = [203, 209, 216, 301, 1110].contains(nsErr.code)
                    if cloudMode {
                        // Never flush/chop active cloud recording when background Apple Speech times out!
                        self.beginRecognitionSegment()
                    } else if recoverable {
                        self.flushCurrentUtterance(rollover: true)
                    } else {
                        self.lastError = error.localizedDescription
                        self.beginRecognitionSegment()
                    }
                }
            }
        }
    }

    private func handlePartialIntent(_ text: String, allowInterrupt: Bool) {
        switch VoiceIntent.classifyPartial(text) {
        case .stop:
            guard !stopFiredForUtterance else { return }
            stopFiredForUtterance = true
            endpointTimer?.invalidate()
            liveTranscript = ""
            isSpeaking = false
            _ = audioBuffer.drainWAVIfSubstantial()
            showSentBadge("Stop")
            onVoiceStop?()
            beginRecognitionSegment()
        case .interrupt:
            guard allowInterrupt, !interruptFiredForUtterance else { return }
            interruptFiredForUtterance = true
            onVoiceInterrupt?(text)
            onBargeInDetected?()
        case .steer:
            break
        }
    }

    private func scheduleEndpointFlush() {
        endpointTimer?.invalidate()
        let complete = liveTranscript.last.map { ".!?".contains($0) } ?? false
        let interval = complete ? 0.36 : 0.72
        endpointTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Don't cut off the user while acoustic audio is still actively coming in
                if self.audioBuffer.isActivelySpeaking() {
                    self.scheduleEndpointFlush()
                    return
                }
                self.flushCurrentUtterance(rollover: true)
            }
        }
    }

    private func flushCurrentUtterance(rollover: Bool) {
        endpointTimer?.invalidate()
        endpointTimer = nil
        let localText = liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let speechWindow = audioBuffer.currentSpeechWindow()
        let fallbackEnd = ProcessInfo.processInfo.systemUptime
        let utteranceStart = speechWindow?.start ?? max(0, fallbackEnd - 1.2)
        let utteranceEnd = speechWindow?.end ?? fallbackEnd
        let wavData = audioBuffer.drainWAVIfSubstantial()
        liveTranscript = ""
        isSpeaking = false
        interruptFiredForUtterance = false
        let alreadyStopped = stopFiredForUtterance
        stopFiredForUtterance = false

        if rollover && isListening && speechAuthorized {
            beginRecognitionSegment()
        }

        guard !alreadyStopped else { return }

        if transcriptionConfig.usesCloudSTT {
            guard let wavData else { return }
            let cfg = transcriptionConfig
            let transcriber = cloudTranscriber
            activeCloudJobs += 1
            isTranscribing = true
            Task { @MainActor [weak self] in
                defer {
                    if let self {
                        self.activeCloudJobs = max(0, self.activeCloudJobs - 1)
                        self.isTranscribing = self.activeCloudJobs > 0
                    }
                }
                do {
                    let cloudText = try await transcriber.transcribe(wavData: wavData, config: cfg)
                    guard let self else { return }
                    let finalText = Self.isWhisperNoiseHallucination(cloudText, model: cfg.model, wavByteCount: wavData.count) ? "" : cloudText
                    if !finalText.isEmpty {
                        self.deliverFinalUtterance(finalText, startUptime: utteranceStart, endUptime: utteranceEnd)
                    } else if !localText.isEmpty {
                        self.deliverFinalUtterance(localText, startUptime: utteranceStart, endUptime: utteranceEnd)
                    }
                } catch {
                    guard let self else { return }
                    if !localText.isEmpty {
                        self.deliverFinalUtterance(localText, startUptime: utteranceStart, endUptime: utteranceEnd)
                    } else {
                        self.lastError = error.localizedDescription
                    }
                }
            }
        } else if !localText.isEmpty {
            deliverFinalUtterance(localText, startUptime: utteranceStart, endUptime: utteranceEnd)
        }
    }

    private func deliverFinalUtterance(_ text: String, startUptime: Double, endUptime: Double) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        showSentBadge(trimmed)
        if VoiceIntent.classifyFinal(trimmed) == .stop {
            onVoiceStop?()
        } else {
            onFinalUtteranceWindow?(trimmed, startUptime, endUptime)
            onFinalUtterance?(trimmed)
        }
    }

    private static func isWhisperNoiseHallucination(_ text: String, model: String, wavByteCount: Int) -> Bool {
        let isWhisper = model.lowercased().contains("whisper")
        // Only filter whisper hallucination phrases on Whisper models or ultra-short clips (< 0.5 s)
        guard isWhisper || wavByteCount < (44 + 16_000) else { return false }
        let norm = VoiceIntent.normalize(text)
        return ["thank you", "thanks for watching", "you", "bye", "so", "untertitel"].contains(norm)
    }

    private func showSentBadge(_ text: String) {
        lastSentUtterance = text
        clearSentTimer?.invalidate()
        clearSentTimer = Timer.scheduledTimer(withTimeInterval: 2.6, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.lastSentUtterance = nil
            }
        }
    }
}

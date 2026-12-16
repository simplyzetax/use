@preconcurrency import AVFoundation
import AudioToolbox
import Foundation
@preconcurrency import Speech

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
        request: SFSpeechAudioBufferRecognitionRequest,
        onRMS: @escaping @Sendable (Float) -> Void
    ) {
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
            let rms = computeRMS(buffer: buffer)
            onRMS(rms)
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

/// On-device low-latency voice steering & barge-in controller:
/// - Streams microphone audio via AVAudioEngine with live RMS metering (feeds the Metal Liquid Orb!)
/// - Performs on-device streaming speech recognition (zero audio upload latency)
/// - Emits instant barge-in callbacks when the user speaks mid-action + finalized spoken clauses for steering
/// - Plays subtle tactile UI chimes on voice start/stop
@MainActor
public final class VoiceController: ObservableObject {
    @Published public private(set) var isListening: Bool = false
    @Published public private(set) var liveTranscript: String = ""
    @Published public private(set) var audioLevel: Float = 0.0
    @Published public private(set) var lastError: String?

    public var onBargeInDetected: (() -> Void)?
    public var onPartialTranscript: ((String) -> Void)?
    public var onFinalUtterance: ((String) -> Void)?

    private var audioEngine = AVAudioEngine()
    private let recognizer = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var endpointTimer: Timer?
    private var lastSubmittedText: String = ""
    private var bargeInFiredForUtterance: Bool = false

    public init() {}

    public func clearError() {
        lastError = nil
    }

    public func requestPermissions() async -> Bool {
        let micGranted = await VoiceBridge.requestMicPermission()
        guard micGranted else { return false }
        let speechStatus = await VoiceBridge.requestSpeechPermission()
        return speechStatus == .authorized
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
        guard let recognizer, recognizer.isAvailable else {
            lastError = "Speech recognizer is unavailable on this Mac."
            return
        }

        lastError = nil
        liveTranscript = ""
        lastSubmittedText = ""
        bargeInFiredForUtterance = false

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

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        self.recognitionRequest = request

        VoiceBridge.installTap(on: inputNode, format: format, request: request) { [weak self] rms in
            Task { @MainActor [weak self] in
                guard let self, self.isListening else { return }
                let smoothed = rms > self.audioLevel ? (self.audioLevel * 0.4 + rms * 0.6) : (self.audioLevel * 0.8 + rms * 0.2)
                self.audioLevel = min(1.0, smoothed)
                if smoothed > 0.12 && !self.bargeInFiredForUtterance {
                    self.bargeInFiredForUtterance = true
                    self.onBargeInDetected?()
                }
            }
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            lastError = "Could not start microphone: \(error.localizedDescription)"
            inputNode.removeTap(onBus: 0)
            recognitionRequest = nil
            return
        }

        playStartCue()
        isListening = true

        recognitionTask = VoiceBridge.startRecognition(recognizer: recognizer, request: request) { [weak self] rawText, isFinal, error in
            Task { @MainActor [weak self] in
                guard let self, self.isListening else { return }
                if let rawText {
                    let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty && text != self.liveTranscript {
                        self.liveTranscript = text
                        self.onPartialTranscript?(text)
                        self.scheduleEndpointFlush()
                    }
                    if isFinal {
                        self.flushCurrentUtterance()
                    }
                }
                if let error {
                    let nsErr = error as NSError
                    // Ignore normal cancellation (216) / no-speech timeout (1110)
                    if nsErr.code != 216 && nsErr.code != 1110 {
                        self.lastError = error.localizedDescription
                    }
                }
            }
        }
    }

    public func stopListening() {
        guard isListening else { return }
        endpointTimer?.invalidate()
        endpointTimer = nil
        flushCurrentUtterance()

        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionRequest = nil
        recognitionTask = nil
        isListening = false
        audioLevel = 0.0
        playEndCue()
    }

    private func scheduleEndpointFlush() {
        endpointTimer?.invalidate()
        let complete = liveTranscript.last.map { ".!?".contains($0) } ?? false
        let interval = complete ? 0.32 : 0.70
        endpointTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.flushCurrentUtterance()
            }
        }
    }

    private func flushCurrentUtterance() {
        let current = liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !current.isEmpty else { return }
        let delta: String
        if !lastSubmittedText.isEmpty && current.hasPrefix(lastSubmittedText) {
            delta = String(current.dropFirst(lastSubmittedText.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            delta = current
        }
        guard !delta.isEmpty else { return }
        lastSubmittedText = current
        bargeInFiredForUtterance = false
        onFinalUtterance?(delta)
    }

    private func playStartCue() {
        AudioServicesPlaySystemSound(1113)
    }

    private func playEndCue() {
        AudioServicesPlaySystemSound(1114)
    }
}

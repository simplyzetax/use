import ActionDSL
import AppKit
import CerebrasEngine
import MemoryStore
import SwiftUI
import VoiceCore

@MainActor
public final class ComposerViewModel: ObservableObject {
    @Published public var inputText: String = ""
    @Published public var orbState: OrbState = .idle
    @Published public var statusText: String = "Ready · Ctrl+Space"
    @Published public var isRunning: Bool = false
    @Published public var showTimingHUD: Bool = true
    @Published public var speedTier: SpeedTier = .fastest
    @Published public var latestTelemetry: TurnTelemetry?
    @Published public var recentActions: [String] = []
    @Published public var responseText: String?
    @Published public var drawingCount: Int = 0
    @Published public var errorBanner: String?

    @Published public var researchRunning = false
    @Published public var researchImage: NSImage?
    @Published public var researchText: String?
    @Published public var researchLinks: [URL] = []
    public var onEndResearch: (() -> Void)?
    @Published public var suggestion: LearnedSkill?
    public var onRunSkill: ((LearnedSkill) -> Void)?
    public var onColumn: ((String) -> Void)?
    public var onAutofill: (() -> Void)?
    public var onSkills: (() -> Void)?
    public var onDraft: ((String) -> Void)?
    public var onSubmitPrompt: ((String) -> Void)?
    public var onStop: (() -> Void)?
    public var onToggleVoice: (() -> Void)?
    public var onOpenSettings: (() -> Void)?
    public var onChangeSpeedTier: ((SpeedTier) -> Void)?
    public var onClearDrawings: (() -> Void)?
    public var onDismissComposer: (() -> Void)?
    public var onExportLatestTrace: (() -> Void)?
    public var onDesiredHeightChanged: ((CGFloat) -> Void)?

    public init() {}

    public func pushActionLog(_ line: String) {
        recentActions.append(line)
        if recentActions.count > 6 {
            recentActions.removeFirst(recentActions.count - 6)
        }
    }
}

/// Skydive-inspired floating Liquid Glass composer pill anchored 12pt below the menu bar.
public struct FloatingComposerView: View {
    @ObservedObject var viewModel: ComposerViewModel
    @ObservedObject var voice: VoiceController
    @FocusState private var isInputFocused: Bool
    @State private var measuredResponseHeight: CGFloat = 24

    public init(viewModel: ComposerViewModel, voice: VoiceController) {
        self.viewModel = viewModel
        self.voice = voice
    }

    public var body: some View {
        VStack(spacing: 8) {
            // Main Composer Pill
            HStack(spacing: 10) {
                LiquidOrbView(state: voice.isListening ? .listening : viewModel.orbState, audioLevel: voice.audioLevel)
                    .frame(width: 34, height: 34)
                    .onTapGesture {
                        viewModel.onToggleVoice?()
                    }
                    .help("Click to toggle voice steering")

                VStack(alignment: .leading, spacing: 2) {
                    TextField(
                        viewModel.isRunning ? "Steer live (type or speak)…" : "Ask Use to control your Mac…",
                        text: $viewModel.inputText
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 14, weight: .medium, design: .rounded))
                    .focused($isInputFocused)
                    .onChange(of: viewModel.inputText) { _, value in viewModel.onDraft?(value) }
                    .onSubmit {
                        submit()
                    }

                    HStack(spacing: 6) {
                        Text(voice.isListening && !voice.liveTranscript.isEmpty ? "🎙 \(voice.liveTranscript)" : viewModel.statusText)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                // Speed Tier Quick Switcher
                Menu {
                    ForEach(SpeedTier.allCases, id: \.self) { tier in
                        Button {
                            viewModel.speedTier = tier
                            viewModel.onChangeSpeedTier?(tier)
                        } label: {
                            HStack {
                                Text(tier.displayName)
                                if tier == viewModel.speedTier { Image(systemName: "checkmark") }
                            }
                        }
                    }
                } label: {
                    Text(viewModel.speedTier.displayName)
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.primary.opacity(0.08), in: Capsule())
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                // Voice Toggle
                Button {
                    viewModel.onToggleVoice?()
                } label: {
                    Image(systemName: voice.isListening ? "mic.fill" : "mic")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(voice.isListening ? .cyan : .primary)
                        .frame(width: 28, height: 28)
                        .background(voice.isListening ? Color.cyan.opacity(0.18) : Color.primary.opacity(0.07), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Toggle Voice Steering")

                // Submit / Stop Button
                if viewModel.isRunning {
                    Button {
                        viewModel.onStop?()
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(Color.red.opacity(0.9), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Stop (or double-press Escape)")
                } else {
                    Button {
                        submit()
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(viewModel.inputText.trimmingCharacters(in: .whitespaces).isEmpty ? Color.gray.opacity(0.4) : Color.blue, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(viewModel.inputText.trimmingCharacters(in: .whitespaces).isEmpty)
                }

                if !viewModel.isRunning {
                    Menu {
                        Button("Autofill on screen…") { viewModel.onColumn?("") }
                        Button("Autofill files…") { viewModel.onAutofill?() }
                        Button("Learned skills…") { viewModel.onSkills?() }
                        Button("Background research") { viewModel.inputText = "/web " }
                    } label: { Image(systemName: "square.stack.3d.up") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help("Autofill, skills and background research")
                }

                // Settings Button
                Button {
                    viewModel.onOpenSettings?()
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .help("Settings & Permissions")

                // Close / Hide Composer Button (always clickable, matching Skydive's composer-dismiss)
                Button {
                    viewModel.onDismissComposer?()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(.primary.opacity(0.06), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Hide Use (Esc)")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(0.35), .white.opacity(0.08)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
            )
            .shadow(color: .black.opacity(0.22), radius: 18, y: 8)

            if let skill = viewModel.suggestion, !viewModel.isRunning {
                HStack {
                    Image(systemName: "bolt.fill").foregroundStyle(.teal)
                    Text(skill.steps.map(\.display).joined(separator: " → ")).lineLimit(2).font(.caption)
                    Spacer()
                    Button("Review & run") { viewModel.onRunSkill?(skill) }
                }.padding(10).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
            }

            if viewModel.inputText.hasPrefix("/web") {
                Text("Public web · DuckDuckGo or direct HTTPS links · page text goes to your model")
                    .font(.caption).padding(6).background(.regularMaterial, in: Capsule())
            }
            if let text = viewModel.researchText {
                HStack(alignment: .top, spacing: 10) {
                    if let image = viewModel.researchImage {
                        Image(nsImage: image).resizable().scaledToFit().frame(width: 84)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Background research", systemImage: "globe").font(.caption.bold()).foregroundStyle(.teal)
                        ScrollView {
                            Text(verbatim: text).textSelection(.enabled).font(.callout)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(height: viewModel.researchRunning ? 35 : 100)
                        HStack {
                            ForEach(Array(viewModel.researchLinks.enumerated()), id: \.offset) { i, url in
                                Link("[\(i+1)] \(url.host ?? "Source")", destination: url).lineLimit(1).font(.caption)
                            }
                        }
                    }
                    Button(viewModel.researchRunning ? "Stop" : "Close") { viewModel.onEndResearch?() }
                        .buttonStyle(.borderless)
                }.padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }

            // Error Banner (if any)
            if let err = viewModel.errorBanner ?? voice.lastError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                    Text(err)
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(3)
                    Spacer()
                    Button("Export Trace") {
                        viewModel.onExportLatestTrace?()
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.cyan)
                    Button("Dismiss") {
                        viewModel.errorBanner = nil
                        voice.clearError()
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            // Floating On-Screen Liquid Glass Response Box (Skydive-style full answer card)
            if let response = viewModel.responseText, !response.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.cyan)
                        Text("Use")
                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            viewModel.onExportLatestTrace?()
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 11))
                        }
                        .buttonStyle(.borderless)
                        .help("Export full debug trace (screenshots + raw logs) & copy path")

                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(response, forType: .string)
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 11))
                        }
                        .buttonStyle(.borderless)
                        .help("Copy response")

                        Button {
                            viewModel.responseText = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help("Dismiss")
                    }

                    ScrollView(.vertical, showsIndicators: measuredResponseHeight > 220) {
                        Text(response)
                            .font(.system(size: 13.5, weight: .regular, design: .rounded))
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .lineSpacing(3)
                            .background(
                                GeometryReader { textGeo in
                                    Color.clear
                                        .onAppear {
                                            measuredResponseHeight = max(22, ceil(textGeo.size.height))
                                        }
                                        .onChange(of: textGeo.size.height) { _, newH in
                                            measuredResponseHeight = max(22, ceil(newH))
                                        }
                                }
                            )
                    }
                    .frame(height: min(max(measuredResponseHeight, 22), viewModel.researchText == nil ? 220 : 95))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(.white.opacity(0.24), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.22), radius: 14, y: 6)
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            // Active Drawings / Annotations Quick-Clear Pill
            if viewModel.drawingCount > 0 {
                HStack(spacing: 8) {
                    Image(systemName: "scribble.variable")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.cyan)
                    Text("\(viewModel.drawingCount) on-screen drawing\(viewModel.drawingCount == 1 ? "" : "s")")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Button("Clear") {
                        viewModel.onClearDrawings?()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.20), lineWidth: 0.75))
            }

            // AVASTiming Live Latency HUD (Toggleable)
            if viewModel.showTimingHUD, let t = viewModel.latestTelemetry {
                HStack(spacing: 9) {
                    metricChip("Cap", String(format: "%.0fms·%.0fKB", t.captureMs + t.encodeMs, t.jpegKilobytes))
                    metricChip("TTFT", String(format: "%.0fms", t.ttftMs))
                    metricChip("Decode", String(format: "%.0f tok/s", t.tokensPerSecond))
                    metricChip("Cache", String(format: "%.0f%%", t.cacheHitPercent))
                    metricChip("Total", String(format: "%.0fms", t.totalGlassToActionMs))
                    Text("effort:\(t.reasoningEffort.rawValue)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.75))
            }
        }
        .frame(width: 560, alignment: .top)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .padding(.bottom, 16)
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { viewModel.onDesiredHeightChanged?(geo.size.height) }
                    .onChange(of: geo.size.height) { _, newH in
                        viewModel.onDesiredHeightChanged?(newH)
                    }
            }
        )
        .frame(maxHeight: .infinity, alignment: .top)
        .animation(.spring(response: 0.22, dampingFraction: 0.86), value: viewModel.responseText != nil)
        .onAppear {
            isInputFocused = true
        }
    }

    private func metricChip(_ label: String, _ value: String) -> some View {
        HStack(spacing: 3) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                .foregroundStyle(.primary)
        }
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func submit() {
        let trimmed = viewModel.inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        viewModel.inputText = ""
        viewModel.errorBanner = nil
        viewModel.onSubmitPrompt?(trimmed)
    }
}

// MARK: - Native Settings & TCC Permissions View

public struct SettingsPayload: Sendable {
    public var provider: ProviderPreset
    public var cerebrasApiKey: String
    public var openRouterApiKey: String
    public var customApiKey: String
    public var cerebrasModel: String
    public var openRouterModel: String
    public var customModel: String
    public var customEndpointURLString: String
    public var openRouterRouting: OpenRouterProviderRouting
    public var openRouterCustomProvider: String
    public var speedTier: SpeedTier
    public var showTimingHUD: Bool
    public var autoLearnEnabled: Bool
    public var customInstructions: String
    public var learnedNotes: [MemoryNote]
    public var recentTraces: [SessionTraceSummary]
    public var recordedSessionCount: Int
    public var screenPermissionGranted: Bool
    public var accessibilityPermissionGranted: Bool

    public init(
        provider: ProviderPreset,
        cerebrasApiKey: String,
        openRouterApiKey: String,
        customApiKey: String,
        cerebrasModel: String,
        openRouterModel: String,
        customModel: String,
        customEndpointURLString: String,
        openRouterRouting: OpenRouterProviderRouting,
        openRouterCustomProvider: String,
        speedTier: SpeedTier,
        showTimingHUD: Bool,
        autoLearnEnabled: Bool,
        customInstructions: String,
        learnedNotes: [MemoryNote],
        recentTraces: [SessionTraceSummary],
        recordedSessionCount: Int,
        screenPermissionGranted: Bool,
        accessibilityPermissionGranted: Bool
    ) {
        self.provider = provider
        self.cerebrasApiKey = cerebrasApiKey
        self.openRouterApiKey = openRouterApiKey
        self.customApiKey = customApiKey
        self.cerebrasModel = cerebrasModel
        self.openRouterModel = openRouterModel
        self.customModel = customModel
        self.customEndpointURLString = customEndpointURLString
        self.openRouterRouting = openRouterRouting
        self.openRouterCustomProvider = openRouterCustomProvider
        self.speedTier = speedTier
        self.showTimingHUD = showTimingHUD
        self.autoLearnEnabled = autoLearnEnabled
        self.customInstructions = customInstructions
        self.learnedNotes = learnedNotes
        self.recentTraces = recentTraces
        self.recordedSessionCount = recordedSessionCount
        self.screenPermissionGranted = screenPermissionGranted
        self.accessibilityPermissionGranted = accessibilityPermissionGranted
    }
}

public struct SettingsSheetView: View {
    @State var payload: SettingsPayload
    @State private var selectedNotePath: String?
    @State private var editingNoteContent: String = ""
    @State private var copiedTraceID: String?
    public var onSave: (SettingsPayload) -> Void
    public var onRequestScreenPermission: () -> Void
    public var onRequestAccessibilityPermission: () -> Void
    public var onSaveMemoryNote: (String, String) -> Void
    public var onDeleteMemoryNote: (String) -> Void
    public var onResetMemory: () -> Void
    public var onExportTrace: (SessionTraceSummary) -> Void
    public var onExportAllTraces: () -> Void
    public var onOpenTracesFolder: () -> Void
    public var onClose: () -> Void

    private static let openRouterSuggestedModels: [String] = [
        "thinkingmachines/inkling-2-small",
        "google/gemini-2.5-flash",
        "openai/gpt-6.1-terra",
        "anthropic/claude-sonnet-4",
        "qwen/qwen3.8-27b",
        "meta-llama/llama-4-scout-17b-16e-instruct",
    ]

    public init(
        payload: SettingsPayload,
        onSave: @escaping (SettingsPayload) -> Void,
        onRequestScreenPermission: @escaping () -> Void,
        onRequestAccessibilityPermission: @escaping () -> Void,
        onSaveMemoryNote: @escaping (String, String) -> Void,
        onDeleteMemoryNote: @escaping (String) -> Void,
        onResetMemory: @escaping () -> Void,
        onExportTrace: @escaping (SessionTraceSummary) -> Void,
        onExportAllTraces: @escaping () -> Void,
        onOpenTracesFolder: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        _payload = State(initialValue: payload)
        self.onSave = onSave
        self.onRequestScreenPermission = onRequestScreenPermission
        self.onRequestAccessibilityPermission = onRequestAccessibilityPermission
        self.onSaveMemoryNote = onSaveMemoryNote
        self.onDeleteMemoryNote = onDeleteMemoryNote
        self.onResetMemory = onResetMemory
        self.onExportTrace = onExportTrace
        self.onExportAllTraces = onExportAllTraces
        self.onOpenTracesFolder = onOpenTracesFolder
        self.onClose = onClose
    }

    public var body: some View {
        Form {
            Section("Model Provider") {
                Picker("Provider", selection: $payload.provider) {
                    ForEach(ProviderPreset.allCases, id: \.self) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
                .pickerStyle(.segmented)

                switch payload.provider {
                case .cerebras:
                    SecureField("Cerebras API Key (or CEREBRAS_API_KEY env)", text: $payload.cerebrasApiKey)
                    TextField("Model ID", text: $payload.cerebrasModel)
                case .openRouter:
                    SecureField("OpenRouter API Key (or OPENROUTER_API_KEY env)", text: $payload.openRouterApiKey)
                    HStack {
                        TextField("Any OpenRouter Model ID", text: $payload.openRouterModel)
                        Menu("Presets") {
                            ForEach(Self.openRouterSuggestedModels, id: \.self) { slug in
                                Button(slug) { payload.openRouterModel = slug }
                            }
                        }
                        .fixedSize()
                    }
                    Picker("Upstream Provider", selection: $payload.openRouterRouting) {
                        ForEach(OpenRouterProviderRouting.allCases, id: \.self) { route in
                            Text(route.displayName).tag(route)
                        }
                    }
                    if payload.openRouterRouting == .customOnly {
                        TextField("Provider slug (e.g. cerebras, groq, fireworks)", text: $payload.openRouterCustomProvider)
                    }
                case .custom:
                    SecureField("API Key (or OPENAI_API_KEY env)", text: $payload.customApiKey)
                    TextField("Model ID", text: $payload.customModel)
                    TextField("Chat Completions URL", text: $payload.customEndpointURLString)
                }

                Picker("Speed Tier", selection: $payload.speedTier) {
                    ForEach(SpeedTier.allCases, id: \.self) { tier in
                        Text(tier.displayName).tag(tier)
                    }
                }
                .pickerStyle(.segmented)
                Toggle("Show AVASTiming Latency & Cache HUD", isOn: $payload.showTimingHUD)
            }

            Section("macOS Permissions (Required)") {
                HStack {
                    Image(systemName: payload.screenPermissionGranted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .foregroundStyle(payload.screenPermissionGranted ? .green : .orange)
                    Text("Screen Recording")
                    Spacer()
                    Button(payload.screenPermissionGranted ? "Granted" : "Grant Access") {
                        onRequestScreenPermission()
                    }
                    .disabled(payload.screenPermissionGranted)
                }
                HStack {
                    Image(systemName: payload.accessibilityPermissionGranted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .foregroundStyle(payload.accessibilityPermissionGranted ? .green : .orange)
                    Text("Accessibility (Mouse & Keyboard)")
                    Spacer()
                    Button(payload.accessibilityPermissionGranted ? "Granted" : "Open Settings") {
                        onRequestAccessibilityPermission()
                    }
                    .disabled(payload.accessibilityPermissionGranted)
                }
            }

            Section("Learning & Memory") {
                Toggle("Auto-learn preferences & workflows", isOn: $payload.autoLearnEnabled)
                HStack {
                    Text("Saved memory files")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(payload.learnedNotes.count) file\(payload.learnedNotes.count == 1 ? "" : "s") · \(payload.recordedSessionCount) past session\(payload.recordedSessionCount == 1 ? "" : "s")")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }

                if !payload.learnedNotes.isEmpty {
                    ForEach(payload.learnedNotes) { note in
                        HStack {
                            Button {
                                if selectedNotePath == note.path {
                                    selectedNotePath = nil
                                } else {
                                    selectedNotePath = note.path
                                    editingNoteContent = note.content
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: selectedNotePath == note.path ? "chevron.down" : "chevron.right")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                    Text(note.path)
                                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    Spacer()
                                    Text("\(note.content.count) chars")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)

                            Button(role: .destructive) {
                                onDeleteMemoryNote(note.path)
                                payload.learnedNotes.removeAll { $0.path == note.path }
                                if selectedNotePath == note.path { selectedNotePath = nil }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 11))
                            }
                            .buttonStyle(.borderless)
                            .help("Delete \(note.path)")
                        }

                        if selectedNotePath == note.path {
                            VStack(alignment: .trailing, spacing: 6) {
                                TextEditor(text: $editingNoteContent)
                                    .frame(height: 84)
                                    .font(.system(size: 11.5, design: .monospaced))
                                Button("Save \(note.path)") {
                                    onSaveMemoryNote(note.path, editingNoteContent)
                                    if let idx = payload.learnedNotes.firstIndex(where: { $0.path == note.path }) {
                                        payload.learnedNotes[idx] = MemoryNote(path: note.path, content: editingNoteContent, updatedAt: Date().timeIntervalSince1970)
                                    }
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                } else {
                    Text("Use automatically learns your preferences, facts, and app shortcuts as you work.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }

                Button("Reset All Learned Memory & History", role: .destructive) {
                    onResetMemory()
                    payload.learnedNotes.removeAll()
                    payload.recordedSessionCount = 0
                    selectedNotePath = nil
                }
            }

            Section("Debug Traces & Thread Export") {
                HStack(spacing: 8) {
                    Button("Export All Recent…") {
                        onExportAllTraces()
                    }
                    .disabled(payload.recentTraces.isEmpty)
                    Button("Open Traces Folder") {
                        onOpenTracesFolder()
                    }
                    Spacer()
                    Text("\(payload.recentTraces.count) saved")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }

                if payload.recentTraces.isEmpty {
                    Text("Every chat automatically records turn screenshots, raw model tokens, reasoning, AX hitboxes, and timings (API keys redacted).")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(payload.recentTraces.prefix(8)) { trace in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(trace.goal)
                                    .font(.system(size: 12, weight: .semibold))
                                    .lineLimit(1)
                                Text("\(trace.model) · \(trace.turnCount) turn\(trace.turnCount == 1 ? "" : "s") · \(trace.finalStatus)")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(trace.errorMessage != nil ? .orange : .secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button(copiedTraceID == trace.id ? "Copied!" : "Copy Path") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(trace.reportURL.path, forType: .string)
                                copiedTraceID = trace.id
                            }
                            .controlSize(.small)
                            Button("Export…") {
                                onExportTrace(trace)
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }

            Section("Custom Instructions") {
                TextEditor(text: $payload.customInstructions)
                    .frame(height: 64)
                    .font(.system(size: 12))
            }
        }
        .formStyle(.grouped)
        .frame(width: 540, height: 660)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Close") { onClose() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    onSave(payload)
                    onClose()
                }
            }
        }
    }
}

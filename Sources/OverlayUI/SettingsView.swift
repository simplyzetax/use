import ActionDSL
import AppKit
import CerebrasEngine
import MemoryStore
import SwiftUI
import VoiceCore

public struct SettingsPayload: Sendable {
    public var codexModel = ProviderPreset.codex.defaultModel
    public var claudeModel = ProviderPreset.claude.defaultModel
    public var provider: ProviderPreset
    public var cerebrasApiKey: String
    public var openRouterApiKey: String
    public var customApiKey: String
    public var cerebrasModel: String
    public var openRouterModel: String
    public var customModel: String
    public var customEndpointURLString: String
    public var openRouterRouting: OpenRouterProviderRouting
    public var automaticRouting = true
    public var lookahead = true
    public var clefReflexEnabled = true
    public var recoveryModel = ""
    public var desktopProtocol: DesktopProtocol = .automatic
    public var openRouterCustomProvider: String
    public var speedTier: SpeedTier
    public var voiceEngineMode: VoiceEngineMode = .hybridOpenRouter
    public var voiceTranscriptionModel: String = VoiceTranscriptionConfig.defaultModel
    public var voiceLanguage: VoiceLanguage = .auto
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
    @State private var stepsTrace: SessionTraceSummary?
    @State private var reviewTrace: SessionTraceSummary?
    @State private var reviewDemo = false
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
        ProviderPreset.openRouter.defaultModel,
        "anthropic/claude-haiku-5.5",
        "meta/muse-ember-1.1",
        "thinkingmachines/inkling-2-small",
        "google/gemini-2.5-flash",
        "openai/gpt-6.1-terra",
        "anthropic/claude-sonnet-4",
        "qwen/qwen3.8-27b",
        "meta-llama/llama-4-scout-17b-16e-instruct",
    ]

    public init(
        payload: SettingsPayload,
        reviewLatest: Bool = false,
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
        _navigation = State(initialValue: SettingsNavigation(page: reviewLatest ? .review : .general))
        _reviewTrace = State(initialValue: reviewLatest ? payload.recentTraces.first : nil)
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

    @State private var navigation: SettingsNavigation
    @State private var confirmReset = false

    public var body: some View {
        HStack(spacing: 0) {
            SettingsSidebar(navigation: $navigation)
            Rectangle().fill(Color.rule).frame(width: 0.6)
            VStack(spacing: 0) {
                header
                ScrollView {
                    VStack(alignment: .leading, spacing: 26) {
                        switch navigation.page {
                        case .general: general
                        case .models: ModelSettings(payload: $payload, presets: Self.openRouterSuggestedModels)
                        case .voice: VoiceSettings(payload: $payload)
                        case .permissions: permissions
                        case .instructions: instructions
                        case .memory: memory
                        case .sessions: sessions
                        case .review: review
                        }
                    }
                    .frame(maxWidth: 760).padding(.horizontal, 22).padding(.top, 3).padding(.bottom, 28)
                    .frame(maxWidth: .infinity)
                }
                .id(navigation.page)
            }
        }
        .font(.system(size: 13.5)).foregroundStyle(Color.ink)
        .buttonStyle(SettingsButton()).toggleStyle(PreferencesToggle()).tint(Color.ember)
        .background(Color.panelBase).ignoresSafeArea()
        .sheet(item: $stepsTrace) { TraceStepsView(trace: $0).buttonStyle(.automatic) }
        .sheet(item: $reviewTrace) { HarnessReviewView(trace: $0).buttonStyle(.automatic) }
        .sheet(isPresented: $reviewDemo) { HarnessReviewView(trace: nil).buttonStyle(.automatic) }
    }

    private var header: some View {
        HStack(spacing: 12) {
            HStack(spacing: 0) {
                Button { navigation.previous() } label: { Image(systemName: "chevron.left").frame(width: 34,height: 32) }
                    .disabled(navigation.back.isEmpty).accessibilityLabel("Go back").keyboardShortcut("[")
                Rectangle().fill(Color.mutedInk.opacity(0.42)).frame(width: 1,height: 18)
                Button { navigation.next() } label: { Image(systemName: "chevron.right").frame(width: 34,height: 32) }
                    .disabled(navigation.forward.isEmpty).accessibilityLabel("Go forward").keyboardShortcut("]")
            }
            .font(.system(size: 14, weight: .medium)).buttonStyle(.plain)
            .background(Color.softFill, in: Capsule())
            .overlay(Capsule().strokeBorder(.primary.opacity(0.09))).clipShape(Capsule())
            Text(navigation.page.rawValue).font(.system(size: 16, weight: .bold)).accessibilityAddTraits(.isHeader)
            Spacer()
            Button("Cancel", action: onClose).buttonStyle(.plain).foregroundStyle(Color.mutedInk).keyboardShortcut(.cancelAction)
            Button("Save") { onSave(payload); onClose() }
                .buttonStyle(SettingsButton(primary: true)).keyboardShortcut("s")
        }
        .padding(.leading, 14).padding(.trailing, 22).frame(height: 55)
    }

    @ViewBuilder private var general: some View {
        SettingsGroup {
            Button { navigation.select(.models) } label: {
                HStack(spacing: 11) {
                    Image(systemName: "cpu").font(.system(size: 19, weight: .medium))
                        .foregroundStyle(.white).frame(width: 34, height: 34)
                        .background(Color.indigo.gradient, in: RoundedRectangle(cornerRadius: 9))
                    RowCaption(payload.provider.displayName, payload.modelName).lineLimit(1)
                    Spacer()
                    Text("Change Model").font(.system(size: 12.5, weight: .medium))
                        .padding(.horizontal, 12).frame(height: 26).background(Color.softFill, in: Capsule())
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            Toggle(isOn: $payload.autoLearnEnabled) {
                RowCaption("Learn from sessions", "Remember preferences and successful workflows.")
            }
        }

        SettingsGroup("Agent Speed") {
            HStack(spacing: 14) {
                ForEach(SpeedTier.allCases, id: \.self) { speed in
                    let selected = payload.speedTier == speed
                    Button { payload.speedTier = speed } label: {
                        VStack(spacing: 9) {
                            SpeedArtwork(speed: speed).frame(height: 69)
                                .overlay {
                                    if selected {
                                        RoundedRectangle(cornerRadius: 12).stroke(Color.ember, lineWidth: 2.5).padding(-3)
                                    }
                                }
                            Text(speed.displayName).font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                                .foregroundStyle(selected ? Color.ink : Color.mutedInk)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                }
            }.padding(.top, 6)
            Text(payload.provider.subscription == nil ? payload.speedTier.explanation : payload.speedTier.cursorSummary)
                .font(.system(size: 12)).foregroundStyle(Color.mutedInk).fixedSize(horizontal: false, vertical: true)
            Toggle("Show latency and cache stats", isOn: $payload.showTimingHUD)
        }

        SettingsGroup("Keyboard Shortcuts") {
            shortcut("Open Use", ["⌃", "Space"])
            shortcut("Start or stop voice", ["⌃", "⇧", "Space"])
            shortcut("Stop agent", ["Esc", "Esc"])
        }
    }

    private func shortcut(_ label: String, _ keys: [String]) -> some View {
        HStack {
            Text(label)
            Spacer()
            HStack(spacing: 4) {
                ForEach(keys.indices, id: \.self) { index in
                    Text(keys[index]).font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 7).frame(minWidth: 24, minHeight: 23)
                        .background(Color.softFill, in: RoundedRectangle(cornerRadius: 6))
                }
            }
        }
    }

    @ViewBuilder private var permissions: some View {
        SettingsGroup("Desktop Access") {
            permission("Screen Recording", "See the screen while working on a task.", payload.screenPermissionGranted, onRequestScreenPermission)
            permission("Accessibility", "Read controls and use the mouse and keyboard.", payload.accessibilityPermissionGranted, onRequestAccessibilityPermission)
        }
        Text("Reopen Settings after granting access. macOS may also ask you to restart Use.")
            .foregroundStyle(Color.mutedInk)
    }

    private func permission(_ title: String, _ detail: String, _ granted: Bool, _ request: @escaping () -> Void) -> some View {
        HStack {
            RowCaption(title, detail)
            Spacer()
            if granted {
                Label("Granted", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                Button("Grant Access", action: request)
            }
        }
    }

    private var instructions: some View {
        SettingsGroup("Custom Instructions") {
            TextEditor(text: $payload.customInstructions)
                .scrollContentBackground(.hidden).frame(minHeight: 200)
                .accessibilityLabel("Custom instructions")
            Text("These instructions apply to desktop tasks. Page mode starts without them.")
                .font(.callout).foregroundStyle(Color.mutedInk)
        }
    }

    @ViewBuilder private var memory: some View {
        SettingsGroup {
            Toggle("Learn from sessions", isOn: $payload.autoLearnEnabled)
            HStack {
                RowCaption("Saved on this Mac", "\(payload.learnedNotes.count) notes · \(payload.recordedSessionCount) sessions")
                Spacer()
                Button("Reset Memory…") { confirmReset = true }
                    .confirmationDialog("Delete learned notes, history and saved skills?", isPresented: $confirmReset) {
                        Button("Reset Memory", role: .destructive) {
                            onResetMemory()
                            payload.learnedNotes.removeAll()
                            payload.recordedSessionCount = 0
                            selectedNotePath = nil
                        }
                    }
            }
        }
        SettingsGroup("Notes") {
            if payload.learnedNotes.isEmpty {
                RowCaption("No notes yet", "Learned preferences and shortcuts will appear here.")
            }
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
        }
    }

    private var review: some View {
        SettingsGroup("Run Diagnostics") {
            RowCaption("Ask Codex or Claude Code", "Find out why a run failed and which tools could help. Preview the diagnostic data before sending it through your CLI account.")
            HStack {
                Button("Review Latest…") { reviewTrace = payload.recentTraces.first }
                    .disabled(payload.recentTraces.first == nil || payload.recentTraces.first?.finalStatus == "running")
                Button("Try Example…") { reviewDemo = true }
            }
            Button("Browse Sessions") { navigation.select(.sessions) }
        }
    }

    @ViewBuilder private var sessions: some View {
        SettingsGroup {
            RowCaption("Local traces", "Traces can contain screenshots, prompts and model responses. Check them before sharing.")
            HStack {
                Button("Open Folder", action: onOpenTracesFolder)
                Button("Export Recent…", action: onExportAllTraces).disabled(payload.recentTraces.isEmpty)
                Spacer()
                Text("\(payload.recentTraces.count) saved").foregroundStyle(Color.mutedInk)
            }
        }
        SettingsGroup("Recent Sessions") {
            if payload.recentTraces.isEmpty { Text("No sessions yet").foregroundStyle(Color.mutedInk) }
            ForEach(payload.recentTraces) { trace in
                VStack(alignment: .leading, spacing: 9) {
                    RowCaption(trace.goal, "\(trace.model) · \(trace.turnCount) turns · \(trace.finalStatus)").lineLimit(2)
                    HStack {
                        Button("Steps…") { stepsTrace = trace }
                        Button("Review…") { reviewTrace = trace }.disabled(trace.finalStatus == "running")
                        Spacer()
                        Button(copiedTraceID == trace.id ? "Copied" : "Copy Path") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(trace.reportURL.path, forType: .string)
                            copiedTraceID = trace.id
                        }
                        Button("Export…") { onExportTrace(trace) }
                    }
                }
            }
        }
    }
}

private extension SettingsPayload {
    var modelName: String {
        switch provider {
        case .cerebras: cerebrasModel
        case .openRouter: openRouterModel
        case .custom: customModel
        case .codex: codexModel == "default" ? "CLI default" : codexModel
        case .claude: claudeModel
        }
    }
}

private extension SpeedTier {
    var cursorSummary: String {
        switch self {
        case .fastest: "Instant cursor movement. The CLI keeps reasoning effort high."
        case .balanced: "Visible cursor movement with high reasoning effort."
        case .careful: "Slower movement with extra checks for some send shortcuts."
        }
    }
}

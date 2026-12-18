import ActionDSL
import CerebrasEngine
import SwiftUI
import VoiceCore

struct ModelSettings: View {
    @Binding var payload: SettingsPayload
    let presets: [String]

    var body: some View {
        SettingsGroup("Connection") {
            HStack {
                Text("Provider")
                Spacer()
                Picker("Provider", selection: $payload.provider) {
                    ForEach(ProviderPreset.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }.labelsHidden()
            }
            switch payload.provider {
            case .codex, .claude:
                let cli: SubscriptionCLI = payload.provider == .codex ? .codex : .claude
                HStack {
                    Text("Model")
                    Spacer()
                    Picker("Model", selection: cli == .codex ? $payload.codexModel : $payload.claudeModel) {
                        ForEach(cli.models, id: \.self) { Text($0 == "default" ? "CLI default" : $0).tag($0) }
                    }.labelsHidden()
                }
                if cli.executable == nil {
                    Label("Install \(cli.name) and sign in first.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                RowCaption("\(cli == .codex ? "ChatGPT" : "Claude") subscription",
                           "Uses your CLI sign-in and plan limits. Each turn shares the task, screen, controls and relevant memory with \(cli.name). Use checks and runs the proposed steps on your Mac.")
            case .cerebras:
                KeyField("CEREBRAS_API_KEY", $payload.cerebrasApiKey)
                LabeledContent("Model ID") { TextField("Model ID", text: $payload.cerebrasModel) }
            case .openRouter:
                KeyField("OPENROUTER_API_KEY", $payload.openRouterApiKey)
                ModelField(model: $payload.openRouterModel, presets: presets)
                HStack {
                    Text("Upstream provider")
                    Spacer()
                    Picker("Upstream provider", selection: $payload.openRouterRouting) {
                        ForEach(OpenRouterProviderRouting.allCases, id: \.self) { Text($0.displayName).tag($0) }
                    }.labelsHidden()
                }
                if payload.openRouterRouting == .customOnly {
                    LabeledContent("Provider slug") { TextField("Provider slug", text: $payload.openRouterCustomProvider, prompt: Text("e.g. groq")) }
                }
            case .custom:
                KeyField("OPENAI_API_KEY", $payload.customApiKey)
                LabeledContent("Model ID") { TextField("Model ID", text: $payload.customModel) }
                LabeledContent("Endpoint") { TextField("Chat completions URL", text: $payload.customEndpointURLString) }
            }
        }
        if payload.provider.subscription == nil {
            SettingsGroup("Desktop Actions") {
                HStack {
                    Text("Command format")
                    Spacer()
                    Picker("Command format", selection: $payload.desktopProtocol) {
                        ForEach(DesktopProtocol.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                    }.labelsHidden()
                }
                Toggle("Adjust reasoning and retry failed steps", isOn: $payload.automaticRouting)
                if payload.automaticRouting && payload.provider == .openRouter && payload.openRouterRouting == .autoLatency {
                    VStack(alignment: .leading, spacing: 6) {
                        LabeledContent("Recovery model") { TextField("Recovery model", text: $payload.recoveryModel, prompt: Text("Optional")) }
                        Text("After three failed steps this model can receive the task and screen through OpenRouter. Leave blank to keep one model.")
                            .foregroundStyle(Color.mutedInk).font(.callout)
                    }
                }
                Toggle("Plan ahead while apps load", isOn: $payload.lookahead)
                Toggle(isOn: $payload.clefReflexEnabled) {
                    RowCaption("Clef 2 visual checks", "Send screen checks to OpenRouter to detect loading, pop-ups and sign-in prompts. Usage charges apply.")
                }
            }
        }
    }
}

private struct ModelField: View {
    @Binding var model: String
    let presets: [String]
    var body: some View {
        HStack {
            Text("Model ID")
            TextField("Model ID", text: $model)
            Menu("Presets") {
                ForEach(presets, id: \.self) { slug in
                    Button(slug) { model = slug }
                }
            }.fixedSize()
        }
    }
}

struct VoiceSettings: View {
    @Binding var payload: SettingsPayload

    var body: some View {
        SettingsGroup("Transcription") {
            HStack {
                Text("Engine")
                Spacer()
                Picker("Engine", selection: $payload.voiceEngineMode) {
                    ForEach(VoiceEngineMode.allCases, id: \.self) { mode in
                        Text(mode == .appleOnDevice ? "Apple on-device" : "OpenRouter Hybrid").tag(mode)
                    }
                }.labelsHidden()
            }
            HStack {
                Text("Language")
                Spacer()
                Picker("Language", selection: $payload.voiceLanguage) {
                    ForEach(VoiceLanguage.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }.labelsHidden()
            }
            if payload.voiceEngineMode == .hybridOpenRouter {
                ModelField(model: $payload.voiceTranscriptionModel, presets: VoiceTranscriptionConfig.suggestedModels)
                KeyField("OPENROUTER_API_KEY", $payload.openRouterApiKey)
                RowCaption("Hybrid speech recognition", "Audio goes to OpenRouter using the same API key as Models. Stop commands are detected locally.")
            }
        }
        SettingsGroup("Voice Control") {
            RowCaption("Press ⌃ ⇧ Space to start or stop voice", "macOS will ask for microphone and speech recognition access when needed.")
        }
    }
}

private struct KeyField: View {
    private let name: String
    @Binding private var key: String

    init(_ name: String, _ key: Binding<String>) {
        self.name = name
        _key = key
    }

    var body: some View {
        LabeledContent("API key") {
            SecureField("API key", text: $key, prompt: Text("Or set \(name)"))
        }
    }
}

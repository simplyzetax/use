import MemoryStore
import SwiftUI

/// The full command history stays local. The reviewer has its own allowlisted input.
struct TraceStepsView: View {
    let trace: SessionTraceSummary
    @Environment(\.dismiss) private var dismiss
    @State private var turns: [RecordedTurnTrace]?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Run steps", systemImage: "list.number").font(.title2.bold())
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(verbatim: trace.goal).lineLimit(3).textSelection(.enabled)
            Text("\(trace.provider) · \(trace.model) · \(trace.finalStatus)")
                .foregroundStyle(.secondary)
            Divider()
            if let turns {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(turns.indices, id: \.self) { index in
                            let turn = turns[index]
                            HStack {
                                Text("Step \(turn.turnIndex)").bold()
                                Text(verbatim: turn.telemetry?.model ?? trace.model).foregroundStyle(.secondary)
                                Spacer()
                                if let telemetry = turn.telemetry {
                                    Text(String(format: "%.2f s", telemetry.totalMs / 1000)).monospacedDigit()
                                }
                            }
                            if !turn.rawAssistantContent.isEmpty {
                                Text(verbatim: String(turn.rawAssistantContent.prefix(3000)))
                                    .font(.system(.callout, design: .monospaced))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(9).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                            }
                            ForEach(turn.actions.indices, id: \.self) { i in
                                let event = turn.actions[i]
                                if event.commandID == "harness", let feedback = event.detail {
                                    Label { Text(verbatim: feedback) } icon: { Image(systemName: "stethoscope") }
                                } else if event.commandID.hasPrefix("read_") {
                                    HStack {
                                        Image(systemName: event.phase == "observation" ? "checkmark.circle" : "exclamationmark.triangle")
                                        Text(verbatim: event.description)
                                        if event.phase != "observation" { Text(event.phase.capitalized) }
                                        Spacer()
                                        Text(event.detail ?? "").monospacedDigit()
                                    }.font(.callout).foregroundStyle(.secondary)
                                } else if !["begin", "ready", "observation"].contains(event.phase) {
                                    Text(verbatim: event.phase.capitalized + " · " + event.description)
                                        .font(.callout).foregroundStyle(.secondary)
                                }
                            }
                            if let error = turn.errorMessage ?? turn.nackNote {
                                Text(verbatim: error).foregroundStyle(.orange)
                            }
                            Divider()
                        }
                    }
                    .textSelection(.enabled)
                }
            } else if failed {
                Text("This trace could not be read.").foregroundStyle(.orange)
            } else {
                ProgressView()
            }
            Spacer(minLength: 0)
            Text("Local history may contain private text. Opening this view sends nothing and runs no commands.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(22)
        .frame(width: 515, height: 565)
        .task {
            let url = trace.jsonURL
            do {
                turns = try await Task.detached {
                    try JSONDecoder().decode(RecordedSessionTrace.self, from: Data(contentsOf: url)).turns
                }.value
            } catch { failed = true }
        }
    }
}

import CerebrasEngine
import MemoryStore
import SwiftUI

struct HarnessReviewView: View {
    let trace: SessionTraceSummary?
    @Environment(\.dismiss) private var dismiss
    @State private var reviewer = SubscriptionCLI.codex
    @State private var report: HarnessReview?
    @State private var answers = [SubscriptionCLI: String]()
    @State private var failure: String?
    @State private var request: Task<Void, Never>?
    @State private var showingPrompt = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Harness Review", systemImage: "stethoscope")
                .font(.title2.bold())
            Text(trace.map { "\($0.startedAtISO)  ·  \($0.turnCount) turns  ·  \($0.finalStatus)" }
                 ?? "Synthetic example  ·  ambiguous control")
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Picker("Reviewer", selection: $reviewer) {
                ForEach(SubscriptionCLI.allCases, id: \.self) { Text($0.name).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(request != nil)
            .onChange(of: reviewer) { _, selected in
                showingPrompt = answers[selected] == nil
                if report != nil { failure = nil }
            }
            Text("Uses your signed-in \(reviewer.name) CLI and plan limits. Only the prompt below is passed by Use. No screenshots, raw commands or private goal. Advice cannot trigger actions.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Text(showingPrompt ? "Prompt preview" : "Review · \(reviewer.name)").font(.headline)
                Spacer()
                if answers[reviewer] != nil {
                    Button(showingPrompt ? "Show review" : "Show prompt") { showingPrompt.toggle() }
                        .buttonStyle(.link)
                }
            }
            ScrollView {
                Text(verbatim: showingPrompt ? report?.prompt ?? "" : answers[reviewer] ?? "")
                    .font(showingPrompt ? .system(.caption, design: .monospaced) : .body)
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
            if let message = failure ?? (reviewer.executable == nil ? HarnessReview.Failure.missing.localizedDescription : nil) {
                Text(message).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Close") { cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if request != nil {
                    ProgressView().controlSize(.small)
                    Button("Cancel review") { cancel() }
                } else if showingPrompt {
                    Button("Send to \(reviewer.name)") { submit() }
                        .buttonStyle(.borderedProminent)
                        .disabled(report == nil || reviewer.executable == nil)
                } else if let answer = answers[reviewer] {
                    Button("Copy review") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(answer, forType: .string)
                    }
                }
            }
        }
        .padding(22)
        .frame(width: 515, height: 565)
        .task {
            do {
                if let url = trace?.jsonURL {
                    report = try await Task.detached { try HarnessReview(file: url) }.value
                } else { report = .example }
            } catch { failure = error.localizedDescription }
        }
        .onDisappear { cancel() }
    }

    private func cancel() {
        request?.cancel()
        request = nil
    }

    private func submit() {
        guard request == nil, let report else { return }
        failure = nil
        let selected = reviewer
        request = Task {
            defer { if !Task.isCancelled { request = nil } }
            do {
                let text = try await selected.review(report)
                guard !Task.isCancelled else { return }
                answers[selected] = text
                showingPrompt = false
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }
}
